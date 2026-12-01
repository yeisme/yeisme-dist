#!/usr/bin/env bash
# sync.sh — mirror product releases into this public distribution repo.
#
# For every product in products.txt, copies each non-draft release (assets
# byte-identical, notes preserved) from the source repo into
# yeisme/yeisme-dist as release "<name>/<version>". Idempotent: complete
# mirrors are skipped. Repairs verify the replacement and back up the old
# release before replacing it; the tag itself is kept for rollback.
# Never rebuilds from source; refuses assets whose names trip the
# secret-pattern denylist.
#
# Usage: scripts/sync.sh [--limit N] [--product NAME] [--dry-run]
#                        [--no-repair] [--catalog-only]
#   --limit N       mirror at most the newest N releases per product (0 = all)
#   --product X     mirror only product X
#   --dry-run       print what would be mirrored, change nothing
#   --no-repair     leave incomplete mirrors in place (default: repair)
#   --catalog-only  regenerate catalog.json from existing dist releases
# Auth: GH_TOKEN with read access to the source repos and write access to
# this repo. CI uses the DIST_SYNC_TOKEN secret; locally `gh auth login`
# suffices. Requires gh, jq, sha256sum.
set -euo pipefail

DIST_REPO="${DIST_REPO:-yeisme/yeisme-dist}"
LIMIT=0
ONLY_PRODUCT=""
DRY_RUN=0
REPAIR=1
CATALOG_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --limit) LIMIT="$2"; shift 2 ;;
    --product) ONLY_PRODUCT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-repair) REPAIR=0; shift ;;
    --catalog-only) CATALOG_ONLY=1; shift ;;
    *) printf 'unknown flag: %s\n' "$1" >&2; exit 2 ;;
  esac
done

command -v gh >/dev/null || { echo 'gh CLI required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'jq required' >&2; exit 2; }
if [[ -z "${GH_TOKEN:-}" ]] && ! gh auth token >/dev/null 2>&1; then
  echo 'no GitHub credentials: set GH_TOKEN or run gh auth login' >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRODUCTS_FILE="${PRODUCTS_FILE:-$ROOT/products.txt}"
WORK="$(mktemp -d)"
KEEP_WORK=0
trap 'if [[ "$KEEP_WORK" -eq 0 ]]; then rm -rf "$WORK"; fi' EXIT

# Upstream fetch-and-verify + distribution receipts (see
# docs/distribution-contracts.md). Products with policy/<name>.json take the
# verify-before-mutate path; all others keep the legacy mirror flow below.
# On repository_dispatch the workflow sets DIST_HINT_JSON (data-only hint).
source "$ROOT/scripts/lib/verify.sh"
source "$ROOT/scripts/lib/catalog.sh"

# Stream every JSON object from every GitHub API page into stdout.
# gh --paginate applies --jq per page; '.[]' emits one value per release.
list_releases() {
  local repo="$1"
  gh api --paginate "repos/$repo/releases?per_page=100" --jq '.[]'
}

write_catalog() {
  local generated products_json
  generated="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  list_releases "$DIST_REPO" > "$WORK/dist-all.ndjson"
  products_json='[]'
  while IFS='|' read -r name src strip; do
    name="${name//[[:space:]]/}"; src="${src//[[:space:]]/}"
    [[ -z "$name" || "$name" == \#* ]] && continue
    local releases latest verified_latest
    releases="$(jq -s --arg p "$name/" '
      [.[] | select(.tag_name | startswith($p)) | {
        tag: .tag_name,
        version: (.tag_name | sub("^.*/";"")),
        published_at: (.published_at // ""),
        prerelease: .prerelease,
        asset_count: (.assets | length),
        assets: [.assets[].name]
      } + {
        asset_digests: (
          .assets
          | map(select(
              (.name | test("\\.(tar\\.gz|tgz|zip)$"))
              and ((.digest // "") | startswith("sha256:"))
            ) | {
              key: .name,
              value: .digest
            })
          | from_entries
        )
      }]
    ' "$WORK/dist-all.ndjson")"
    # Additive receipt fields come from the local receipts/ directory so they
    # survive every regeneration; catalog schema_version stays 1.
    releases="$(catalog_join_receipts "$name" "$releases")"
    # latest selection: verify-policy products never fall back to a prerelease
    # (a prerelease must not advance the stable catalog — RC isolation), and
    # versions with a manifest-rollback failure record stay demoted on every
    # regeneration so a rollback survives the next sync/CI run.
    strict_stable=0
    verify_policy_has "$name" && strict_stable=1
    latest="$(catalog_pick_latest "$name" "$releases" "$strict_stable")"
    verified_latest="$(catalog_pick_verified_latest "$name" "$releases")"
    products_json="$(jq --arg name "$name" --arg src "$src" --arg latest "$latest" \
        --arg vlatest "$verified_latest" --argjson releases "$releases" '
      . + [{
        name: $name,
        source_repo: $src,
        latest: (if $latest == "" then null else $latest end),
        verified_latest: (if $vlatest == "" then null else $vlatest end),
        release_count: ($releases | length),
        releases: $releases
      }]
    ' <<<"$products_json")"
  done < "$PRODUCTS_FILE"
  jq --arg generated "$generated" '{
    schema_version: 1,
    generated_at: $generated,
    dist_repo: "yeisme/yeisme-dist",
    products: .
  }' <<<"$products_json" > "$ROOT/catalog.json"
  echo "wrote $ROOT/catalog.json"
  write_readme_products
  "$ROOT/scripts/generate-package-manifests.sh"
}

if [[ "$CATALOG_ONLY" -eq 1 ]]; then
  write_catalog
  exit 0
fi

synced=0 skipped=0 repaired=0 failed=0 receipted=0
failures=()

write_release_notes() { # <src> <tag> <releases_json> <dir>
  local src="$1" tag="$2" reljson="$3" dir="$4"
  {
    printf 'Mirror of `%s` release `%s` (upstream repo is private).\n\n' "$src" "$tag" &&
    printf '%s\n\n---\n\n' 'Assets are byte-identical copies of the upstream release. Verify with the bundled checksums and SBOM. Binaries © Yeisme, provided as-is.' &&
    jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .body // ""' "$reljson"
  } > "$dir.notes.md"
}

# The release API has no atomic swap. Back up the old release's assets and
# metadata, retain its git tag, and recreate it if the replacement fails.
publish_release() { # <dist-tag> <existing-count (-1 if absent)> <dir> <title> <prerelease> <assets...>
  local tag="$1" existing="$2" dir="$3" title="$4" pre="$5"
  shift 5
  local backup="$dir.backup" old asset count keep_before="$KEEP_WORK"
  local -a create=(release create "$tag" --repo "$DIST_REPO" --title "$title" --notes-file "$dir.notes.md")
  [[ "$pre" == "true" ]] && create+=(--prerelease)
  if [[ "$existing" -lt 0 ]]; then
    gh "${create[@]}" "$@"
    return
  fi

  mkdir -p "$backup/assets" || return 1
  if ! gh release view "$tag" --repo "$DIST_REPO" --json name,body,isDraft,isPrerelease,assets > "$backup/release.json" \
     || ! jq -e --argjson n "$existing" '(.assets | length) == $n' "$backup/release.json" >/dev/null \
     || ! jq -r '.body // ""' "$backup/release.json" > "$backup/notes.md" \
     || ! jq -r '.assets[].name' "$backup/release.json" > "$backup/assets.txt" \
     || ! old="$(jq -r '.name // ""' "$backup/release.json")"; then
    echo "    ERROR $tag: could not snapshot prior release; leaving it in place" >&2
    return 1
  fi
  local -a restore=(release create "$tag" --repo "$DIST_REPO" --verify-tag --title "$old" --notes-file "$backup/notes.md")
  [[ "$(jq -r '.isDraft' "$backup/release.json")" == "true" ]] && restore+=(--draft)
  [[ "$(jq -r '.isPrerelease' "$backup/release.json")" == "true" ]] && restore+=(--prerelease)
  if [[ "$existing" -gt 0 ]]; then
    if ! gh release download "$tag" --repo "$DIST_REPO" --dir "$backup/assets" --clobber; then
      echo "    ERROR $tag: could not back up prior assets; leaving release in place" >&2
      return 1
    fi
    while IFS= read -r asset; do
      if [[ -z "$asset" || "$asset" == */* || ! -f "$backup/assets/$asset" ]]; then
        echo "    ERROR $tag: incomplete prior asset backup; leaving release in place" >&2
        return 1
      fi
      restore+=("$backup/assets/$asset")
    done < "$backup/assets.txt"
  fi

  KEEP_WORK=1
  if ! gh release delete "$tag" --repo "$DIST_REPO" --yes; then
    echo "    ERROR $tag: delete failed; prior release backup retained at $backup" >&2
    return 1
  fi
  if gh "${create[@]}" --verify-tag "$@"; then
    if count="$(gh release view "$tag" --repo "$DIST_REPO" --json assets --jq '.assets | length')" \
       && [[ "$count" == "$#" ]]; then
      KEEP_WORK="$keep_before"
      return 0
    fi
    echo "    ERROR $tag: could not confirm all replacement assets" >&2
  fi

  # Failed creates can leave a draft or partial release. A delete can also
  # fail because no release was created; still attempt the restore.
  gh release delete "$tag" --repo "$DIST_REPO" --yes 2>/dev/null || true
  if gh "${restore[@]}"; then
    KEEP_WORK="$keep_before"
    echo "    restored prior release $tag after publish failure" >&2
  else
    echo "    ERROR $tag: restore failed; prior release backup retained at $backup" >&2
  fi
  return 1
}

while IFS='|' read -r name src strip; do
  name="${name//[[:space:]]/}"; src="${src//[[:space:]]/}"; strip="${strip//[[:space:]]/}"
  [[ -z "$name" || "$name" == \#* ]] && continue
  [[ -n "$ONLY_PRODUCT" && "$name" != "$ONLY_PRODUCT" ]] && continue
  echo "==> $name  (source $src)"

  POLICY_FILE=""
  if verify_policy_has "$name"; then
    POLICY_FILE="$ROOT/policy/$name.json"
    echo "    policy: policy/$name.json (verify-before-mutate)"
  fi

  if ! list_releases "$src" | jq -s '[.[] | select(.draft == false)]' > "$WORK/$name.json"; then
    failures+=("$name: release list failed")
    failed=$((failed+1))
    continue
  fi

  if ! list_releases "$DIST_REPO" | jq -s --arg p "$name/" \
      '[.[] | select(.tag_name | startswith($p)) | {tag:.tag_name, n:(.assets|length)}]' \
      > "$WORK/$name.existing.json"; then
    echo "    warn: could not list existing dist releases; treating as empty"
    echo '[]' > "$WORK/$name.existing.json"
  fi

  mapfile -t tags < <(jq -r '.[].tag_name' "$WORK/$name.json")
  idx=0
  for tag in "${tags[@]}"; do
    idx=$((idx+1))
    if [[ "$LIMIT" -gt 0 && "$idx" -gt "$LIMIT" ]]; then break; fi
    ver="${tag#"$strip"}"
    dist_tag="$name/$ver"

    n_assets="$(jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .assets | length' "$WORK/$name.json")"
    existing_n="$(jq -r --arg t "$dist_tag" '.[] | select(.tag == $t) | .n' "$WORK/$name.existing.json" | head -n1)"
    [[ -z "$existing_n" || "$existing_n" == "null" ]] && existing_n=-1

    if [[ "$n_assets" -eq 0 ]]; then
      echo "    skip  $dist_tag (no assets)"
      skipped=$((skipped+1)); continue
    fi

    if [[ "$existing_n" -ge 0 && "$existing_n" -ne "$n_assets" && "$REPAIR" -eq 0 ]]; then
      echo "    skip  $dist_tag (--no-repair)"
      skipped=$((skipped+1)); continue
    fi

    if [[ -n "$POLICY_FILE" ]]; then
      # Verify-before-mutate path (docs/distribution-contracts.md): the
      # dispatch/handoff hint is a wake-up only; independently downloaded
      # upstream evidence is verified before any mirror or catalog mutation.
      jq --arg t "$tag" '.[] | select(.tag_name == $t)' \
        "$WORK/$name.json" > "$WORK/$name.rel.json"
      if ! reason="$(policy_check_eligibility "$WORK/$name.rel.json" "$POLICY_FILE")"; then
        echo "    skip  $dist_tag (policy excludes: $reason)"
        skipped=$((skipped+1)); continue
      fi

      receipt_file="$ROOT/receipts/$name/$ver.json"
      if [[ "$existing_n" -eq "$n_assets" && -f "$receipt_file" ]]; then
        echo "    skip  $dist_tag (already mirrored, receipt present)"
        skipped=$((skipped+1)); continue
      fi

      if [[ "$DRY_RUN" -eq 1 ]]; then
        if [[ "$existing_n" -eq "$n_assets" ]]; then
          echo "    dry-run would verify and write receipt for $dist_tag ($n_assets assets)"
        else
          echo "    dry-run would verify and mirror/repair $dist_tag ($n_assets assets)"
        fi
        continue
      fi

      dir="$WORK/$name/$ver"; rm -rf "$dir"; mkdir -p "$dir"
      if ! gh release download "$tag" -R "$src" --dir "$dir" --clobber; then
        record_failed_attempt "$name" "$ver" "$(emit_fail upstream_download_failed)"
        failures+=("$name: $dist_tag upstream download failed"); failed=$((failed+1)); continue
      fi

      hint="$(hint_for_product "$name" || true)"
      if ! result="$(verify_release_evidence "$name" "$src" "$strip" "$POLICY_FILE" \
                     "$WORK/$name.rel.json" "$dir" "$hint")"; then
        reason="$(jq -r '.reason // "verify_failed"' <<<"$result")"
        echo "    ERROR $dist_tag verification failed: $reason" >&2
        record_failed_attempt "$name" "$ver" "$result"
        failures+=("$name: $dist_tag verify: $reason"); failed=$((failed+1)); continue
      fi

      action="mirror"
      if [[ "$existing_n" -eq "$n_assets" ]]; then
        action="receipt-only"   # pre-policy mirror converging to a receipt
      elif [[ "$existing_n" -ge 0 ]]; then
        action="repair"
        echo "    repair $dist_tag (dist has $existing_n/$n_assets assets, upstream verified)"
      fi

      if [[ "$action" != "receipt-only" ]]; then
        if ! write_release_notes "$src" "$tag" "$WORK/$name.json" "$dir" \
           || ! publish_release "$dist_tag" "$existing_n" "$dir" "$name $ver" false "$dir"/*; then
          record_failed_attempt "$name" "$ver" "$(emit_fail mirror_publish_failed)"
          failures+=("$name: $dist_tag publish failed"); failed=$((failed+1)); continue
        fi
        [[ "$action" == "repair" ]] && repaired=$((repaired+1))
      fi

      # Post-mirror exact digest verification: re-download the public mirror
      # and re-hash every expected asset before writing the receipt.
      vdir="$dir.verify"; rm -rf "$vdir"; mkdir -p "$vdir"
      if ! gh release download "$dist_tag" -R "$DIST_REPO" --dir "$vdir" --clobber; then
        record_failed_attempt "$name" "$ver" "$(emit_fail mirror_download_failed)"
        failures+=("$name: $dist_tag mirror download failed"); failed=$((failed+1)); continue
      fi
      if ! mirrored="$(verify_mirror_assets \
          "$(jq -c '.verified.upstream_assets' <<<"$result")" "$vdir")"; then
        record_failed_attempt "$name" "$ver" "$(emit_fail mirror_digest_mismatch)"
        failures+=("$name: $dist_tag mirrored digest mismatch"); failed=$((failed+1)); continue
      fi

      facts="$(jq --argjson m "$mirrored" '. + {mirrored_assets: $m}' <<<"$result")"
      if ! wout="$(write_receipt "$name" "$ver" "$facts")"; then
        record_failed_attempt "$name" "$ver" "$(emit_fail receipt_fingerprint_conflict)"
        failures+=("$name: $dist_tag receipt fingerprint conflict"); failed=$((failed+1)); continue
      fi
      if [[ "$action" == "receipt-only" ]]; then
        echo "    receipt-only $dist_tag ($wout)"
        receipted=$((receipted+1))
      else
        echo "    sync  $dist_tag ($n_assets assets, $wout)"
        synced=$((synced+1))
      fi
      continue
    fi

    if [[ "$existing_n" -eq "$n_assets" ]]; then
      echo "    skip  $dist_tag (already mirrored, $n_assets assets)"
      skipped=$((skipped+1)); continue
    fi

    if [[ "$existing_n" -ge 0 ]]; then
      echo "    repair $dist_tag (dist has $existing_n/$n_assets assets)"
    fi
    if [[ "$DRY_RUN" -eq 1 ]]; then
      echo "    dry-run would prepare and mirror $dist_tag ($n_assets assets)"
      continue
    fi

    jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .assets[].name' \
      "$WORK/$name.json" > "$WORK/assets.txt"
    mapfile -t assets < "$WORK/assets.txt"
    bad=""
    for a in "${assets[@]}"; do
      if [[ -z "$a" || "$a" == */* ]] || denied "$a" "$name"; then bad="$bad ${a:-<empty>}"; fi
    done
    if [[ -n "$bad" ]]; then
      echo "    ERROR $dist_tag: denied asset name(s):$bad" >&2
      failures+=("$name: $dist_tag denied asset:$bad"); failed=$((failed+1)); continue
    fi

    dir="$WORK/$name/$ver"; rm -rf "$dir"; mkdir -p "$dir"
    echo "    sync  $dist_tag ($n_assets assets)"
    gh release download "$tag" -R "$src" --dir "$dir" --clobber \
      || { failures+=("$name: $dist_tag download failed"); failed=$((failed+1)); continue; }

    files=()
    ck=""
    for a in "${assets[@]}"; do
      if [[ ! -f "$dir/$a" ]]; then
        failures+=("$name: $dist_tag missing downloaded asset: $a"); failed=$((failed+1)); continue 2
      fi
      files+=("$dir/$a")
      [[ -z "$ck" && "$a" == *checksums*.txt ]] && ck="$a"
    done
    if [[ -n "$ck" ]]; then
      (cd "$dir" && sha256sum --check --ignore-missing -- "$ck" >/dev/null) \
        || { failures+=("$name: $dist_tag checksum mismatch"); failed=$((failed+1)); continue; }
    elif [[ "$existing_n" -ge 0 ]]; then
      failures+=("$name: $dist_tag repair requires upstream checksums"); failed=$((failed+1)); continue
    fi
    if [[ "$existing_n" -ge 0 ]]; then
      for a in "${assets[@]}"; do
        case "$a" in
          *.tar.gz|*.tgz|*.zip)
            if ! digest="$(checksum_digest_for_asset "$dir/$ck" "$a")" || [[ ! "$digest" =~ ^[0-9a-f]{64}$ ]]; then
              failures+=("$name: $dist_tag repair requires exactly one valid checksum for $a")
              failed=$((failed+1)); continue 2
            fi
            if ! actual="$(sha256sum < "$dir/$a")" || [[ "${actual%% *}" != "$digest" ]]; then
              failures+=("$name: $dist_tag checksum mismatch for $a")
              failed=$((failed+1)); continue 2
            fi ;;
        esac
      done
    fi

    pre="$(jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .prerelease' "$WORK/$name.json")"
    if ! write_release_notes "$src" "$tag" "$WORK/$name.json" "$dir" \
       || ! publish_release "$dist_tag" "$existing_n" "$dir" "$name $ver" "$pre" "${files[@]}"; then
      failures+=("$name: $dist_tag publish failed"); failed=$((failed+1)); continue
    fi
    if [[ "$existing_n" -ge 0 ]]; then
      repaired=$((repaired+1))
    else
      mirrored="$(gh release view "$dist_tag" -R "$DIST_REPO" --json assets --jq '.assets | length')"
      if [[ "$mirrored" -ne "$n_assets" ]]; then
        failures+=("$name: $dist_tag mirrored $mirrored/$n_assets assets")
        failed=$((failed+1)); continue
      fi
    fi
    synced=$((synced+1))
  done
done < "$PRODUCTS_FILE"

if [[ "$DRY_RUN" -eq 0 ]]; then
  write_catalog
fi

echo
echo "sync done: synced=$synced skipped=$skipped repaired=$repaired receipt-only=$receipted failed=$failed"
if [[ ${#failures[@]} -gt 0 ]]; then
  printf '  - %s\n' "${failures[@]}" >&2
  exit 1
fi
