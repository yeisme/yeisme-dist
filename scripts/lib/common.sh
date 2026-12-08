#!/usr/bin/env bash
# common.sh — shared test/check shell helpers for yeisme-dist scripts.

require_cmds() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null || { echo "$c required" >&2; exit 2; }
  done
}

ok() {
  echo "ok  $1"
}

bad() {
  echo "FAIL $1" >&2
  fail=1
}

# Validate Homebrew Cask Ruby syntax. Uses Ruby's compiler when ruby is
# available; falls back to a strict Python structural Cask validator on hosts
# without Ruby installed.
check_cask_syntax() {
  if command -v ruby >/dev/null 2>&1; then
    ruby -e 'ARGV.each{|f| RubyVM::InstructionSequence.compile_file(f)}' "$@" 2>/dev/null
    return $?
  fi
  python3 - "$@" <<'PY'
import re, sys
from pathlib import Path

for arg in sys.argv[1:]:
    p = Path(arg)
    if not p.is_file():
        sys.exit(1)
    lines = p.read_text(encoding="utf-8").splitlines()
    code_lines = [raw.strip() for raw in lines if raw.strip() and not raw.strip().startswith("#")]
    if not code_lines or not re.match(r'^cask\s+"[a-z0-9-]+"\s+do$', code_lines[0]):
        sys.exit(1)
    depth = 0
    in_heredoc = None
    has_version = False
    has_url = False
    has_binary = False
    for raw in lines:
        s = raw.strip()
        if in_heredoc is not None:
            if s == in_heredoc:
                in_heredoc = None
            continue
        if not s or s.startswith("#"):
            continue
        m_hd = re.search(r'<<[~-]?([A-Z_][A-Z0-9_]*)$', s)
        if m_hd:
            in_heredoc = m_hd.group(1)
            continue
        if re.search(r'\bdo(\s*\|[^|]*\|)?$', s) or re.match(r'^(if|unless|case|def)\b', s):
            depth += 1
        elif s == "end":
            depth -= 1
            if depth < 0:
                sys.exit(1)
        if re.match(r'^version\s+"[^"]+"$', s):
            has_version = True
        if s.startswith('url "'):
            has_url = True
        if s.startswith('binary "'):
            has_binary = True
    if in_heredoc is not None or depth != 0 or not (has_version and has_url and has_binary):
        sys.exit(1)
PY
}
