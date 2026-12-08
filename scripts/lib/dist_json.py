#!/usr/bin/env python3
"""Shared JSON/manifest/verification helper for yeisme-dist shell scripts."""

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

DIST_URL_BASE_DEFAULT = "https://github.com/yeisme/yeisme-dist/releases/download"
SCAENA_PKGS = ("scaena", "scaena-api", "scaena-production-worker")
SCAENA_DESCS = {
    "scaena": "CLI and agent runtime for AI drama production workflows",
    "scaena-api": "Production API control plane for AI drama production",
    "scaena-production-worker": "Durable production worker for AI drama generation",
}
SCAENA_MATRIX_PAIRS = (
    ("linux", "amd64"),
    ("linux", "arm64"),
    ("darwin", "amd64"),
    ("darwin", "arm64"),
    ("windows", "amd64"),
    ("windows", "arm64"),
)
SHA256_RE = re.compile(r"^sha256:([0-9a-f]{64})$")
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_denied(name: str, product: str = "") -> bool:
    low = os.path.basename(name).lower()
    if product == "credentialctl" and re.match(
        r"^credentialctl_[0-9]+\.[0-9]+\.[0-9]+_(darwin|linux)_(aarch64|x86_64)\.tar\.gz(\.spdx\.json)?$"
        r"|^credentialctl_[0-9]+\.[0-9]+\.[0-9]+_windows_x86_64\.zip(\.spdx\.json)?$",
        low,
    ):
        return False
    if any(tok in low for tok in ("token", "secret", "credential", "id_rsa")):
        return True
    return low.endswith((".pem", ".key", ".env", ".p12", ".kdbx"))


def emit_fail(reason: str, detail: dict | None = None) -> None:
    print(
        json.dumps(
            {"status": "failed", "reason": reason, "detail": detail or {}},
            separators=(",", ":"),
        )
    )


def atomic_write_text(dest: Path, content: str) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=str(dest.parent), prefix=".tmp.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.replace(tmp_name, dest)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


# ---------------------------------------------------------------------------
# gen-manifests
# ---------------------------------------------------------------------------


def load_catalog_release(root: Path, catalog: dict, product: str) -> tuple[str, str, dict]:
    prod_entry = next((p for p in catalog.get("products", []) if p.get("name") == product), None)
    tag = prod_entry.get("latest") if prod_entry else None
    if not isinstance(tag, str) or not tag:
        print(f"unsupported {product} latest tag: {tag or ''}", file=sys.stderr)
        sys.exit(1)
    prefix = f"{product}/v"
    if not tag.startswith(prefix):
        print(f"unsupported {product} latest tag: {tag}", file=sys.stderr)
        sys.exit(1)
    version = tag[len(prefix):]
    if not SEMVER_RE.match(version):
        print(f"unsupported {product} latest tag: {tag}", file=sys.stderr)
        sys.exit(1)
    rel = next((r for r in prod_entry.get("releases", []) if r.get("tag") == tag), None)
    if rel is None:
        print(f"release not found for {product} tag {tag}", file=sys.stderr)
        sys.exit(1)
    rel_ver = rel.get("version")
    if not isinstance(rel_ver, str):
        print(f"{product} release missing version", file=sys.stderr)
        sys.exit(1)
    if rel_ver != f"v{version}":
        print(f"{product} release version {rel_ver} does not match latest tag {tag}", file=sys.stderr)
        sys.exit(1)
    if (root / "policy" / f"{product}.json").is_file() and rel.get("prerelease") is True:
        print(
            f"{product} latest {tag} is a prerelease: stable manifests render stable releases only",
            file=sys.stderr,
        )
        sys.exit(1)
    return tag, version, rel


def digest_for(rel: dict, name: str) -> str:
    d = (rel.get("asset_digests") or {}).get(name)
    if not isinstance(d, str):
        print(f"missing SHA-256 digest for {name}", file=sys.stderr)
        sys.exit(1)
    m = SHA256_RE.match(d)
    if not m:
        print(f"missing SHA-256 digest for {name}", file=sys.stderr)
        sys.exit(1)
    return m.group(1)


def require_assets(product: str, tag: str, rel: dict, names: list[str]) -> None:
    assets = set(rel.get("assets") or [])
    for n in names:
        if not n:
            continue
        if n not in assets:
            print(f"{product} release {tag} is missing required asset {n}", file=sys.stderr)
            sys.exit(1)


def render_platform_block(
    lines: list[str],
    platform: str,
    arm_asset: str,
    intel_asset: str,
    rel: dict,
    product: str,
    version: str,
    dist_url_base: str,
    url_tag_product: str,
) -> None:
    if not arm_asset and not intel_asset:
        return
    lines.append(f"  on_{platform} do")
    url_owner = url_tag_product or product
    for asset in (arm_asset, intel_asset):
        if not asset:
            continue
        sha = digest_for(rel, asset)
        lines.append("    on_arm do" if asset == arm_asset else "    on_intel do")
        lines.append(f'      sha256 "{sha}"')
        cask_asset = asset.replace(version, "#{version}")
        lines.append(f'      url "{dist_url_base}/{url_owner}/v#{{version}}/{cask_asset}"')
        lines.append("    end")
    lines.append("  end")


def write_cask(
    cask_dir: Path,
    rel: dict,
    product: str,
    version: str,
    tag: str,
    description: str,
    binary: str,
    darwin_amd64: str,
    darwin_arm64: str,
    linux_amd64: str,
    linux_arm64: str,
    caveat: str,
    dist_url_base: str,
    url_tag_product: str,
) -> None:
    require_assets(product, tag, rel, [darwin_amd64, darwin_arm64, linux_amd64, linux_arm64])
    lines = [
        "# This file is generated by scripts/generate-package-manifests.sh. DO NOT EDIT.",
        f'cask "{product}" do',
        f'  version "{version}"',
        "",
    ]
    render_platform_block(
        lines, "macos", darwin_arm64, darwin_amd64, rel, product, version, dist_url_base, url_tag_product
    )
    if darwin_amd64 or darwin_arm64:
        lines.append("")
    render_platform_block(
        lines, "linux", linux_arm64, linux_amd64, rel, product, version, dist_url_base, url_tag_product
    )
    lines.extend([
        "",
        f'  name "{product}"',
        f'  desc "{description}"',
        '  homepage "https://github.com/yeisme/yeisme-dist"',
        "",
        "  livecheck do",
        '    skip "Generated from the yeisme-dist catalog."',
        "  end",
        "",
        f'  binary "{binary}"',
    ])
    if caveat:
        lines.append("")
        lines.append("  caveats <<~EOS")
        lines.extend(caveat.split("\n"))
        lines.append("  EOS")
    lines.extend(["", "  # No zap stanza required", "end", ""])
    dest = cask_dir / f"{product}.rb"
    atomic_write_text(dest, "\n".join(lines))
    print(f"generated {dest}")


def write_scoop(
    bucket_dir: Path,
    rel: dict,
    product: str,
    version: str,
    tag: str,
    description: str,
    license_name: str,
    binary: str,
    windows_amd64: str,
    windows_arm64: str,
    note: str,
    dist_url_base: str,
) -> None:
    if not windows_amd64 and not windows_arm64:
        return
    require_assets(product, tag, rel, [windows_amd64, windows_arm64])
    base = f"{dist_url_base}/{tag}"
    arch: dict[str, dict[str, str]] = {}
    if windows_amd64:
        arch["64bit"] = {"url": f"{base}/{windows_amd64}", "hash": digest_for(rel, windows_amd64)}
    if windows_arm64:
        arch["arm64"] = {"url": f"{base}/{windows_arm64}", "hash": digest_for(rel, windows_arm64)}
    obj: dict = {
        "version": version,
        "description": f"{description}.",
        "homepage": "https://github.com/yeisme/yeisme-dist",
        "license": license_name,
        "architecture": arch,
        "bin": f"{binary}.exe",
    }
    if note:
        obj["notes"] = [line for line in note.split("\n") if line]
    dest = bucket_dir / f"{product}.json"
    atomic_write_text(dest, json.dumps(obj, indent=2) + "\n")
    print(f"generated {dest}")


def generate_product(
    root: Path,
    catalog: dict,
    cask_dir: Path,
    bucket_dir: Path,
    dist_url_base: str,
    product: str,
    description: str,
    license_name: str,
    binary: str,
    darwin_amd64: str,
    darwin_arm64: str,
    linux_amd64: str,
    linux_arm64: str,
    windows_amd64: str,
    windows_arm64: str,
    caveat: str = "",
    note: str = "",
) -> None:
    tag, version, rel = load_catalog_release(root, catalog, product)
    sub = lambda s: s.replace("@VERSION@", version)
    d_a64, d_arm = sub(darwin_amd64), sub(darwin_arm64)
    l_a64, l_arm = sub(linux_amd64), sub(linux_arm64)
    w_a64, w_arm = sub(windows_amd64), sub(windows_arm64)
    write_cask(
        cask_dir, rel, product, version, tag, description, binary,
        d_a64, d_arm, l_a64, l_arm, caveat, dist_url_base, ""
    )
    write_scoop(
        bucket_dir, rel, product, version, tag, description, license_name, binary,
        w_a64, w_arm, note, dist_url_base
    )


def scaena_matrix_complete(rel: dict) -> bool:
    assets = set(rel.get("assets") or [])
    for pkg in SCAENA_PKGS:
        prefix = f"{pkg}_"
        for os_name, arch in SCAENA_MATRIX_PAIRS:
            ext = "zip" if os_name == "windows" else "tar.gz"
            if f"{prefix}{os_name}_{arch}.{ext}" not in assets:
                return False
    return True


def scaena_render_matrix(
    cask_dir: Path,
    bucket_dir: Path,
    rel: dict,
    version: str,
    tag: str,
    dist_url_base: str,
) -> None:
    for pkg in SCAENA_PKGS:
        prefix = f"{pkg}_"
        desc = SCAENA_DESCS[pkg]
        require_assets(
            pkg, tag, rel,
            [
                f"{prefix}darwin_amd64.tar.gz",
                f"{prefix}darwin_arm64.tar.gz",
                f"{prefix}linux_amd64.tar.gz",
                f"{prefix}linux_arm64.tar.gz",
                f"{prefix}windows_amd64.zip",
                f"{prefix}windows_arm64.zip",
            ],
        )
        write_cask(
            cask_dir, rel, pkg, version, tag, desc, pkg,
            f"{prefix}darwin_amd64.tar.gz",
            f"{prefix}darwin_arm64.tar.gz",
            f"{prefix}linux_amd64.tar.gz",
            f"{prefix}linux_arm64.tar.gz",
            "", dist_url_base, "scaena",
        )
        write_scoop(
            bucket_dir, rel, pkg, version, tag, desc, "Proprietary", pkg,
            f"{prefix}windows_amd64.zip",
            f"{prefix}windows_arm64.zip",
            "", dist_url_base,
        )


def cmd_gen_manifests(args: argparse.Namespace) -> int:
    root = Path(args.root)
    dist_url_base = DIST_URL_BASE_DEFAULT

    # RC temporary Tap/Bucket mode
    if args.rc_tag or args.rc_release or args.rc_root:
        if not (args.rc_tag and args.rc_release and args.rc_root):
            print("--rc-tag, --rc-release and --rc-root are required together", file=sys.stderr)
            return 2
        if not re.match(r"^scaena/v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$", args.rc_tag):
            print("rc channel is scaena-only and needs a prerelease tag like scaena/v0.4.0-rc.1", file=sys.stderr)
            return 2
        rc_rel_path = Path(args.rc_release)
        if not rc_rel_path.is_file():
            print(f"rc release file not found: {args.rc_release}", file=sys.stderr)
            return 2
        rc_data = json.loads(rc_rel_path.read_text(encoding="utf-8"))
        tag = args.rc_tag
        version = tag[len("scaena/v"):]
        if (rc_data.get("tag_name") or "") != tag:
            print(f"rc release tag_name does not match --rc-tag {tag}", file=sys.stderr)
            return 1
        if rc_data.get("draft", False) is not False:
            print("rc channel renders published releases only (draft releases are excluded)", file=sys.stderr)
            return 1
        if rc_data.get("prerelease", False) is not True:
            print("rc channel renders prereleases only; stable tags use the normal generation path", file=sys.stderr)
            return 1
        raw_assets = rc_data.get("assets") or []
        rel = {
            "tag": tag,
            "version": tag[len("scaena/"):],
            "published_at": rc_data.get("published_at") or "",
            "prerelease": True,
            "asset_count": len(raw_assets),
            "assets": [a.get("name") for a in raw_assets],
            "asset_digests": {
                a["name"]: a["digest"]
                for a in raw_assets
                if isinstance(a.get("digest"), str) and a["digest"].startswith("sha256:")
            },
        }
        rc_root = Path(args.rc_root)
        cask_dir = rc_root / "Tap" / "Casks"
        bucket_dir = rc_root / "Bucket" / "bucket"
        cask_dir.mkdir(parents=True, exist_ok=True)
        bucket_dir.mkdir(parents=True, exist_ok=True)
        if args.rc_url_base:
            dist_url_base = args.rc_url_base
        if not scaena_matrix_complete(rel):
            print(f"rc release {tag} does not carry the complete v0.4 18-archive matrix", file=sys.stderr)
            return 1
        scaena_render_matrix(cask_dir, bucket_dir, rel, version, tag, dist_url_base)
        for pkg in SCAENA_PKGS:
            cf = cask_dir / f"{pkg}.rb"
            bf = bucket_dir / f"{pkg}.json"
            if not cf.is_file() or cf.stat().st_size == 0:
                print(f"rc channel incomplete: Tap/Casks/{pkg}.rb", file=sys.stderr)
                return 1
            if not bf.is_file() or bf.stat().st_size == 0:
                print(f"rc channel incomplete: Bucket/bucket/{pkg}.json", file=sys.stderr)
                return 1
        print(f"rc channel rendered at {args.rc_root} (temporary; destroy with scripts/rc-channel.sh destroy)")
        return 0

    catalog_path = Path(args.catalog)
    if not catalog_path.is_file():
        print(f"catalog not found: {args.catalog}", file=sys.stderr)
        return 2
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    out_root = Path(args.output_root)
    cask_dir = out_root / "Casks"
    bucket_dir = out_root / "bucket"
    cask_dir.mkdir(parents=True, exist_ok=True)
    bucket_dir.mkdir(parents=True, exist_ok=True)

    # eikona
    tag, version, rel = load_catalog_release(root, catalog, "eikona")
    require_assets(
        "eikona", tag, rel,
        [
            "checksums.txt",
            "eikona-install-manifest.json",
            f"eikona-command-catalog_{version}.json",
            f"eikona-skills_{version}.json",
            f"eikona-skills_{version}.tar.gz",
        ],
    )
    write_cask(
        cask_dir, rel, "eikona", version, tag,
        "Agent-first visual asset runtime and image-generation CLI", "eikona",
        f"eikona_{version}_Darwin_x86_64.tar.gz",
        f"eikona_{version}_Darwin_arm64.tar.gz",
        f"eikona_{version}_Linux_x86_64.tar.gz",
        f"eikona_{version}_Linux_arm64.tar.gz",
        "    Preview local configuration and exact-version Agent Skills setup:\n      eikona setup\n    Apply the reviewed local setup:\n      eikona setup --yes",
        dist_url_base, "",
    )
    write_scoop(
        bucket_dir, rel, "eikona", version, tag,
        "Agent-first visual asset runtime and image-generation CLI", "MIT", "eikona",
        f"eikona_{version}_Windows_x86_64.zip",
        f"eikona_{version}_Windows_arm64.zip",
        "Preview local configuration and exact-version Agent Skills setup: eikona setup\nApply the reviewed local setup: eikona setup --yes",
        dist_url_base,
    )

    generate_product(
        root, catalog, cask_dir, bucket_dir, dist_url_base,
        "pinax", "Local-first Markdown knowledge workspace CLI", "MIT", "pinax",
        "pinax_@VERSION@_darwin_x86_64.tar.gz", "pinax_@VERSION@_darwin_aarch64.tar.gz",
        "pinax_@VERSION@_linux_x86_64.tar.gz", "pinax_@VERSION@_linux_aarch64.tar.gz",
        "pinax_@VERSION@_windows_x86_64.zip", "pinax_@VERSION@_windows_aarch64.zip",
    )
    generate_product(
        root, catalog, cask_dir, bucket_dir, dist_url_base,
        "auctra", "Local-first writing and story development CLI", "Proprietary", "auctra",
        "auctra_@VERSION@_darwin_amd64.tar.gz", "auctra_@VERSION@_darwin_arm64.tar.gz",
        "auctra_@VERSION@_linux_amd64.tar.gz", "auctra_@VERSION@_linux_arm64.tar.gz",
        "auctra_@VERSION@_windows_amd64.zip", "auctra_@VERSION@_windows_arm64.zip",
    )

    # scaena
    s_tag, s_version, s_rel = load_catalog_release(root, catalog, "scaena")
    if scaena_matrix_complete(s_rel):
        scaena_stage = Path(tempfile.mkdtemp())
        try:
            s_cask_dir = scaena_stage / "Casks"
            s_bucket_dir = scaena_stage / "bucket"
            s_cask_dir.mkdir(parents=True, exist_ok=True)
            s_bucket_dir.mkdir(parents=True, exist_ok=True)
            scaena_render_matrix(s_cask_dir, s_bucket_dir, s_rel, s_version, s_tag, dist_url_base)
            scaena_group = [f"Casks/{p}.rb" for p in SCAENA_PKGS] + [f"bucket/{p}.json" for p in SCAENA_PKGS]
            for rel_f in scaena_group:
                staged = scaena_stage / rel_f
                if not staged.is_file() or staged.stat().st_size == 0:
                    print(f"scaena manifest group incomplete: {rel_f}", file=sys.stderr)
                    return 1
            for rel_f in scaena_group:
                os.replace(scaena_stage / rel_f, out_root / rel_f)
        finally:
            shutil.rmtree(scaena_stage, ignore_errors=True)
    elif tuple(int(x) for x in s_version.split(".")) < (0, 4, 0):
        generate_product(
            root, catalog, cask_dir, bucket_dir, dist_url_base,
            "scaena", "CLI and agent runtime for AI drama production workflows", "Proprietary", "scaena",
            "", "", "scaena_linux_amd64.tar.gz", "", "", "",
        )
        for stale in (
            cask_dir / "scaena-api.rb",
            cask_dir / "scaena-production-worker.rb",
            bucket_dir / "scaena.json",
            bucket_dir / "scaena-api.json",
            bucket_dir / "scaena-production-worker.json",
        ):
            try:
                stale.unlink()
            except FileNotFoundError:
                pass

    generate_product(
        root, catalog, cask_dir, bucket_dir, dist_url_base,
        "gitea-mcp", "Gitea MCP server for repository automation", "MIT", "gitea-mcp",
        "gitea-mcp_Darwin_x86_64.tar.gz", "gitea-mcp_Darwin_arm64.tar.gz",
        "gitea-mcp_Linux_x86_64.tar.gz", "gitea-mcp_Linux_arm64.tar.gz",
        "gitea-mcp_Windows_x86_64.zip", "gitea-mcp_Windows_arm64.zip",
    )
    generate_product(
        root, catalog, cask_dir, bucket_dir, dist_url_base,
        "sonora", "Local-first voice, subtitle, and audio workflow CLI", "Proprietary", "sonora",
        "sonora_@VERSION@_Darwin_x86_64.tar.gz", "sonora_@VERSION@_Darwin_arm64.tar.gz",
        "sonora_@VERSION@_Linux_x86_64.tar.gz", "sonora_@VERSION@_Linux_arm64.tar.gz",
        "sonora_@VERSION@_Windows_x86_64.zip", "sonora_@VERSION@_Windows_arm64.zip",
    )

    # anatomia
    a_tag, a_version, a_rel = load_catalog_release(root, catalog, "anatomia")
    a_assets = set(a_rel.get("assets") or [])
    w_amd64 = f"anatomia_{a_version}_Windows_x86_64.zip"
    w_arm64 = f"anatomia_{a_version}_Windows_arm64.zip"
    write_cask(
        cask_dir, a_rel, "anatomia", a_version, a_tag,
        "Authorized video analysis and evidence workflow CLI", "anatomia",
        f"anatomia_{a_version}_Darwin_x86_64.tar.gz",
        f"anatomia_{a_version}_Darwin_arm64.tar.gz",
        f"anatomia_{a_version}_Linux_x86_64.tar.gz",
        f"anatomia_{a_version}_Linux_arm64.tar.gz",
        "", dist_url_base, "",
    )
    write_scoop(
        bucket_dir, a_rel, "anatomia", a_version, a_tag,
        "Authorized video analysis and evidence workflow CLI", "Proprietary", "anatomia",
        w_amd64 if w_amd64 in a_assets else "",
        w_arm64 if w_arm64 in a_assets else "",
        "", dist_url_base,
    )

    generate_product(
        root, catalog, cask_dir, bucket_dir, dist_url_base,
        "credentialctl", "Local shared credential and project-secret CLI", "Proprietary", "credentialctl",
        "credentialctl_@VERSION@_darwin_x86_64.tar.gz", "credentialctl_@VERSION@_darwin_aarch64.tar.gz",
        "credentialctl_@VERSION@_linux_x86_64.tar.gz", "credentialctl_@VERSION@_linux_aarch64.tar.gz",
        "credentialctl_@VERSION@_windows_x86_64.zip", "",
        "    Install or update the credentialctl Agent Skill:\n      npx --yes skills add https://github.com/yeisme/yeisme-agent-my-skills --skill credentialctl-usage --yes",
        "Install the Agent Skill with: npx --yes skills add https://github.com/yeisme/yeisme-agent-my-skills --skill credentialctl-usage --yes",
    )
    return 0


# ---------------------------------------------------------------------------
# verify-release / verify-mirror / join-receipts (used by scripts/lib/verify.sh)
# ---------------------------------------------------------------------------


def parse_checksums_file(ck_path: Path) -> dict[str, list[str]]:
    rows: dict[str, list[str]] = {}
    for raw in ck_path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = raw.split(None, 1)
        if len(parts) < 2:
            continue
        digest = parts[0].lower()
        name = parts[1].strip()
        if name.startswith("*"):
            name = name[1:]
        if name.startswith("./"):
            name = name[2:]
        rows.setdefault(name, []).append(digest)
    return rows


def verify_checksums_strict(assets_dir: Path, ck_name: str, sha_cache: dict[str, str]) -> bool:
    ck_path = assets_dir / ck_name
    lines = ck_path.read_text(encoding="utf-8", errors="replace").splitlines()
    checked = 0
    for line in lines:
        if not line.strip():
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+[* ]?(.*)$", line)
        if not m:
            return False
        expected_hex = m.group(1).lower()
        rel_name = m.group(2)
        target = assets_dir / rel_name
        if not target.is_file():
            return False
        actual = sha_cache.get(rel_name)
        if actual is None:
            actual = sha256_file(target)
            sha_cache[rel_name] = actual
        if actual != expected_hex:
            return False
        checked += 1
    return checked > 0


def verify_skills_assets(
    product: str,
    tag: str,
    assets_dir: Path,
    ck_name: str,
    ck_rows: dict[str, list[str]],
    sha_cache: dict[str, str],
) -> tuple[bool, dict]:
    manifest_path = assets_dir / f"{product}-install-manifest.json"
    if not manifest_path.is_file():
        return True, {"status": "absent", "assets": []}
    if not ck_name:
        return False, {"status": "failed", "reason": "skills_checksums_missing", "detail": {}}
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except Exception:
        return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}
    schema = manifest.get("schema_version") if isinstance(manifest, dict) else None
    if not isinstance(schema, str):
        return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}

    ver = tag.rsplit("/", 1)[-1]
    if ver.startswith("v"):
        ver = ver[1:]

    declared_assets: list[tuple[str, str]] = []
    if schema == "yeisme.product_install_manifest.v1":
        skills = manifest.get("skills")
        if (
            manifest.get("product") != product
            or manifest.get("tag") != tag
            or manifest.get("product_version") != ver
            or not isinstance(skills, dict)
        ):
            return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}
        items = []
        for k, kind in (("bundle", "skills_bundle"), ("manifest", "skills_manifest"), ("catalog", "skills_catalog")):
            entry = skills.get(k)
            if not isinstance(entry, dict) or entry.get("kind") != kind:
                return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}
            nm = entry.get("name")
            sh = entry.get("sha256")
            ur = entry.get("url")
            if (
                not isinstance(nm, str) or not nm
                or not isinstance(sh, str) or not re.match(r"^(sha256:)?[0-9a-fA-F]{64}$", sh)
                or not isinstance(ur, str) or not ur.endswith("/" + nm)
            ):
                return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}
            items.append((nm, sh))
        declared_assets.extend(items)
    elif schema == "eikona.install_manifest.v1":
        assets_obj = manifest.get("assets") if isinstance(manifest.get("assets"), dict) else {}
        sb = assets_obj.get("skills_bundle") if isinstance(assets_obj.get("skills_bundle"), dict) else {}
        if (
            product != "eikona"
            or manifest.get("name") != "eikona"
            or manifest.get("tag") != tag
            or manifest.get("cli_version") != ver
            or manifest.get("skills_bundle_version") != ver
            or not isinstance(sb.get("name"), str) or not sb.get("name")
            or not isinstance(sb.get("sha256"), str)
            or not re.match(r"^(sha256:)?[0-9a-fA-F]{64}$", sb.get("sha256", ""))
        ):
            return False, {"status": "failed", "reason": "skills_install_manifest_invalid", "detail": {}}
        declared_assets.append((sb["name"], sb["sha256"]))
        for legacy_name in (f"eikona-skills_{ver}.json", f"eikona-command-catalog_{ver}.json"):
            if (assets_dir / legacy_name).is_file() or legacy_name in ck_rows:
                declared_assets.append((legacy_name, ""))
    else:
        return False, {
            "status": "failed",
            "reason": "skills_install_manifest_schema_unsupported",
            "detail": {"schema": schema},
        }

    declared_assets.append((manifest_path.name, ""))
    seen: set[str] = set()
    verified_rows: list[dict[str, str]] = []
    for name, declared in declared_assets:
        if (
            not re.match(r"^[A-Za-z0-9._+-]+$", name)
            or name != os.path.basename(name)
            or is_denied(name)
            or name in seen
        ):
            return False, {"status": "failed", "reason": "skills_asset_name_invalid", "detail": {"asset": name}}
        seen.add(name)
        fpath = assets_dir / name
        if not fpath.is_file():
            return False, {"status": "failed", "reason": "skills_asset_missing", "detail": {"asset": name}}
        matches = ck_rows.get(name, [])
        if len(matches) != 1 or not HEX64_RE.match(matches[0]):
            return False, {"status": "failed", "reason": "skills_asset_checksum_undeclared", "detail": {"asset": name}}
        actual = sha_cache.get(name)
        if actual is None:
            actual = sha256_file(fpath)
            sha_cache[name] = actual
        if matches[0] != actual:
            return False, {"status": "failed", "reason": "skills_asset_checksum_mismatch", "detail": {"asset": name}}
        decl = declared[7:] if declared.startswith("sha256:") else declared
        decl = decl.lower()
        if decl and (not HEX64_RE.match(decl) or decl != actual):
            return False, {
                "status": "failed",
                "reason": "skills_asset_manifest_digest_mismatch",
                "detail": {"asset": name},
            }
        verified_rows.append({"name": name, "sha256": f"sha256:{actual}"})
    verified_rows.sort(key=lambda r: r["name"])
    return True, {"status": "verified", "manifest": manifest_path.name, "assets": verified_rows}


def cmd_verify_release(args: argparse.Namespace) -> int:
    policy_path = Path(args.policy)
    rel_path = Path(args.release_file)
    assets_dir = Path(args.assets_dir)
    policy = json.loads(policy_path.read_text(encoding="utf-8"))
    rel = json.loads(rel_path.read_text(encoding="utf-8"))

    if (policy.get("product") or "") != args.product or (policy.get("source_repo") or "") != args.src:
        emit_fail("policy_mismatch")
        return 1

    tag = rel.get("tag_name") or ""
    ver = tag[len(args.strip):] if args.strip and tag.startswith(args.strip) else tag
    ver_num = ver[1:] if ver.startswith("v") else ver
    dist_tag = f"{args.product}/{ver}"

    # policy_check_eligibility
    if rel.get("draft", False) is True:
        emit_fail("draft", {"tag": tag})
        return 1
    if rel.get("prerelease", False) is True and policy.get("exclude_prerelease", True) is True:
        emit_fail("prerelease", {"tag": tag})
        return 1
    pattern = policy.get("eligible_tag_pattern") or ".*"
    try:
        matched = re.search(pattern, tag) is not None
    except re.error:
        matched = False
    if not matched:
        emit_fail("tag_ineligible", {"tag": tag})
        return 1

    expected = [x.replace("{version}", ver_num) for x in (policy.get("expected_assets") or [])]
    required = [x.replace("{version}", ver_num) for x in (policy.get("required_assets") or [])]
    allowed: list[str] = []
    for raw_pat in policy.get("allowed_extra_assets") or []:
        pat = raw_pat.replace("{version}", ver_num)
        if "{expected_archive}" in pat:
            for e in expected:
                allowed.append(pat.replace("{expected_archive}", e))
        else:
            allowed.append(pat)

    if not expected:
        emit_fail("policy_invalid", {"policy": "empty expected_assets"})
        return 1

    missing = ""
    for f in expected + required:
        if "checksums" in f and f.endswith(".txt"):
            continue
        if not os.path.lexists(assets_dir / f):
            missing += f" {f}"
    if missing:
        emit_fail("asset_matrix_missing", {"missing": missing})
        return 1

    known = set(expected + required + allowed)
    unexpected = ""
    if assets_dir.is_dir():
        for bn in sorted(os.listdir(assets_dir)):
            if bn.startswith("."):
                continue
            if is_denied(bn, args.product):
                emit_fail("denied_asset_name", {"asset": bn})
                return 1
            if bn not in known:
                unexpected += f" {bn}"
    if unexpected:
        emit_fail("unexpected_asset", {"unexpected": unexpected})
        return 1

    ck_candidates = sorted(
        bn for bn in os.listdir(assets_dir)
        if not bn.startswith(".") and "checksums" in bn and bn.endswith(".txt")
    ) if assets_dir.is_dir() else []
    if not ck_candidates:
        emit_fail("checksums_missing")
        return 1
    ck_name = ck_candidates[0]

    sha_cache: dict[str, str] = {}
    if not verify_checksums_strict(assets_dir, ck_name, sha_cache):
        emit_fail("checksum_mismatch", {"checksums_file": ck_name})
        return 1

    prov = policy.get("provenance") or {}
    sbom_required = bool(prov.get("sbom_required_per_archive", False))
    sbom_suffix = prov.get("sbom_asset_suffix") or ".spdx.json"
    upstream_assets: list[dict[str, str]] = []
    sboms: list[str] = []
    for f in expected:
        if sbom_required and not os.path.lexists(assets_dir / f"{f}{sbom_suffix}"):
            emit_fail("sbom_missing", {"archive": f})
            return 1
        d = sha_cache.get(f)
        if d is None:
            d = sha256_file(assets_dir / f)
            sha_cache[f] = d
        upstream_assets.append({"name": f, "sha256": f"sha256:{d}"})
        if os.path.lexists(assets_dir / f"{f}{sbom_suffix}"):
            sboms.append(f"{f}{sbom_suffix}")

    ck_rows = parse_checksums_file(assets_dir / ck_name)
    ok_skills, skills_res = verify_skills_assets(
        args.product, tag, assets_dir, ck_name, ck_rows, sha_cache
    )
    if not ok_skills:
        print(json.dumps(skills_res, separators=(",", ":")))
        return 1

    seen_names = {item["name"] for item in upstream_assets}
    for item in skills_res.get("assets", []):
        if item["name"] not in seen_names:
            seen_names.add(item["name"])
            upstream_assets.append(item)

    if args.mode == "pre" and policy.get("source_revision_required") is True:
        # Bash will resolve revision via gh_api, then invoke --mode post.
        print(f"NEED_REV\t{tag}")
        return 0

    revision = args.revision or "none"
    policy_channel = policy.get("channel") or "stable"
    handoff_sha = None
    if args.hint:
        try:
            hint = json.loads(args.hint)
        except Exception:
            emit_fail("hint_invalid")
            return 1
        if not isinstance(hint, dict):
            emit_fail("hint_invalid")
            return 1
        hp = hint.get("product") or ""
        ht = hint.get("release_tag") or ""
        hr = hint.get("source_revision") or ""
        hc = hint.get("channel") or ""
        mismatch = ""
        if hp != args.product:
            mismatch = "product"
        elif ht and ht != tag:
            mismatch = "release_tag"
        elif hr and hr != revision:
            mismatch = "source_revision"
        elif hc and hc != policy_channel:
            mismatch = "channel"
        if mismatch:
            emit_fail("hint_mismatch", {"field": mismatch})
            return 1
        hsha = hint.get("handoff_sha256") or ""
        if hsha:
            handoff_sha = "sha256:" + (hsha[7:] if hsha.startswith("sha256:") else hsha)

    pol_rel = f"policy/{policy_path.name}"
    pol_sha = f"sha256:{sha256_file(policy_path)}"
    ck_sha = f"sha256:{sha256_file(assets_dir / ck_name)}"
    ref_url = rel.get("html_url") or f"https://github.com/{args.src}/releases/tag/{tag}"

    out = {
        "product": args.product,
        "channel": policy_channel,
        "upstream_tag": tag,
        "upstream_release_ref": ref_url,
        "dist_tag": dist_tag,
        "source_revision": revision,
        "handoff": {"schema_version": "yeisme.product_release_handoff.v1", "sha256": handoff_sha},
        "policy": {"file": pol_rel, "sha256": pol_sha},
        "verified": {
            "checksums": {"name": ck_name, "sha256": ck_sha},
            "asset_matrix": {"expected": len(expected), "matched": len(expected)},
            "upstream_assets": upstream_assets,
            "provenance": {
                "sbom_assets": sboms,
                "attestation_subject": f"github-attestation:{ck_sha}",
            },
        },
    }
    print(json.dumps(out, indent=2))
    return 0


def cmd_verify_skills(args: argparse.Namespace) -> int:
    assets_dir = Path(args.assets_dir)
    ck_candidates = sorted(
        bn for bn in os.listdir(assets_dir)
        if not bn.startswith(".") and "checksums" in bn and bn.endswith(".txt")
    ) if assets_dir.is_dir() else []
    ck_name = ck_candidates[0] if ck_candidates else ""
    ck_rows = parse_checksums_file(assets_dir / ck_name) if ck_name else {}
    ok_skills, res = verify_skills_assets(args.product, args.tag, assets_dir, ck_name, ck_rows, {})
    print(json.dumps(res, separators=(",", ":")))
    return 0 if ok_skills else 1


def cmd_verify_mirror(args: argparse.Namespace) -> int:
    expected = json.loads(args.expected_json)
    mirror_dir = Path(args.mirror_dir)
    mirrored = []
    ok = True
    for item in expected:
        name = item["name"]
        exp = item["sha256"]
        fpath = mirror_dir / name
        if not os.path.lexists(fpath):
            print(f"missing mirrored asset: {name}", file=sys.stderr)
            ok = False
            continue
        actual = f"sha256:{sha256_file(fpath)}"
        if actual != exp:
            print(f"mirrored digest mismatch: {name}", file=sys.stderr)
            ok = False
            continue
        mirrored.append({"name": name, "sha256": actual})
    if not ok:
        return 1
    print(json.dumps(mirrored, separators=(",", ":")))
    return 0


def cmd_join_receipts(args: argparse.Namespace) -> int:
    releases = json.loads(args.releases_json)
    root = Path(args.dist_root)
    out = []
    for rel in releases:
        ver = rel.get("version")
        rp = root / "receipts" / args.product / f"{ver}.json"
        if rp.is_file():
            try:
                r = json.loads(rp.read_text(encoding="utf-8"))
            except Exception:
                r = None
            if (
                isinstance(r, dict)
                and r.get("schema_version") == "yeisme.dist_receipt.v1"
                and r.get("status") == "success"
            ):
                rsha = f"sha256:{sha256_file(rp)}"
                rel = dict(rel)
                rel["receipt"] = f"receipts/{args.product}/{ver}.json"
                rel["receipt_sha256"] = rsha
                rel["verification"] = {
                    "status": "verified",
                    "channel": r.get("channel"),
                    "upstream_tag": r.get("upstream_tag"),
                    "source_revision": r.get("source_revision"),
                    "handoff_sha256": (r.get("handoff") or {}).get("sha256"),
                    "distribution_revision": r.get("distribution_revision"),
                }
        out.append(rel)
    print(json.dumps(out, separators=(",", ":")))
    return 0


# ---------------------------------------------------------------------------
# check-repo (batched catalog / bucket / policy / suite / receipt checks)
# ---------------------------------------------------------------------------


def parse_products_txt(path: Path) -> list[tuple[str, str]]:
    rows = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        if raw.lstrip().startswith("#"):
            continue
        parts = raw.split("|")
        if len(parts) < 2:
            continue
        name = re.sub(r"\s+", "", parts[0])
        src = re.sub(r"\s+", "", parts[1])
        if name:
            rows.append((name, src))
    return rows


def check_scoop_file(bucket_dir: Path, product: str) -> bool:
    p = bucket_dir / f"{product}.json"
    if not p.is_file():
        return False
    raw = p.read_text(encoding="utf-8")
    if f"github.com/yeisme/yeisme-dist/releases/download/{product}/" not in raw:
        return False
    try:
        data = json.loads(raw)
    except Exception:
        return False
    return (
        isinstance(data.get("version"), str)
        and SEMVER_RE.match(data["version"]) is not None
        and isinstance(data.get("architecture"), dict)
        and len(data["architecture"]) > 0
    )


def cmd_check_repo(args: argparse.Namespace) -> int:
    root = Path(args.root)
    fail = 0
    catalog_path = root / "catalog.json"
    catalog = json.loads(catalog_path.read_text(encoding="utf-8")) if catalog_path.is_file() else None
    products_by_name = {p["name"]: p for p in catalog.get("products", [])} if catalog else {}
    prod_rows = parse_products_txt(root / "products.txt")
    prod_names_set = {name for name, _ in prod_rows}

    if catalog is not None:
        for product in ("eikona", "pinax", "auctra", "gitea-mcp", "sonora", "credentialctl"):
            if check_scoop_file(root / "bucket", product):
                print(f"ok  Scoop manifest {product}")
            else:
                print(f"FAIL Scoop manifest {product}", file=sys.stderr)
                fail = 1

        # anatomia conditional Scoop
        anat = products_by_name.get("anatomia") or {}
        anat_latest = anat.get("latest")
        anat_rel = next((r for r in anat.get("releases", []) if r.get("tag") == anat_latest), {})
        has_anat_win = any(
            re.search(r"^anatomia_.*_Windows_(x86_64|arm64)\.zip$", a)
            for a in (anat_rel.get("assets") or [])
        )
        if has_anat_win:
            if check_scoop_file(root / "bucket", "anatomia"):
                print("ok  Scoop manifest anatomia")
            else:
                print("FAIL Scoop manifest anatomia", file=sys.stderr)
                fail = 1
        elif not (root / "bucket" / "anatomia.json").exists():
            print("ok  Scoop excludes anatomia until Windows archives are mirrored")
        else:
            print("FAIL Scoop manifest generated without a Windows archive", file=sys.stderr)
            fail = 1

        # eikona bucket extra check
        eik_raw = (root / "bucket" / "eikona.json").read_text(encoding="utf-8") if (root / "bucket" / "eikona.json").is_file() else ""
        eik_ok = False
        if eik_raw:
            try:
                ed = json.loads(eik_raw)
                notes = ed.get("notes") or []
                eik_ok = (
                    isinstance(ed.get("version"), str)
                    and SEMVER_RE.match(ed["version"]) is not None
                    and "github.com/yeisme/eikona/releases/download" not in eik_raw
                    and "github.com/yeisme/yeisme-dist/releases/download/eikona/" in eik_raw
                    and any("eikona setup" in n for n in notes)
                    and any("eikona setup --yes" in n for n in notes)
                )
            except Exception:
                eik_ok = False
        if eik_ok:
            print("ok  Scoop manifest schema, public download source, and setup notes")
        else:
            print("FAIL Scoop manifest must use the public yeisme-dist release", file=sys.stderr)
            fail = 1

    # credentialctl verify policy
    cred_pol_path = root / "policy" / "credentialctl.json"
    cred_pol = json.loads(cred_pol_path.read_text(encoding="utf-8"))
    if (
        cred_pol.get("schema_version") == "yeisme.dist_verify_policy.v1"
        and cred_pol.get("product") == "credentialctl"
        and cred_pol.get("source_repo") == "yeisme/credentialctl"
        and len(cred_pol.get("expected_assets") or []) == 5
        and (cred_pol.get("provenance") or {}).get("sbom_required_per_archive") is True
    ):
        print("ok  credentialctl verify policy")
    else:
        print("FAIL credentialctl verify policy", file=sys.stderr)
        fail = 1

    pat = cred_pol.get("eligible_tag_pattern") or ""
    if re.search(pat, "v0.3.0") and not re.search(pat, "v0.2.0"):
        print("ok  credentialctl policy starts at the v0.3 supply-chain contract")
    else:
        print("FAIL credentialctl policy version boundary", file=sys.stderr)
        fail = 1

    # suites/muweave-suite.json
    suite_path = root / "suites" / "muweave-suite.json"
    if suite_path.is_file():
        sd = json.loads(suite_path.read_text(encoding="utf-8"))
        comps = sd.get("components")
        req = ["anatomia", "auctra", "scaena", "eikona", "sonora", "pinax", "credentialctl", "muweave-dsh", "manju-hotlist"]
        comp_names = {c.get("name") for c in (comps or []) if isinstance(c, dict)}
        non_dist_ok = isinstance(comps, list) and all(
            isinstance(c.get("runtime"), dict)
            and isinstance(c.get("install_contract"), dict)
            and isinstance(c.get("verify_contract"), dict)
            for c in comps
            if c.get("distribution") != "yeisme-dist"
        )
        if (
            sd.get("schema_version") == "yeisme.dist_suite.v1"
            and sd.get("suite") == "muweave"
            and isinstance(comps, list)
            and all(r in comp_names for r in req)
            and non_dist_ok
        ):
            print("ok  suites/muweave-suite.json schema and required members")
        else:
            print("FAIL suites/muweave-suite.json schema or required members", file=sys.stderr)
            fail = 1

        suite_bad = 0
        for c in (comps or []):
            if c.get("distribution") == "yeisme-dist":
                dp = c.get("dist_product") or ""
                if not dp:
                    continue
                if dp not in prod_names_set:
                    print(f"FAIL muweave-suite dist_product missing from products.txt: {dp}", file=sys.stderr)
                    suite_bad = 1
                if catalog is not None and dp not in products_by_name:
                    print(f"FAIL muweave-suite dist_product missing from catalog.json: {dp}", file=sys.stderr)
                    suite_bad = 1
        if suite_bad == 0:
            print("ok  suites/muweave-suite.json dist products match products.txt and catalog.json")
        else:
            fail = 1
    else:
        print("FAIL missing suites/muweave-suite.json", file=sys.stderr)
        fail = 1

    # products.txt validation
    for name, src in prod_rows:
        if not re.match(r"^[a-z0-9-]+$", name):
            print(f"FAIL products.txt invalid name: {name}", file=sys.stderr)
            fail = 1
        if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", src):
            print(f"FAIL products.txt invalid source_repo: {src}", file=sys.stderr)
            fail = 1
    print("ok  products.txt rows")

    # catalog.json schema + counts + linux assets
    if catalog is not None:
        prods = catalog.get("products")
        if catalog.get("schema_version") != 1 or not isinstance(prods, list) or len(prods) == 0:
            print("FAIL catalog.json schema", file=sys.stderr)
            return 1
        print("ok  catalog.json schema")
        if len(prods) != len(prod_rows):
            print(f"FAIL catalog.json product count {len(prods)} != products.txt {len(prod_rows)}", file=sys.stderr)
            fail = 1
        else:
            print(f"ok  catalog.json product count ({len(prods)})")

        for name, _ in prod_rows:
            p = products_by_name.get(name) or {}
            latest = p.get("latest") or ""
            if not latest:
                continue
            releases = p.get("releases") or []
            assets = (releases[0].get("assets") or []) if releases else []
            if not any(re.search(r"linux[-_](x86_64|amd64)\.(tar\.gz|tgz|zip)$", a, re.I) for a in assets):
                print(f"FAIL {name} latest has no Linux x86_64/amd64 archive:", file=sys.stderr)
                for a in assets:
                    print(a, file=sys.stderr)
                fail = 1
            else:
                print(f"ok  {name} has Linux x86_64/amd64 archive")

    # receipts schema + catalog receipt join
    receipts_dir = root / "receipts"
    if receipts_dir.is_dir():
        bad_receipt = 0
        for rp in sorted(receipts_dir.rglob("*.json")):
            if "/failures/" in rp.as_posix():
                continue
            ok_r = False
            try:
                rd = json.loads(rp.read_text(encoding="utf-8"))
                fp = rd.get("fingerprint_sha256") or ""
                ok_r = (
                    rd.get("schema_version") == "yeisme.dist_receipt.v1"
                    and rd.get("status") == "success"
                    and SHA256_RE.match(fp) is not None
                )
            except Exception:
                ok_r = False
            if not ok_r:
                print(f"FAIL receipt schema: {rp.relative_to(root)}", file=sys.stderr)
                bad_receipt = 1
        if bad_receipt == 0:
            print("ok  receipts schema")
        else:
            fail = 1

        if catalog is not None:
            bad_join = 0
            for p in catalog.get("products", []):
                pname = p.get("name")
                for rel in p.get("releases") or []:
                    receipt_rel = rel.get("receipt")
                    if not receipt_rel:
                        continue
                    rpath = root / receipt_rel
                    if not rpath.is_file():
                        print(f"FAIL catalog receipt missing: {receipt_rel}", file=sys.stderr)
                        bad_join = 1
                        continue
                    actual = f"sha256:{sha256_file(rpath)}"
                    if actual != rel.get("receipt_sha256"):
                        print(f"FAIL catalog receipt_sha256 mismatch: {receipt_rel}", file=sys.stderr)
                        bad_join = 1
                vl = p.get("verified_latest")
                if vl:
                    matched_rel = next((r for r in (p.get("releases") or []) if r.get("tag") == vl), None)
                    if not matched_rel or (matched_rel.get("verification") or {}).get("status") != "verified":
                        print(f"FAIL verified_latest {pname}/{vl} lacks a verified receipt", file=sys.stderr)
                        bad_join = 1
            if bad_join == 0:
                print("ok  catalog receipt join")
            else:
                fail = 1

    return fail


def cmd_reconcile_catalog(args: argparse.Namespace) -> int:
    """Reconcile products.txt into catalog.json locally without remote calls.

    Preserves existing product entries, releases, digests, and receipts verbatim,
    and appends 0-release placeholder entries for newly declared products.
    """
    root = Path(args.root)
    products_path = root / "products.txt"
    catalog_path = root / "catalog.json"
    if not products_path.is_file() or not catalog_path.is_file():
        print("FAIL reconcile-catalog requires products.txt and catalog.json", file=sys.stderr)
        return 1

    prod_rows: list[tuple[str, str]] = []
    for raw in products_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("|")]
        if len(parts) >= 2 and parts[0]:
            prod_rows.append((parts[0], parts[1]))

    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    existing = {p.get("name"): p for p in catalog.get("products", []) if isinstance(p, dict)}

    reconciled: list[dict] = []
    for name, src in prod_rows:
        if name in existing:
            entry = dict(existing[name])
            entry["source_repo"] = src
            reconciled.append(entry)
        else:
            reconciled.append(
                {
                    "name": name,
                    "source_repo": src,
                    "latest": None,
                    "verified_latest": None,
                    "release_count": 0,
                    "releases": [],
                }
            )

    catalog["products"] = reconciled
    atomic_write_text(catalog_path, json.dumps(catalog, indent=2) + "\n")
    print(f"reconciled {catalog_path} ({len(reconciled)} products)")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    gm = sub.add_parser("gen-manifests")
    gm.add_argument("--root", required=True)
    gm.add_argument("--catalog", required=True)
    gm.add_argument("--output-root", required=True)
    gm.add_argument("--rc-tag", default="")
    gm.add_argument("--rc-release", default="")
    gm.add_argument("--rc-root", default="")
    gm.add_argument("--rc-url-base", default="")

    vr = sub.add_parser("verify-release")
    vr.add_argument("--mode", choices=("pre", "post"), required=True)
    vr.add_argument("--product", required=True)
    vr.add_argument("--src", required=True)
    vr.add_argument("--strip", default="")
    vr.add_argument("--policy", required=True)
    vr.add_argument("--release-file", required=True)
    vr.add_argument("--assets-dir", required=True)
    vr.add_argument("--hint", default="")
    vr.add_argument("--revision", default="none")

    vm = sub.add_parser("verify-mirror")
    vm.add_argument("--expected-json", required=True)
    vm.add_argument("--mirror-dir", required=True)

    jr = sub.add_parser("join-receipts")
    jr.add_argument("--product", required=True)
    jr.add_argument("--releases-json", required=True)
    jr.add_argument("--dist-root", required=True)

    cr = sub.add_parser("check-repo")
    cr.add_argument("--root", required=True)

    rc = sub.add_parser("reconcile-catalog")
    rc.add_argument("--root", required=True)

    vs = sub.add_parser("verify-skills")
    vs.add_argument("--product", required=True)
    vs.add_argument("--tag", required=True)
    vs.add_argument("--assets-dir", required=True)

    args = parser.parse_args()
    if args.cmd == "gen-manifests":
        return cmd_gen_manifests(args)
    if args.cmd == "verify-release":
        return cmd_verify_release(args)
    if args.cmd == "verify-skills":
        return cmd_verify_skills(args)
    if args.cmd == "verify-mirror":
        return cmd_verify_mirror(args)
    if args.cmd == "join-receipts":
        return cmd_join_receipts(args)
    if args.cmd == "check-repo":
        return cmd_check_repo(args)
    if args.cmd == "reconcile-catalog":
        return cmd_reconcile_catalog(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
