#!/usr/bin/env bash
# Offline installer and release repair regression tests. All remote I/O is stubbed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE="$(mktemp -d)"
trap 'rm -rf "$FIXTURE"' EXIT
REAL_SHA="$(command -v sha256sum)"
ARCHIVE=demo-linux-x86_64.tar.gz
export FIXTURE REAL_SHA ARCHIVE
mkdir -p "$FIXTURE"/{bin,hash,perl,run,upstream,stage,repo/scripts}
unset GH_TOKEN

# Use a controlled PATH so missing hash tools are tested even on hosts with both.
for cmd in bash awk cat cp find grep gzip head install jq mkdir mktemp rm sed tar tr; do
  ln -s "$(command -v "$cmd")" "$FIXTURE/bin/$cmd"
done
cat > "$FIXTURE/bin/uname" <<'UNAME'
#!/bin/sh
case "$1" in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) exit 2 ;;
esac
UNAME
cat > "$FIXTURE/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
out=""
while (( $# > 1 )); do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$1" in
  https://fixture.invalid/repos/owner/dist/releases/tags/demo/v1.0.0) cat "$FIXTURE/release.json" ;;
  "https://fixture.invalid/$ARCHIVE") cp "$FIXTURE/upstream/$ARCHIVE" "$out" ;;
  https://fixture.invalid/checksums.txt)
    case "$CASE" in
      failed-checksum) cp "$FIXTURE/upstream/checksums.txt" "$out"; exit 22 ;;
      no-checksum-output) exit 0 ;;
    esac
    cp "$FIXTURE/upstream/checksums.txt" "$out" ;;
  *) echo "unexpected curl URL: $1" >&2; exit 2 ;;
esac
CURL
cat > "$FIXTURE/hash/sha256sum" <<'SHA'
#!/bin/sh
case "$CASE" in
  hash-failure) exit 2 ;;
  empty-hash) exit 0 ;;
esac
exec "$REAL_SHA" "$@"
SHA
cat > "$FIXTURE/perl/shasum" <<'SHA'
#!/bin/sh
[ "$*" = '-a 256' ] || exit 2
exec "$REAL_SHA"
SHA
chmod +x "$FIXTURE/bin/"{curl,uname} "$FIXTURE/hash/sha256sum" "$FIXTURE/perl/shasum"
cat > "$FIXTURE/stage/demo" <<'DEMO'
#!/bin/sh
printf '%s\n' "$1" >> "$FIXTURE/executed"
DEMO
chmod +x "$FIXTURE/stage/demo"
tar -czf "$FIXTURE/upstream/$ARCHIVE" -C "$FIXTURE/stage" demo
(cd "$FIXTURE/upstream" && "$REAL_SHA" "$ARCHIVE") > "$FIXTURE/good-checksums.txt"
read -r digest _ < "$FIXTURE/good-checksums.txt"
printf '{"products":[{"name":"demo","latest":"demo/v1.0.0"}]}\n' > "$FIXTURE/run/catalog.json"

run_install() {
  local mode="$1" expected="${2:-}" rc=0 path="$FIXTURE/hash:$FIXTURE/bin"
  rm -rf "$FIXTURE/run/install" "$FIXTURE/executed"
  cp "$FIXTURE/good-checksums.txt" "$FIXTURE/upstream/checksums.txt"
  jq -n --arg archive "$ARCHIVE" --arg mode "$mode" '
    {assets: ([$archive] + (if $mode == "no-checksum" then [] else ["checksums.txt"] end)
      | map({browser_download_url: ("https://fixture.invalid/" + .)}))}
  ' > "$FIXTURE/release.json"
  case "$mode" in
    missing-row) printf '%s  %s\n' "$digest" "$ARCHIVE.spdx.json" > "$FIXTURE/upstream/checksums.txt" ;;
    duplicate-row) cat "$FIXTURE/good-checksums.txt" >> "$FIXTURE/upstream/checksums.txt" ;;
    invalid-digest) printf '%063dG  %s\n' 0 "$ARCHIVE" > "$FIXTURE/upstream/checksums.txt" ;;
    mismatch) printf '%064d  %s\n' 0 "$ARCHIVE" > "$FIXTURE/upstream/checksums.txt" ;;
    no-sha-tool) path="$FIXTURE/bin" ;;
    shasum) path="$FIXTURE/perl:$FIXTURE/bin" ;;
  esac
  (cd "$FIXTURE/run" && CASE="$mode" PATH="$path" DIST_API_BASE=https://fixture.invalid \
     DIST_REPO=owner/dist bash "$ROOT/install.sh" demo v1.0.0 --to "$FIXTURE/run/install") \
    > "$FIXTURE/output" 2>&1 || rc=$?
  printf 'CASE=%s bash install.sh demo v1.0.0 --to <fixture>/run/install -> exit %s\n' "$mode" "$rc"
  if [[ -n "$expected" ]]; then
    if [[ "$rc" != 1 || -e "$FIXTURE/run/install" || -e "$FIXTURE/executed" ]] \
       || ! grep -Fq "$expected" "$FIXTURE/output"; then
      cat "$FIXTURE/output" >&2
      exit 1
    fi
  else
    [[ "$rc" == 0 && -x "$FIXTURE/run/install/demo" && "$(cat "$FIXTURE/executed")" == --version ]]
  fi
}

run_install no-checksum 'ships no checksums file'
run_install failed-checksum 'checksums download failed'
run_install no-checksum-output 'checksums download did not produce a file'
run_install missing-row 'expected exactly one checksum row'
run_install duplicate-row 'expected exactly one checksum row'
run_install invalid-digest 'invalid SHA-256 digest'
run_install mismatch 'checksum mismatch'
run_install no-sha-tool 'sha256sum or shasum is required'
run_install hash-failure 'SHA-256 calculation failed'
run_install empty-hash 'invalid computed SHA-256 digest'
run_install valid
run_install shasum

# The copy allows catalog generation without writing to the real checkout.
cp "$ROOT/scripts/sync.sh" "$FIXTURE/repo/scripts/"
cp -r "$ROOT/scripts/lib" "$FIXTURE/repo/scripts/"
printf '#!/bin/sh\nexit 0\n' > "$FIXTURE/repo/scripts/generate-package-manifests.sh"
chmod +x "$FIXTURE/repo/scripts/generate-package-manifests.sh"
printf 'demo|owner/source|\n' > "$FIXTURE/repo/products.txt"
jq -n --arg arc "$ARCHIVE" '
  {tag_name:"v1.0.0",draft:false,prerelease:false,body:"replacement notes",
    assets:([$arc,"checksums.txt"] | map({name:.}))}
' > "$FIXTURE/source.json"
cat > "$FIXTURE/old.json" <<'JSON'
{"tag_name":"demo/v1.0.0","name":"old title","body":"old notes","isDraft":false,"isPrerelease":true,"prerelease":true,"assets":[{"name":"old.txt"}]}
JSON
printf 'working prior asset\n' > "$FIXTURE/old.txt"
cat > "$FIXTURE/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$1/$2" in
  api/--paginate)
    case "$3" in
      repos/owner/source/releases*) cat "$FIXTURE/source-active.json" ;;
      repos/owner/dist/releases*) [[ ! -f "$FIXTURE/live.json" ]] || cat "$FIXTURE/live.json" ;;
      *) exit 2 ;;
    esac
    exit 0 ;;
  release/*) ;;
  *) echo "unexpected gh: $*" >&2; exit 2 ;;
esac
action="$2"; tag="$3"; shift 3
repo="" dir="" title="" notes="" query="" pre=false verify=false
files=()
while (( $# )); do
  case "$1" in
    --repo|-R) repo="$2"; shift 2 ;;
    --dir) dir="$2"; shift 2 ;;
    --title) title="$2"; shift 2 ;;
    --notes-file) notes="$2"; shift 2 ;;
    --prerelease) pre=true; shift ;;
    --verify-tag) verify=true; shift ;;
    --clobber|--yes) shift ;;
    --json) shift 2 ;;
    --jq) query="$2"; shift 2 ;;
    --cleanup-tag) echo 'repair must keep the existing Git tag' >&2; exit 2 ;;
    *) files+=("$1"); shift ;;
  esac
done
case "$action/$repo/$tag" in
  download/owner/source/v1.0.0)
    echo upstream-download >> "$FIXTURE/events"
    [[ "$CASE" != download-failure ]] || exit 1
    cp "$FIXTURE/upstream/"* "$dir/" ;;
  view/owner/dist/demo/v1.0.0)
    if [[ -n "$query" ]]; then
      jq -r "$query" "$FIXTURE/live.json"
    else
      cat "$FIXTURE/live.json"
    fi ;;
  download/owner/dist/demo/v1.0.0)
    echo backup >> "$FIXTURE/events"
    [[ "$CASE" != backup-failure ]] || exit 1
    cp "$FIXTURE/live-asset" "$dir/old.txt" ;;
  delete/owner/dist/demo/v1.0.0)
    [[ -f "$FIXTURE/live.json" ]] || exit 1
    echo delete >> "$FIXTURE/events"
    rm "$FIXTURE/live.json" "$FIXTURE/live-asset" ;;
  create/owner/dist/demo/v1.0.0)
    [[ ! -e "$FIXTURE/live.json" && "$verify" == true ]]
    if [[ "$title" == 'old title' ]]; then
      echo restore >> "$FIXTURE/events"
      [[ "$pre" == true && "$(cat "$notes")" == 'old notes' && "${#files[@]}" == 1 ]]
      [[ "${files[0]}" == */old.txt ]]
      cmp "$FIXTURE/old.txt" "${files[0]}"
      cp "${files[0]}" "$FIXTURE/live-asset"
      cp "$FIXTURE/old.json" "$FIXTURE/live.json"
    else
      echo publish >> "$FIXTURE/events"
      [[ "$title" == 'demo v1.0.0' && "$pre" == false && "${#files[@]}" == 2 ]]
      grep -Fq 'replacement notes' "$notes"
      cmp "$FIXTURE/upstream/$ARCHIVE" "${files[0]}"
      cmp "$FIXTURE/upstream/checksums.txt" "${files[1]}"
      if [[ "$CASE" == success ]]; then
        jq '.tag_name = "demo/v1.0.0"' "$FIXTURE/source.json" > "$FIXTURE/live.json"
        cp "${files[0]}" "$FIXTURE/live-asset"
      else
        # A failed or incomplete upload can leave a release behind.
        echo '{"tag_name":"demo/v1.0.0","assets":[]}' > "$FIXTURE/live.json"
        touch "$FIXTURE/live-asset"
        [[ "$CASE" != publish-failure ]]
      fi
    fi ;;
  *) echo "unexpected gh: $action $repo $tag" >&2; exit 2 ;;
esac
GH
chmod +x "$FIXTURE/bin/gh"

run_repair() {
  local mode="$1" expected="$2" events="$3" rc=0
  cp "$FIXTURE/old.json" "$FIXTURE/live.json"
  cp "$FIXTURE/old.txt" "$FIXTURE/live-asset"
  cp "$FIXTURE/source.json" "$FIXTURE/source-active.json"
  cp "$FIXTURE/good-checksums.txt" "$FIXTURE/upstream/checksums.txt"
  : > "$FIXTURE/events"
  case "$mode" in
    denied) jq '.assets[0].name = "bad.env"' "$FIXTURE/source.json" > "$FIXTURE/source-active.json" ;;
    checksum-failure) printf '%064d  %s\n' 0 "$ARCHIVE" > "$FIXTURE/upstream/checksums.txt" ;;
    no-upstream-checksums)
      jq '.assets[1].name = "notice.txt"' "$FIXTURE/source.json" > "$FIXTURE/source-active.json"
      printf 'notice\n' > "$FIXTURE/upstream/notice.txt" ;;
    missing-upstream-row)
      (cd "$FIXTURE/upstream" && cp "$ARCHIVE" other.txt && "$REAL_SHA" other.txt > checksums.txt) ;;
  esac
  (cd "$FIXTURE/repo" && CASE="$mode" PATH="$FIXTURE/hash:$FIXTURE/bin:$PATH" \
     GH_TOKEN=fixture DIST_REPO=owner/dist PRODUCTS_FILE="$FIXTURE/repo/products.txt" \
     bash scripts/sync.sh --product demo) > "$FIXTURE/output" 2>&1 || rc=$?
  printf 'CASE=%s bash scripts/sync.sh --product demo -> exit %s; events=[%s]\n' \
    "$mode" "$rc" "$(paste -sd, "$FIXTURE/events")"
  if [[ "$(cat "$FIXTURE/events")" != "$events" ]] || ! grep -Fq "$expected" "$FIXTURE/output"; then
    cat "$FIXTURE/output" >&2
    exit 1
  fi
  if [[ "$mode" == success ]]; then
    [[ "$rc" == 0 && "$(jq '.assets | length' "$FIXTURE/live.json")" == 2 ]]
    cmp "$FIXTURE/upstream/$ARCHIVE" "$FIXTURE/live-asset"
  else
    [[ "$rc" == 1 ]]
    cmp "$FIXTURE/old.json" "$FIXTURE/live.json"
    cmp "$FIXTURE/old.txt" "$FIXTURE/live-asset"
  fi
}

run_repair denied 'denied asset' ''
run_repair download-failure 'download failed' upstream-download
run_repair checksum-failure 'checksum mismatch' upstream-download
run_repair no-upstream-checksums 'repair requires upstream checksums' upstream-download
run_repair missing-upstream-row 'repair requires exactly one valid checksum' upstream-download
run_repair backup-failure 'could not back up prior assets' $'upstream-download\nbackup'
run_repair publish-failure 'restored prior release' $'upstream-download\nbackup\ndelete\npublish\ndelete\nrestore'
run_repair incomplete-publish 'restored prior release' $'upstream-download\nbackup\ndelete\npublish\ndelete\nrestore'
run_repair success 'synced=1 skipped=0 repaired=1 receipt-only=0 failed=0' $'upstream-download\nbackup\ndelete\npublish'
