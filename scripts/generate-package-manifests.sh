#!/usr/bin/env bash
# Generate public Homebrew and Scoop manifests from the already-mirrored
# yeisme-dist catalog. This script never reads private product repositories.
#
# Delegates manifest rendering (including scaena_matrix_complete and
# scaena_render_matrix atomic three-package group rules) to single-pass
# scripts/lib/dist_json.py.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CATALOG="$ROOT/catalog.json"
OUTPUT_ROOT="$ROOT"
RC_TAG=""
RC_RELEASE=""
RC_ROOT=""
RC_URL_BASE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --catalog) CATALOG="$2"; shift 2 ;;
    --output-root) OUTPUT_ROOT="$2"; shift 2 ;;
    --rc-tag) RC_TAG="$2"; shift 2 ;;
    --rc-release) RC_RELEASE="$2"; shift 2 ;;
    --rc-root) RC_ROOT="$2"; shift 2 ;;
    --rc-url-base) RC_URL_BASE="$2"; shift 2 ;;
    *) printf 'unknown flag: %s\n' "$1" >&2; exit 2 ;;
  esac
done

command -v python3 >/dev/null || { echo 'python3 required' >&2; exit 2; }
# Shared static Scaena package descriptors: install.sh embeds the same table;
# scripts/test-offline.sh keeps the two from drifting.
source "$SCRIPT_DIR/lib/scaena-packages.sh"

exec python3 "$SCRIPT_DIR/lib/dist_json.py" gen-manifests \
  --root "$ROOT" \
  --catalog "$CATALOG" \
  --output-root "$OUTPUT_ROOT" \
  --rc-tag "$RC_TAG" \
  --rc-release "$RC_RELEASE" \
  --rc-root "$RC_ROOT" \
  --rc-url-base "$RC_URL_BASE"
