#!/usr/bin/env bash
# test-single-slot.sh — offline unit/smoke tests for the single-authoritative-slot
# anti-drift installer model, rollback, PATH shadow detection, and Tier-1 catalog.
# Requires zero network access and zero credentials.
set -euo pipefail

REAL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$REAL_ROOT/scripts/lib/common.sh"
require_cmds jq sha256sum tar python3

SBX="$(mktemp -d)"
trap 'rm -rf "$SBX"' EXIT
fail=0

mkdir -p "$SBX"/{bin,rel,api/repos/yeisme/yeisme-dist/releases/tags/demo,run,home}

# Stub curl to serve local fixture files only.
cat > "$SBX/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
out="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -H|--retry|--retry-delay) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  file://*)
    src="${url#file://}"
    [[ -f "$src" ]] || exit 22
    if [[ -n "$out" ]]; then cp "$src" "$out"; else cat "$src"; fi
    ;;
  *)
    echo "unexpected remote curl URL in offline test: $url" >&2
    exit 22
    ;;
esac
CURL
cat > "$SBX/bin/uname" <<'UNAME'
#!/usr/bin/env bash
case "${1:-}" in
  -s) echo Linux ;;
  -m) echo x86_64 ;;
  *) exit 2 ;;
esac
UNAME
chmod +x "$SBX/bin/curl" "$SBX/bin/uname"

build_demo_release() {
  local ver="$1"
  local rel_dir="$SBX/rel/$ver"
  local stage="$SBX/stage-$ver"
  local arc="demo_${ver#v}_linux_amd64.tar.gz"
  mkdir -p "$rel_dir" "$stage"
  cat > "$stage/demo" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --version) echo "demo $ver" ;;
  *) echo "demo $ver ok" ;;
esac
EOF
  chmod +x "$stage/demo"
  tar -czf "$rel_dir/$arc" -C "$stage" demo
  (cd "$rel_dir" && sha256sum "$arc" > checksums.txt)
  jq -n --arg tag "demo/$ver" --arg base "file://$rel_dir" --arg arc "$arc" '
    {
      tag_name: $tag,
      draft: false,
      prerelease: false,
      assets: [
        {name: $arc, browser_download_url: ($base + "/" + $arc)},
        {name: "checksums.txt", browser_download_url: ($base + "/checksums.txt")}
      ]
    }
  ' > "$SBX/api/repos/yeisme/yeisme-dist/releases/tags/demo/$ver"
}

build_demo_release v1.0.0
build_demo_release v1.1.0

jq -n '{
  schema_version: 1,
  products: [
    {
      name: "demo",
      source_repo: "yeisme/demo",
      latest: "demo/v1.1.0",
      verified_latest: null,
      release_count: 2,
      releases: []
    }
  ]
}' > "$SBX/run/catalog.json"

run_inst() {
  local extra_path="${1:-}"
  shift
  local p="$SBX/bin:$PATH"
  [[ -n "$extra_path" ]] && p="$extra_path:$p"
  (
    cd "$SBX/run"
    HOME="$SBX/home" \
    XDG_DATA_HOME="$SBX/home/.local/share" \
    DIST_API_BASE="file://$SBX/api" \
    DIST_REPO="yeisme/yeisme-dist" \
    PATH="$p" \
    bash "$REAL_ROOT/install.sh" "$@"
  )
}

# 1. Single-slot atomic install of v1.0.0
t_single_slot_install() {
  rm -rf "$SBX/home/.local"
  run_inst "" demo v1.0.0 >/dev/null || return 1
  local rel="$SBX/home/.local/share/yeisme/releases/demo/v1.0.0/demo"
  local slot="$SBX/home/.local/share/yeisme/bin/demo"
  local link="$SBX/home/.local/bin/demo"
  [[ -x "$rel" && ! -L "$rel" ]] || return 1
  [[ -L "$slot" && "$(readlink "$slot")" == "$rel" ]] || return 1
  [[ -L "$link" && "$(readlink "$link")" == "$slot" ]] || return 1
  [[ "$("$link" --version)" == "demo v1.0.0" ]]
}

# 2. Upgrade from v1.0.0 -> v1.1.0 preserves v1.0.0 and records .previous
t_single_slot_upgrade() {
  run_inst "" demo v1.1.0 >/dev/null || return 1
  local rel_old="$SBX/home/.local/share/yeisme/releases/demo/v1.0.0/demo"
  local rel_new="$SBX/home/.local/share/yeisme/releases/demo/v1.1.0/demo"
  local slot="$SBX/home/.local/share/yeisme/bin/demo"
  local link="$SBX/home/.local/bin/demo"
  local prev="$SBX/home/.local/share/yeisme/releases/demo/.previous"
  [[ -x "$rel_old" && -x "$rel_new" ]] || return 1
  [[ "$(readlink "$slot")" == "$rel_new" ]] || return 1
  [[ "$(readlink "$link")" == "$slot" ]] || return 1
  [[ -f "$prev" && "$(cat "$prev")" == "$rel_old" ]] || return 1
  [[ "$("$link" --version)" == "demo v1.1.0" ]]
}

# 3. Rollback via `rollback <app>`, `<app> --rollback`, and explicit version
t_single_slot_rollback() {
  local rel_old="$SBX/home/.local/share/yeisme/releases/demo/v1.0.0/demo"
  local rel_new="$SBX/home/.local/share/yeisme/releases/demo/v1.1.0/demo"
  local slot="$SBX/home/.local/share/yeisme/bin/demo"
  local link="$SBX/home/.local/bin/demo"

  # Rollback from v1.1.0 -> v1.0.0 using `rollback demo`
  run_inst "" rollback demo >/dev/null || return 1
  [[ "$(readlink "$slot")" == "$rel_old" ]] || return 1
  [[ "$(readlink "$link")" == "$slot" ]] || return 1
  [[ "$("$link" --version)" == "demo v1.0.0" ]] || return 1

  # Toggle rollback back to v1.1.0 using `demo --rollback`
  run_inst "" demo --rollback >/dev/null || return 1
  [[ "$(readlink "$slot")" == "$rel_new" ]] || return 1
  [[ "$("$link" --version)" == "demo v1.1.0" ]] || return 1

  # Explicit version rollback: `rollback demo v1.0.0`
  run_inst "" rollback demo v1.0.0 >/dev/null || return 1
  [[ "$(readlink "$slot")" == "$rel_old" ]] || return 1
  [[ "$("$link" --version)" == "demo v1.0.0" ]] || return 1

  # Fail-closed when no previous release exists for an unknown/single-version app
  if run_inst "" rollback never-installed >/dev/null 2>&1; then
    return 1
  fi
  return 0
}

# 4. --no-local-bin updates only the authoritative slot, not ~/.local/bin
t_no_local_bin_flag() {
  rm -rf "$SBX/home/.local"
  run_inst "" demo v1.0.0 --no-local-bin >/dev/null || return 1
  local slot="$SBX/home/.local/share/yeisme/bin/demo"
  local link="$SBX/home/.local/bin/demo"
  [[ -L "$slot" && ! -e "$link" ]]
}

# 5. PATH shadow detection warns with guidance and never deletes user files
t_path_shadow_warning() {
  rm -rf "$SBX/home/.local" "$SBX/fake-gobin"
  mkdir -p "$SBX/fake-gobin"
  cat > "$SBX/fake-gobin/demo" <<'STALE'
#!/usr/bin/env bash
echo "demo v0.1.0-stale"
STALE
  chmod +x "$SBX/fake-gobin/demo"

  # Case A: stale ~/go/bin precedes ~/.local/bin -> MUST warn, MUST NOT delete
  local err_file="$SBX/shadow.err"
  run_inst "$SBX/fake-gobin:$SBX/home/.local/bin" demo v1.1.0 >/dev/null 2>"$err_file" || return 1
  grep -q "WARNING: PATH shadow detected for 'demo'" "$err_file" || return 1
  grep -q "$SBX/fake-gobin/demo" "$err_file" || return 1
  grep -q "no files were deleted automatically" "$err_file" || return 1
  grep -q "export PATH=" "$err_file" || return 1
  [[ -x "$SBX/fake-gobin/demo" ]] || return 1

  # Case B: ~/.local/bin precedes stale ~/go/bin -> MUST NOT warn
  local clean_err="$SBX/clean.err"
  run_inst "$SBX/home/.local/bin:$SBX/fake-gobin" demo v1.1.0 >/dev/null 2>"$clean_err" || return 1
  if grep -q "PATH shadow detected" "$clean_err"; then
    return 1
  fi
  return 0
}

# 6. Catalog & products.txt validation for all Tier-1 products + manju compat
t_tier1_catalog_contract() {
  local p
  for p in eikona pinax auctra scaena gitea-mcp sonora anatomia mcp-gateway credentialctl forma drivebridge manju-hotlist manju; do
    grep -qE "^${p}\|" "$REAL_ROOT/products.txt" || { echo "missing $p in products.txt" >&2; return 1; }
    jq -e --arg p "$p" '(.products // []) | any(.name == $p)' "$REAL_ROOT/catalog.json" >/dev/null \
      || { echo "missing $p in catalog.json" >&2; return 1; }
  done
  local list_out help_out
  list_out="$(cd "$REAL_ROOT" && bash install.sh --list)"
  help_out="$(cd "$REAL_ROOT" && bash install.sh --help)"
  for p in forma drivebridge manju-hotlist mcp-gateway manju; do
    grep -qE "^${p}[[:space:]]" <<<"$list_out" || { echo "missing $p in --list" >&2; return 1; }
    grep -q "$p" <<<"$help_out" || { echo "missing $p in --help" >&2; return 1; }
  done
  grep -q -- '--rollback' <<<"$help_out" || return 1
  grep -q 'releases/<app>/<version>/<app>' <<<"$help_out" || return 1
  return 0
}

tests=(
  t_single_slot_install
  t_single_slot_upgrade
  t_single_slot_rollback
  t_no_local_bin_flag
  t_path_shadow_warning
  t_tier1_catalog_contract
)

for t in "${tests[@]}"; do
  if "$t"; then ok "$t"; else bad "$t"; fi
done

if [[ "$fail" -ne 0 ]]; then
  echo "single-slot tests: FAILED" >&2
  exit 1
fi
echo "single-slot tests: ${#tests[@]}/${#tests[@]} passed"
