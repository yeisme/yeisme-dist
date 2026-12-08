#!/usr/bin/env bash
# Local / CI sanity checks that do not require GitHub credentials.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
source "$ROOT/scripts/lib/common.sh"

fail=0
check() {
  if "$@"; then
    ok "$*"
  else
    bad "$*"
  fi
}

syntax_scripts=(
  scripts/sync.sh
  scripts/check.sh
  scripts/lib/common.sh
  scripts/lib/verify.sh
  scripts/lib/catalog.sh
  scripts/test-offline.sh
  scripts/test-release-safety.sh
  scripts/generate-package-manifests.sh
  scripts/test-scaena-packages.sh
  scripts/rc-channel.sh
  scripts/rollback-manifests.sh
  scripts/test-scaena-channels-lifecycle.sh
  scripts/test-single-slot.sh
  install.sh
)
for s in "${syntax_scripts[@]}"; do
  check bash -n "$s"
done

# Run independent offline sandbox test suites concurrently, then emit logs in deterministic order.
suite_tmp="$(mktemp -d)"
cleanup_tmp() { rm -rf "$suite_tmp"; }
trap cleanup_tmp EXIT

suite_cmds=(
  "scripts/test-offline.sh"
  "bash scripts/test-release-safety.sh"
  "scripts/test-scaena-packages.sh"
  "scripts/test-scaena-channels-lifecycle.sh"
  "scripts/test-single-slot.sh"
)
pids=()
for i in "${!suite_cmds[@]}"; do
  (
    eval "${suite_cmds[$i]}"
  ) >"$suite_tmp/$i.out" 2>"$suite_tmp/$i.err" &
  pids+=("$!")
done
for i in "${!suite_cmds[@]}"; do
  rc=0
  wait "${pids[$i]}" || rc=$?
  cat "$suite_tmp/$i.out"
  [[ -s "$suite_tmp/$i.err" ]] && cat "$suite_tmp/$i.err" >&2
  if [[ "$rc" -eq 0 ]]; then
    ok "${suite_cmds[$i]}"
  else
    bad "${suite_cmds[$i]}"
  fi
done

for req in "eikona|yeisme/eikona|" "credentialctl|yeisme/credentialctl|" "sonora|yeisme/sonora|" "forma|yeisme/forma|" "manju-hotlist|yeisme/manju-hotlist|" "drivebridge|yeisme/drivebridge|" "mcp-gateway|yeisme/mcp-gateway|" "manju|yeisme/yeisme-agent|manju/"; do
  pname="${req%%|*}"
  if ! grep -qE "^${req//|/\\|}" products.txt; then
    bad "products.txt missing $pname row"
  else
    ok "products.txt has $pname"
  fi
done

if [[ -f catalog.json ]]; then
  package_tmp="$suite_tmp/pkg_out"
  mkdir -p "$package_tmp"
  if scripts/generate-package-manifests.sh --output-root "$package_tmp" \
      && diff -ru Casks "$package_tmp/Casks" >/dev/null \
      && diff -ru bucket "$package_tmp/bucket" >/dev/null; then
    ok "public package manifests are generated from catalog.json"
  else
    bad "public package manifests are stale or cannot be generated"
  fi

  cask_products=(eikona pinax auctra scaena gitea-mcp sonora anatomia credentialctl)
  cask_files=()
  for product in "${cask_products[@]}"; do
    cask_files+=("Casks/$product.rb")
  done
  ruby_ok=1
  check_cask_syntax "${cask_files[@]}" || ruby_ok=0
  for product in "${cask_products[@]}"; do
    if [[ "$ruby_ok" -eq 1 && -f "Casks/$product.rb" ]] \
        && grep -q "github.com/yeisme/yeisme-dist/releases/download/$product/" "Casks/$product.rb"; then
      ok "Homebrew cask $product"
    else
      bad "Homebrew cask $product"
    fi
  done

  if [[ "$ruby_ok" -eq 1 ]] \
      && ! grep -q 'github.com/yeisme/eikona/releases/download' Casks/eikona.rb \
      && grep -q 'github.com/yeisme/yeisme-dist/releases/download/eikona/' Casks/eikona.rb \
      && grep -q 'eikona setup' Casks/eikona.rb \
      && grep -q 'eikona setup --yes' Casks/eikona.rb; then
    ok "Homebrew cask syntax, public download source, and setup hints"
  else
    bad "Homebrew cask must use the public yeisme-dist release"
  fi

  latest_eikona="$(jq -r '.products[] | select(.name == "eikona") | .latest' catalog.json)"
  latest_eikona_version="${latest_eikona#eikona/v}"
  missing_asset_catalog="$suite_tmp/missing_asset.json"
  missing_digest_catalog="$suite_tmp/missing_digest.json"
  jq --arg tag "$latest_eikona" --arg name "eikona-skills_${latest_eikona_version}.tar.gz" '
    (.products[] | select(.name == "eikona") | .releases[] | select(.tag == $tag) | .assets) -= [$name]
  ' catalog.json > "$missing_asset_catalog"
  if scripts/generate-package-manifests.sh --catalog "$missing_asset_catalog" --output-root "$package_tmp" >/dev/null 2>&1; then
    bad "package manifest generation accepted a missing Skills asset"
  else
    ok "package manifest generation fails on missing required assets"
  fi
  jq --arg tag "$latest_eikona" --arg name "eikona_${latest_eikona_version}_Darwin_arm64.tar.gz" '
    del(.products[] | select(.name == "eikona") | .releases[] | select(.tag == $tag) | .asset_digests[$name])
  ' catalog.json > "$missing_digest_catalog"
  if scripts/generate-package-manifests.sh --catalog "$missing_digest_catalog" --output-root "$package_tmp" >/dev/null 2>&1; then
    bad "package manifest generation accepted a missing archive digest"
  else
    ok "package manifest generation fails on missing archive digests"
  fi
fi

source scripts/lib/verify.sh
if denied credentialctl_0.3.0_darwin_aarch64.tar.gz credentialctl \
    || denied credentialctl_0.3.0_linux_x86_64.tar.gz.spdx.json credentialctl; then
  bad "credentialctl release asset allowlist"
else
  ok "credentialctl release archives and SBOMs bypass only the product-name tripwire"
fi
if denied credentialctl_secret.env credentialctl; then
  ok "credentialctl suspicious asset names remain denied"
else
  bad "credentialctl suspicious asset bypassed the denylist"
fi

credentialctl_catalog="$suite_tmp/credentialctl_catalog.json"
credentialctl_output="$suite_tmp/credentialctl_out"
mkdir -p "$credentialctl_output"
jq '
  .products = ([.products[] | select(.name != "credentialctl")] + [{
    name: "credentialctl",
    source_repo: "yeisme/credentialctl",
    latest: "credentialctl/v0.3.0",
    verified_latest: null,
    release_count: 1,
    releases: [{
      tag: "credentialctl/v0.3.0",
      version: "v0.3.0",
      published_at: "2026-09-04T00:00:00Z",
      prerelease: false,
      asset_count: 5,
      assets: [
        "credentialctl_0.3.0_darwin_aarch64.tar.gz",
        "credentialctl_0.3.0_darwin_x86_64.tar.gz",
        "credentialctl_0.3.0_linux_aarch64.tar.gz",
        "credentialctl_0.3.0_linux_x86_64.tar.gz",
        "credentialctl_0.3.0_windows_x86_64.zip"
      ],
      asset_digests: {
        "credentialctl_0.3.0_darwin_aarch64.tar.gz": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "credentialctl_0.3.0_darwin_x86_64.tar.gz": "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "credentialctl_0.3.0_linux_aarch64.tar.gz": "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
        "credentialctl_0.3.0_linux_x86_64.tar.gz": "sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        "credentialctl_0.3.0_windows_x86_64.zip": "sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
      }
    }]
  }])
' catalog.json > "$credentialctl_catalog"
if scripts/generate-package-manifests.sh --catalog "$credentialctl_catalog" --output-root "$credentialctl_output" \
    && check_cask_syntax "$credentialctl_output/Casks/credentialctl.rb" \
    && grep -q 'github.com/yeisme/yeisme-dist/releases/download/credentialctl/v#{version}/' \
      "$credentialctl_output/Casks/credentialctl.rb" \
    && grep -q 'skills add https://github.com/yeisme/yeisme-agent-my-skills' \
      "$credentialctl_output/Casks/credentialctl.rb" \
    && jq -e '.architecture["64bit"].hash and (.notes | any(contains("credentialctl-usage")))' \
      "$credentialctl_output/bucket/credentialctl.json" >/dev/null; then
  ok "credentialctl Homebrew/Scoop fixtures and Skill hint"
else
  bad "credentialctl Homebrew/Scoop fixture"
fi

anatomia_v4_catalog="$suite_tmp/anatomia_v4_catalog.json"
anatomia_v4_output="$suite_tmp/anatomia_v4_out"
mkdir -p "$anatomia_v4_output"
jq '
  .products = ([.products[] | select(.name != "anatomia")] + [{
    name: "anatomia",
    source_repo: "yeisme/anatomia",
    latest: "anatomia/v4.0.0",
    verified_latest: null,
    release_count: 1,
    releases: [{
      tag: "anatomia/v4.0.0",
      version: "v4.0.0",
      published_at: "2026-12-03T00:00:00Z",
      prerelease: false,
      asset_count: 6,
      assets: [
        "anatomia_4.0.0_Darwin_arm64.tar.gz",
        "anatomia_4.0.0_Darwin_x86_64.tar.gz",
        "anatomia_4.0.0_Linux_arm64.tar.gz",
        "anatomia_4.0.0_Linux_x86_64.tar.gz",
        "anatomia_4.0.0_Windows_x86_64.zip",
        "anatomia_4.0.0_Windows_arm64.zip"
      ],
      asset_digests: {
        "anatomia_4.0.0_Darwin_arm64.tar.gz": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
        "anatomia_4.0.0_Darwin_x86_64.tar.gz": "sha256:2222222222222222222222222222222222222222222222222222222222222222",
        "anatomia_4.0.0_Linux_arm64.tar.gz": "sha256:3333333333333333333333333333333333333333333333333333333333333333",
        "anatomia_4.0.0_Linux_x86_64.tar.gz": "sha256:4444444444444444444444444444444444444444444444444444444444444444",
        "anatomia_4.0.0_Windows_x86_64.zip": "sha256:5555555555555555555555555555555555555555555555555555555555555555",
        "anatomia_4.0.0_Windows_arm64.zip": "sha256:6666666666666666666666666666666666666666666666666666666666666666"
      }
    }]
  }])
' catalog.json > "$anatomia_v4_catalog"
if scripts/generate-package-manifests.sh --catalog "$anatomia_v4_catalog" --output-root "$anatomia_v4_output" \
    && check_cask_syntax "$anatomia_v4_output/Casks/anatomia.rb" \
    && grep -q 'github.com/yeisme/yeisme-dist/releases/download/anatomia/v#{version}/' \
      "$anatomia_v4_output/Casks/anatomia.rb" \
    && jq -e '
        .version == "4.0.0" and
        (.architecture["64bit"].hash == "5555555555555555555555555555555555555555555555555555555555555555") and
        (.architecture.arm64.hash == "6666666666666666666666666666666666666666666666666666666666666666") and
        (.architecture["64bit"].url | contains("github.com/yeisme/yeisme-dist/releases/download/anatomia/v4.0.0/"))
      ' "$anatomia_v4_output/bucket/anatomia.json" >/dev/null; then
  ok "anatomia v4 Homebrew/Scoop multi-platform fixture"
else
  bad "anatomia v4 Homebrew/Scoop fixture"
fi

# Single-pass batch validation of bucket/*.json, policy/credentialctl.json,
# suites/muweave-suite.json, products.txt, catalog.json, and receipts/*.json.
python3 "$ROOT/scripts/lib/dist_json.py" check-repo --root "$ROOT" || fail=1

if ! grep -qE '^KNOWN_FALLBACK=\(.*sonora' install.sh; then
  bad "install.sh fallback missing sonora"
else
  ok "install.sh fallback has sonora"
fi
if ! grep -qE '^KNOWN_FALLBACK=\(.*credentialctl' install.sh; then
  bad "install.sh fallback missing credentialctl"
else
  ok "install.sh fallback has credentialctl"
fi

help_out="$(bash install.sh --help)"
echo "$help_out" | grep -q 'usage: install.sh' || bad "install.sh --help"
echo "$help_out" | grep -q -- '--list' || bad "install.sh --help missing --list"
grep -q sonora <<<"$help_out" || bad "install.sh --help missing sonora"
grep -q credentialctl <<<"$help_out" || bad "install.sh --help missing credentialctl"
list_out="$(bash install.sh --list)"
echo "$list_out" | grep -q eikona || bad "install.sh --list missing eikona"
grep -q sonora <<<"$list_out" || bad "install.sh --list missing sonora"
grep -q credentialctl <<<"$list_out" || bad "install.sh --list missing credentialctl"
ok "install.sh --list"
grep -q 'eikona setup' install.sh || bad "install.sh missing Eikona setup hint"
grep -q 'eikona setup --yes' install.sh || bad "install.sh missing Eikona apply hint"
if bash install.sh 2>/dev/null; then
  bad "install.sh without product should exit non-zero"
else
  ok "install.sh requires product"
fi
if bash install.sh definitely-not-a-product 2>/dev/null; then
  bad "unknown product should exit non-zero"
else
  ok "install.sh rejects unknown product"
fi

exit "$fail"
