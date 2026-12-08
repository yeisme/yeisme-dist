#!/usr/bin/env bash
# Anonymous installer for Yeisme products mirrored in the public
# yeisme/yeisme-dist repository.
#
#   curl -fsSL https://raw.githubusercontent.com/yeisme/yeisme-dist/main/install.sh | bash -s <product> [version] [--to DIR]
#   curl -fsSL https://raw.githubusercontent.com/yeisme/yeisme-dist/main/install.sh | bash -s rollback <product> [version]
#
# Resolves the newest <product>/vX.Y.Z release (catalog.json first, then
# paginated GitHub Releases), picks the archive for the detected OS/arch,
# verifies it against the release checksums, extracts the binary, and
# installs it into the single authoritative slot:
#   ~/.local/share/yeisme/releases/<app>/<version>/<app>
#   ~/.local/share/yeisme/bin/<app>  -> releases/<app>/<version>/<app>
#   ~/.local/bin/<app>               -> ~/.local/share/yeisme/bin/<app>
# Override with --to DIR for direct single-file installation.
set -euo pipefail

DIST_REPO="${DIST_REPO:-yeisme/yeisme-dist}"
DIST_CATALOG_URL="${DIST_CATALOG_URL:-https://raw.githubusercontent.com/${DIST_REPO}/main/catalog.json}"
# Offline fixture tests override the GitHub API base with a local server.
DIST_API_BASE="${DIST_API_BASE:-https://api.github.com}"
YEISME_DATA_DIR="${YEISME_DATA_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/yeisme}"
YEISME_LOCAL_BIN_DIR="${YEISME_LOCAL_BIN_DIR:-${HOME}/.local/bin}"
DEST=""
CUSTOM_DEST=0
NO_LOCAL_BIN=0
ROLLBACK=0
product=""
version=""

KNOWN_FALLBACK=(eikona pinax auctra scaena gitea-mcp sonora anatomia mcp-gateway credentialctl forma drivebridge manju-hotlist template-registry manju)

# Static Scaena package aliases (scaena-v0-4-package-channels-v1): one catalog
# product "scaena", three public package names mapping to archive prefixes of
# the same Release. install.sh is curl-piped standalone, so the table is
# embedded here; scripts/lib/scaena-packages.sh and the offline fixture tests
# keep it from drifting against the manifest generator.
scaena_package_product() {
  case "$1" in
    scaena|scaena-api|scaena-production-worker) echo scaena ;;
    *) return 1 ;;
  esac
}
scaena_package_prefix() {
  case "$1" in
    scaena) echo "scaena_" ;;
    scaena-api) echo "scaena-api_" ;;
    scaena-production-worker) echo "scaena-production-worker_" ;;
    *) return 1 ;;
  esac
}

die() { echo "install: $*" >&2; exit 1; }

canonical_path() {
  local p="$1"
  if command -v readlink >/dev/null 2>&1; then
    local r
    if r="$(readlink -f "$p" 2>/dev/null)" && [[ -n "$r" ]]; then
      printf '%s\n' "$r"
      return 0
    fi
  fi
  local dir base
  if [[ "$p" == */* ]]; then
    dir="${p%/*}"
    base="${p##*/}"
    [[ -z "$dir" ]] && dir="/"
  else
    dir="."
    base="$p"
  fi
  if [[ -d "$dir" ]]; then
    printf '%s/%s\n' "$(cd -P "$dir" 2>/dev/null && pwd -P)" "$base"
    return 0
  fi
  printf '%s\n' "$p"
}

atomic_symlink() {
  local target="$1" link_path="$2"
  local link_dir tmp_link
  link_dir="${link_path%/*}"
  [[ "$link_dir" == "$link_path" ]] && link_dir="."
  mkdir -p "$link_dir"
  tmp_link="${link_dir}/.${package}.link.$$"
  rm -f "$tmp_link"
  ln -s "$target" "$tmp_link" || die "failed to create symlink $tmp_link -> $target"
  mv -f "$tmp_link" "$link_path" || { rm -f "$tmp_link"; die "failed to atomically update symlink $link_path"; }
}

atomic_write_file() {
  local content="$1" dest_path="$2"
  local dest_dir tmp_file
  dest_dir="${dest_path%/*}"
  [[ "$dest_dir" == "$dest_path" ]] && dest_dir="."
  mkdir -p "$dest_dir"
  tmp_file="${dest_dir}/.${package}.meta.$$"
  printf '%s\n' "$content" > "$tmp_file" || die "failed to write $tmp_file"
  mv -f "$tmp_file" "$dest_path" || { rm -f "$tmp_file"; die "failed to update $dest_path"; }
}

warn_path_shadows() {
  local pkg="$1" auth_bin="$2" slot_bin="${3:-$2}"
  local auth_real slot_real preferred_dir
  auth_real="$(canonical_path "$auth_bin")"
  slot_real="$(canonical_path "$slot_bin")"
  preferred_dir="${auth_bin%/*}"
  [[ "$preferred_dir" == "$auth_bin" ]] && preferred_dir="."

  local -a path_dirs=()
  local -a shadows=()
  local IFS=':'
  read -r -a path_dirs <<<"${PATH:-}"
  IFS=$' \t\n'

  local dir cand cand_real
  for dir in "${path_dirs[@]}"; do
    [[ -z "$dir" ]] && dir="."
    cand="${dir%/}/${pkg}"
    [[ -x "$cand" && ! -d "$cand" ]] || continue
    cand_real="$(canonical_path "$cand")"
    if [[ "$cand" == "$auth_bin" || "$cand" == "$slot_bin" || "$cand_real" == "$auth_real" || "$cand_real" == "$slot_real" ]]; then
      break
    fi
    shadows+=("$cand")
  done

  if [[ "${#shadows[@]}" -gt 0 ]]; then
    echo "install: WARNING: PATH shadow detected for '$pkg':" >&2
    local s
    for s in "${shadows[@]}"; do
      echo "  earlier on PATH: $s" >&2
    done
    echo "  authoritative:   $auth_bin" >&2
    echo "install: cleanup guidance (no files were deleted automatically):" >&2
    echo "  - Inspect or remove the stale copy (e.g. 'rm ${shadows[0]}' or 'brew uninstall $pkg' if Homebrew-managed)" >&2
    echo "  - Ensure '$preferred_dir' precedes shadowed directories in your PATH:" >&2
    echo "      export PATH=\"$preferred_dir:\$PATH\"" >&2
  fi
}

auth=()
[[ -n "${GH_TOKEN:-}" ]] && auth=(-H "Authorization: Bearer $GH_TOKEN")

curl_json() {
  curl -fsSL --retry 3 --retry-delay 2 "${auth[@]}" "$1"
}

load_catalog() {
  if [[ -f catalog.json ]]; then
    cat catalog.json
    return 0
  fi
  curl_json "$DIST_CATALOG_URL" 2>/dev/null || true
}

product_list() {
  if [[ -f products.txt ]]; then
    awk -F'|' '/^[[:space:]]*#/ {next} NF>=2 {gsub(/[[:space:]]/,"",$1); if($1!="") print $1}' products.txt
    return
  fi
  printf '%s\n' "${KNOWN_FALLBACK[@]}"
}

list_products() {
  local catalog
  catalog="$(load_catalog 2>/dev/null || true)"
  if [[ -n "$catalog" ]]; then
    if command -v jq >/dev/null 2>&1; then
      jq -r '.products[] | "\(.name)  \(.latest // "-")  \(.release_count) releases"' <<<"$catalog"
    else
      sed -n 's/^[[:space:]]*"name": "\([^"]*\)",[[:space:]]*$/\1/p' <<<"$catalog"
    fi
    return
  fi
  product_list
}

usage() {
  local products
  products="$(product_list | paste -sd, - | sed 's/,/, /g')"
  cat <<EOF
usage: install.sh <product> [version] [--to DIR] [--no-local-bin]
       install.sh rollback <product> [version]
       install.sh <product> --rollback [version]
       install.sh --list

  product        one of: ${products:-eikona, pinax, auctra, scaena, gitea-mcp, sonora, anatomia, mcp-gateway, credentialctl, forma, drivebridge, manju-hotlist}
  version        vX.Y.Z (default: newest release); plain X.Y.Z also accepted
  --to DIR       direct install directory (disables single-slot symlink layout)
  --no-local-bin skip updating ~/.local/bin/<product> symlink in single-slot mode
  --rollback     revert the authoritative slot symlink to the previous installed release
  --list         print mirrored products and latest tags

  Default single-slot layout:
    binary:  ~/.local/share/yeisme/releases/<app>/<version>/<app>
    slot:    ~/.local/share/yeisme/bin/<app> -> releases/<app>/<version>/<app>
    link:    ~/.local/bin/<app> -> ~/.local/share/yeisme/bin/<app>

  Installation requires release checksums and sha256sum or shasum.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --to)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      DEST="$2"
      CUSTOM_DEST=1
      shift 2
      ;;
    --no-local-bin) NO_LOCAL_BIN=1; shift ;;
    --rollback) ROLLBACK=1; shift ;;
    rollback)
      if [[ -z "$product" && "$ROLLBACK" -eq 0 ]]; then
        ROLLBACK=1
        shift
      else
        if [[ -z "$product" ]]; then product="$1"
        elif [[ -z "$version" ]]; then version="$1"
        else usage >&2; exit 2; fi
        shift
      fi
      ;;
    --list) list_products; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    *)
      if [[ -z "$product" ]]; then product="$1"
      elif [[ -z "$version" ]]; then version="$1"
      else usage >&2; exit 2; fi
      shift ;;
  esac
done
[[ -n "$product" ]] || { usage >&2; exit 2; }

# Resolve Scaena package aliases before any catalog/tag handling: the catalog
# product stays "scaena"; the requested package name drives archive prefix
# and installed binary. Everything else is untouched.
package="$product"
if alias_product="$(scaena_package_product "$product")"; then
  product="$alias_product"
fi

do_rollback() {
  local slot_releases_dir="${YEISME_DATA_DIR}/releases/${package}"
  local slot_bin_dir="${YEISME_DATA_DIR}/bin"
  local slot_link="${slot_bin_dir}/${package}"
  local prev_file="${slot_releases_dir}/.previous"
  local current_target="" target=""

  if [[ -L "$slot_link" ]]; then
    current_target="$(readlink "$slot_link" 2>/dev/null || true)"
  elif [[ -x "$slot_link" ]]; then
    current_target="$slot_link"
  fi

  if [[ -n "$version" ]]; then
    local want_ver="$version"
    want_ver="${want_ver##*/}"
    case "$want_ver" in
      v*) ;;
      *) want_ver="v${want_ver}" ;;
    esac
    target="${slot_releases_dir}/${want_ver}/${package}"
    [[ -x "$target" ]] || die "installed release '$want_ver' not found for '$package' at $target"
  else
    if [[ -f "$prev_file" ]]; then
      local recorded
      recorded="$(head -n1 "$prev_file" 2>/dev/null || true)"
      if [[ -n "$recorded" && "$recorded" != "$current_target" && -x "$recorded" ]]; then
        target="$recorded"
      fi
    fi
    if [[ -z "$target" && -d "$slot_releases_dir" ]]; then
      local cand
      while IFS= read -r cand; do
        [[ -n "$cand" && -x "$cand" && "$cand" != "$current_target" ]] || continue
        target="$cand"
        break
      done < <(find "$slot_releases_dir" -mindepth 2 -maxdepth 2 -type f -name "$package" 2>/dev/null | sort -r)
    fi
    [[ -n "$target" ]] || die "no previous release found for '$package' in $slot_releases_dir"
  fi

  if [[ -n "$current_target" && "$current_target" != "$target" && -x "$current_target" ]]; then
    atomic_write_file "$current_target" "$prev_file"
  fi
  atomic_symlink "$target" "$slot_link"
  local auth_bin="$slot_link"
  if [[ "$NO_LOCAL_BIN" -eq 0 ]]; then
    atomic_symlink "$slot_link" "${YEISME_LOCAL_BIN_DIR}/${package}"
    auth_bin="${YEISME_LOCAL_BIN_DIR}/${package}"
  fi
  echo "install: rolled back $package -> $target"
  echo "install: slot: $slot_link -> $target"
  if [[ "$NO_LOCAL_BIN" -eq 0 ]]; then
    echo "install: link: ${YEISME_LOCAL_BIN_DIR}/${package} -> $slot_link"
  fi
  "$slot_link" --version 2>/dev/null || true
  warn_path_shadows "$package" "$auth_bin" "$slot_link"
}

if [[ "$ROLLBACK" -eq 1 ]]; then
  do_rollback
  exit 0
fi

if [[ -n "$version" ]]; then
  case "$version" in
    "$package"/*|"$product"/*) ;;
    v*) version="$product/$version" ;;
    *) version="$product/v$version" ;;
  esac
fi

os="$(uname -s)"
arch="$(uname -m)"
case "$os" in
  Linux) os_re='[Ll]inux' ;;
  Darwin) os_re='[Dd]arwin|[Mm]ac[Oo][Ss]' ;;
  *) die "unsupported OS '$os' (use the release archives directly)" ;;
esac
case "$arch" in
  x86_64|amd64) arch_re='(x86_64|amd64)' ;;
  arm64|aarch64) arch_re='(arm64|aarch64)' ;;
  *) die "unsupported arch '$arch'" ;;
esac
# Scaena v0.4 archive names use goreleaser goos/goarch tokens.
os_token="linux"; [[ "$os" == "Darwin" ]] && os_token="darwin"
arch_token="amd64"; [[ "$arch" == "arm64" || "$arch" == "aarch64" ]] && arch_token="arm64"

catalog_has_product() {
  local catalog="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -e --arg p "$product" '(.products // []) | any(.name == $p)' <<<"$catalog" >/dev/null 2>&1
  else
    grep -q "\"name\": \"$product\"" <<<"$catalog"
  fi
}

latest_from_catalog() {
  local catalog="$1"
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg p "$product" '
      (.products // [])[]
      | select(.name == $p)
      | .latest // empty
    ' <<<"$catalog" | head -n1
  else
    # Fallback: first <product>/v* tag_name-shaped latest field after the product object.
    grep -A20 "\"name\": \"$product\"" <<<"$catalog" | grep -o "\"latest\": \"[^\"]*\"" | head -n1 | sed 's/.*: "//;s/"$//'
  fi
}

latest_from_api() {
  local page=1 json tag
  while [[ "$page" -le 20 ]]; do
    json="$(curl_json "$DIST_API_BASE/repos/$DIST_REPO/releases?per_page=100&page=$page" 2>/dev/null || true)"
    [[ -n "$json" ]] || return 1
    if command -v jq >/dev/null 2>&1; then
      if [[ "$(jq -r 'length' <<<"$json" 2>/dev/null || echo 0)" -eq 0 ]]; then
        return 1
      fi
      tag="$(jq -r --arg p "$product/" '
        [.[] | select(.draft != true) | .tag_name | select(startswith($p))]
        | .[0] // empty
      ' <<<"$json")"
    else
      if grep -q '^\[\]$' <<<"$json"; then
        return 1
      fi
      tag="$(grep -o "\"tag_name\": \"${product}/[^\"]*\"" <<<"$json" | head -n1 | sed 's/.*: "//;s/"$//')"
    fi
    [[ -n "$tag" ]] && { printf '%s\n' "$tag"; return 0; }
    page=$((page+1))
  done
  return 1
}

catalog="$(load_catalog || true)"
if [[ -n "$catalog" ]]; then
  catalog_has_product "$catalog" || die "unknown product '$product' (not in catalog.json)"
fi

rel_tag="$version"
if [[ -z "$rel_tag" ]]; then
  if [[ -n "$catalog" ]]; then
    rel_tag="$(latest_from_catalog "$catalog" || true)"
  fi
  if [[ -z "$rel_tag" || "$rel_tag" == "null" ]]; then
    rel_tag="$(latest_from_api || true)"
  fi
  [[ -n "$rel_tag" && "$rel_tag" != "null" ]] || die "no release found for '$product' in $DIST_REPO"
fi

rel_json="$(curl_json "$DIST_API_BASE/repos/$DIST_REPO/releases/tags/$rel_tag")" \
  || die "release $rel_tag not found"

if command -v jq >/dev/null 2>&1; then
  urls="$(jq -r '.assets[].browser_download_url' <<<"$rel_json")"
else
  urls="$(grep -o '"browser_download_url": "[^"]*"' <<<"$rel_json" | sed 's/"browser_download_url": "//;s/"$//')"
fi
[[ -n "$urls" ]] || die "release $rel_tag has no assets"

# Prefer the main binary archive over installer bundles, Linux packages, and SBOMs.
pick_archive() {
  local pattern="$1"
  printf '%s\n' "$urls" \
    | grep -E "$pattern" \
    | grep -vE '\.(spdx|sbom)\.json$' \
    | grep -v -- '-installer' \
    | grep -vE '\.(deb|rpm|apk)$' \
    | head -n1 || true
}

asset_url="$(pick_archive "[-_]${os_re}[-_]${arch_re}\.(tar\.gz|tgz|zip)$")"
if [[ -z "$asset_url" ]]; then
  asset_url="$(printf '%s\n' "$urls" \
    | grep -E "[-_]${os_re}[-_]${arch_re}\.(tar\.gz|tgz|zip)$" \
    | grep -vE '\.(spdx|sbom)\.json$' \
    | head -n1 || true)"
fi
# Scaena packages anchor on the exact "<prefix><goos>_<goarch>" asset name so
# "scaena_" can never match "scaena-api_" or "scaena-production-worker_"
# archives living in the same Release.
if package_prefix="$(scaena_package_prefix "$package")"; then
  asset_url=""
  for exact_name in \
    "${package_prefix}${os_token}_${arch_token}.tar.gz" \
    "${package_prefix}${os_token}_${arch_token}.zip"; do
    # Anchor on the full basename with -E: grep -F would treat "$" as a
    # literal character and never match, and an unanchored match could pick
    # up "<archive>.sbom.json" sidecar assets from the same Release.
    if asset_url="$(printf '%s\n' "$urls" | grep -E "/${exact_name//./\\.}$" | head -n1)"; then
      [[ -n "$asset_url" ]] && break
    fi
  done
fi
[[ -n "$asset_url" ]] || die "no $os/$arch archive in $rel_tag"

ck_url="$(awk '/checksums[^/]*\.txt$/ { print; exit }' <<<"$urls")" \
  || die "could not select release checksums file"
[[ -n "$ck_url" ]] || die "release $rel_tag ships no checksums file"

if command -v sha256sum >/dev/null 2>&1; then
  hash_cmd=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then
  hash_cmd=(shasum -a 256)
else
  die "sha256sum or shasum is required to verify the archive"
fi

TMP="$(mktemp -d)" || die "could not create a temporary directory"
trap 'rm -rf "$TMP"' EXIT
archive_name="${asset_url##*/}"
archive="$TMP/archive"
ckfile="$TMP/checksums"
curl -fsSL --retry 3 --retry-delay 2 -o "$ckfile" "$ck_url" \
  || die "checksums download failed: $ck_url"
[[ -f "$ckfile" ]] || die "checksums download did not produce a file"

# Compare the whole filename, not a substring (e.g. an SBOM sidecar).
# Accept the GNU binary marker, a relative ./ prefix, and CRLF line endings.
want="$(LC_ALL=C EXPECTED="$archive_name" awk '
  { sub(/\r$/, "") }
  NF >= 2 {
    name = $0
    sub(/^[[:blank:]]*[^[:blank:]]+[[:blank:]]+/, "", name)
    sub(/^\*/, "", name)
    sub(/^\.\//, "", name)
    if (name == ENVIRON["EXPECTED"]) { count++; digest = tolower($1) }
  }
  END { if (count != 1) exit 1; print digest }
' "$ckfile")" || die "expected exactly one checksum row for $archive_name"
[[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "invalid SHA-256 digest for $archive_name"

curl -fsSL --retry 3 --retry-delay 2 -o "$archive" "$asset_url" \
  || die "download failed: $asset_url"
[[ -f "$archive" ]] || die "archive download did not produce a file"
got="$("${hash_cmd[@]}" < "$archive")" || die "SHA-256 calculation failed for $archive_name"
got="${got%%[[:space:]]*}"
[[ "$got" =~ ^[0-9a-fA-F]{64}$ ]] || die "invalid computed SHA-256 digest for $archive_name"
got="$(LC_ALL=C tr 'A-F' 'a-f' <<<"$got")" || die "could not normalize SHA-256 digest"
[[ "$got" == "$want" ]] || die "checksum mismatch for $archive_name"
echo "install: checksum ok ($archive_name)"

mkdir -p "$TMP/extract"
case "$asset_url" in
  *.zip) unzip -q "$archive" -d "$TMP/extract" || die "unzip failed" ;;
  *) tar -xzf "$archive" -C "$TMP/extract" || die "extract failed" ;;
esac

bin="$(find "$TMP/extract" -type f -name "$package" | head -n1 || true)"
if [[ -z "$bin" ]]; then
  bin="$(find "$TMP/extract" -type f -name "${package}.exe" | head -n1 || true)"
fi
if [[ -z "$bin" ]]; then
  bin="$(find "$TMP/extract" -type f -executable | grep -vE '\.(txt|md|json|yml|yaml)$' | head -n1 || true)"
fi
if [[ -z "$bin" ]]; then
  bin="$(find "$TMP/extract" -type f -exec du -k {} + 2>/dev/null | sort -rn | head -n1 | cut -f2-)"
fi
[[ -n "$bin" && -f "$bin" ]] || die "no binary found inside the archive"

release_version="${rel_tag##*/}"
[[ -n "$release_version" && "$release_version" != "." && "$release_version" != ".." && "$release_version" != */* ]] \
  || die "invalid release version derived from tag '$rel_tag'"

if [[ "$CUSTOM_DEST" -eq 1 ]]; then
  mkdir -p "$DEST"
  smoke_ok=0
  if command -v mv >/dev/null 2>&1; then
    staged_bin="$DEST/.${package}.tmp.$$"
    install -m 0755 "$bin" "$staged_bin" || die "install staging to $DEST failed"
    if "$staged_bin" --version 2>/dev/null; then
      smoke_ok=1
    fi
    mv -f "$staged_bin" "$DEST/$package" || { rm -f "$staged_bin"; die "install to $DEST failed"; }
  else
    install -m 0755 "$bin" "$DEST/$package" || die "install to $DEST failed"
    if "$DEST/$package" --version 2>/dev/null; then
      smoke_ok=1
    fi
  fi
  echo "install: $package $rel_tag -> $DEST/$package"
  if [[ "$smoke_ok" -eq 0 ]]; then
    echo "install: done (run '$DEST/$package --version' yourself)"
  fi
  if [[ ":$PATH:" != *":$DEST:"* ]]; then
    echo "install: add $DEST to PATH, for example:"
    echo "  export PATH=\"$DEST:\$PATH\""
  fi
  warn_path_shadows "$package" "$DEST/$package" "$DEST/$package"
  installed_bin="$DEST/$package"
else
  slot_releases_dir="${YEISME_DATA_DIR}/releases/${package}"
  release_dir="${slot_releases_dir}/${release_version}"
  release_bin="${release_dir}/${package}"
  slot_bin_dir="${YEISME_DATA_DIR}/bin"
  slot_link="${slot_bin_dir}/${package}"
  prev_file="${slot_releases_dir}/.previous"

  mkdir -p "$release_dir" "$slot_bin_dir"
  staged_bin="${release_dir}/.${package}.tmp.$$"
  install -m 0755 "$bin" "$staged_bin" || die "install staging to $release_dir failed"

  # Smoke check before atomic cutover so broken binaries never flip the slot.
  smoke_ok=0
  if "$staged_bin" --version 2>/dev/null; then
    smoke_ok=1
  fi

  mv -f "$staged_bin" "$release_bin" || { rm -f "$staged_bin"; die "atomic release install to $release_bin failed"; }

  prev_target=""
  if [[ -L "$slot_link" ]]; then
    prev_target="$(readlink "$slot_link" 2>/dev/null || true)"
  fi
  if [[ -n "$prev_target" && "$prev_target" != "$release_bin" && -x "$prev_target" ]]; then
    atomic_write_file "$prev_target" "$prev_file"
  fi

  atomic_symlink "$release_bin" "$slot_link"
  auth_bin="$slot_link"
  preferred_dir="$slot_bin_dir"
  if [[ "$NO_LOCAL_BIN" -eq 0 ]]; then
    atomic_symlink "$slot_link" "${YEISME_LOCAL_BIN_DIR}/${package}"
    auth_bin="${YEISME_LOCAL_BIN_DIR}/${package}"
    preferred_dir="${YEISME_LOCAL_BIN_DIR}"
  fi

  echo "install: $package $rel_tag -> $release_bin"
  echo "install: slot: $slot_link -> $release_bin"
  if [[ "$NO_LOCAL_BIN" -eq 0 ]]; then
    echo "install: link: ${YEISME_LOCAL_BIN_DIR}/${package} -> $slot_link"
  fi
  if [[ "$smoke_ok" -eq 0 ]]; then
    echo "install: done (run '$auth_bin --version' yourself)"
  fi
  if [[ ":$PATH:" != *":$preferred_dir:"* && ":$PATH:" != *":$slot_bin_dir:"* ]]; then
    echo "install: add $preferred_dir to PATH, for example:"
    echo "  export PATH=\"$preferred_dir:\$PATH\""
  fi
  warn_path_shadows "$package" "$auth_bin" "$slot_link"
  installed_bin="$auth_bin"
fi

if [[ "$product" == "eikona" ]]; then
  echo "install: next (preview): ${installed_bin%/eikona}/eikona setup"
  echo "install: next (apply):   ${installed_bin%/eikona}/eikona setup --yes"
fi
