#!/usr/bin/env bash
# Load every skill that has a load-time ! block in a fresh `claude -p` session
# under --permission-mode default, and report which ones Claude Code refuses.
#
# A refused or non-zero block replaces the whole skill with an error, and
# bypassPermissions hides it, so a maintainer's own sessions never show it.
# Each probe is one short model call on the caller's Claude login.
#
# Usage: scripts/probe-bang-blocks.sh [--jobs N] [SKILL.md ...]
# Exits 1 when any skill fails to load. Logs go to a temp dir printed at the end.
set -u
JOBS=4
[ "${1:-}" = --jobs ] && { JOBS=$2; shift 2; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/probe-bang-XXXXXX")"
if [ $# -gt 0 ]; then printf '%s\n' "$@" >"$OUT/list"
else (cd "$ROOT" && rg -l -e '^```!' -e '!`[^`]+`' plugins --glob SKILL.md | sort) >"$OUT/list"; fi

probe() {
	local f=$1 dir root name pname log rc
	dir=$(cd "$ROOT/$(dirname "$f")" && pwd); root=$(dirname "$(dirname "$dir")")
	[ -f "$root/.claude-plugin/plugin.json" ] || { echo "SKIP $f (no Claude manifest)"; return 0; }
	name=$(sed -n 's/^name: *//p' "$dir/SKILL.md" | head -1 | tr -d "\"'"); [ -n "$name" ] || name=$(basename "$dir")
	pname=$(sed -n 's/^ *"name": *"\([^"]*\)".*/\1/p' "$root/.claude-plugin/plugin.json" | head -1)
	log="$OUT/$pname-$name.log"
	(cd "$OUT" && claude --permission-mode default --plugin-dir "$root" \
		-p "/$pname:$name Reply with exactly LOADED and nothing else." </dev/null >"$log" 2>&1)
	rc=$?
	if grep -qE 'Shell command (permission check )?failed' "$log"; then
		echo "FAIL $pname:$name $(grep -oE '": .*' "$log" | head -1 | cut -c3-120)"; return 1
	elif grep -q LOADED "$log"; then echo "OK   $pname:$name"
	else echo "???  $pname:$name rc=$rc (see $log)"; return 1; fi
}
export -f probe; export ROOT OUT
xargs -P "$JOBS" -I{} bash -c 'probe "$@"' _ {} <"$OUT/list" | sort | tee "$OUT/summary"
echo "logs: $OUT"
! grep -qvE '^(OK|SKIP)' "$OUT/summary"
