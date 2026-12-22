#!/usr/bin/env bash
# --status feeds a load-time ! block, where any non-zero exit replaces the whole
# skill with an error, so it must exit 0 in both states.
set -u
SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/scripts/install-claude-md-rule.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/fable-rule-XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
check() { if [ "$2" = 0 ]; then PASS=$((PASS+1)); echo "  ✓ $1"; else FAIL=$((FAIL+1)); echo "  ✗ $1"; echo "    $3"; fi; }

: > "$TMP/CLAUDE.md"
out="$(HOME="$TMP" bash "$SCRIPT" fable-mode --target "$TMP/CLAUDE.md" --status 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == "not installed: fable-mode"* ]]; check "--status exits 0 when the rule is absent" $? "rc=$rc out=$out"

HOME="$TMP" bash "$SCRIPT" fable-mode --target "$TMP/CLAUDE.md" >/dev/null 2>&1
out="$(HOME="$TMP" bash "$SCRIPT" fable-mode --target "$TMP/CLAUDE.md" --status 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && [[ "$out" == "installed: fable-mode"* ]]; check "--status exits 0 when the rule is present" $? "rc=$rc out=$out"

out="$(HOME="$TMP" bash "$SCRIPT" fable-mode --target "$TMP/CLAUDE.md" --check 2>&1)"; rc=$?
[ "$rc" -eq 0 ]; check "--check still exits 0 when present" $? "rc=$rc"
: > "$TMP/CLAUDE.md"
HOME="$TMP" bash "$SCRIPT" fable-mode --target "$TMP/CLAUDE.md" --check >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ]; check "--check still exits 1 when absent" $? "rc=$rc"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
