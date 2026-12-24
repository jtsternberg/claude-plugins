#!/usr/bin/env bash
# =============================================================================
# Headless STATUS classification (claude-plugins-x5zb): a `claude -p` callee whose
# final text ends on AWAITING_REVIEW or BLOCKED must not read as exit 0 "work
# done". Drives the real headless-call-async.sh against a stub `claude` that
# prints a stream-json result, then wait-for-response.sh on the call dir.
# =============================================================================
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIAL_SCRIPTS="$ROOT/skills/dial/scripts"
PASS=0; FAIL=0; FAILED=()
pass() { PASS=$((PASS+1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); FAILED+=("$1"); echo "  ✗ $1"; [[ -n "${2:-}" ]] && echo "    $2"; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home" "$TMP/calls" "$TMP/target"
# The stub answers with whatever result text RESULT_FILE holds.
cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
jq -nc --rawfile r "$RESULT_FILE" '{type:"result",session_id:"sess-h",result:$r}'
STUB
chmod +x "$TMP/bin/claude"

# run_headless <result text> → sets RC, OUT, CD
run_headless() {
  printf '%s' "$1" > "$TMP/result.txt"
  local launch
  launch=$(env PATH="$TMP/bin:$PATH" HOME="$TMP/home" HOTLINE_CALL_HOME="$TMP/calls" \
    RESULT_FILE="$TMP/result.txt" \
    bash "$DIAL_SCRIPTS/headless-call-async.sh" --cwd "$TMP/target" --prompt "do it" 2>/dev/null)
  CD=$(jq -r '.call_dir' <<<"$launch")
  OUT=$(env HOME="$TMP/home" HOTLINE_POLL_SLEEP=0.1 bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD" --timeout 20 2>/dev/null); RC=$?
}

run_headless $'which schema should it target?\n\nSTATUS: BLOCKED'
[[ $RC -eq 7 && "$(jq -r '.blocked' <<<"$OUT")" == "true" ]] \
  && pass "headless: turn ending on BLOCKED → exit 7, blocked:true" \
  || fail "headless: turn ending on BLOCKED → exit 7, blocked:true" "rc=$RC out=$OUT"
[[ "$(jq -r '.blocked' "$CD/response.json" 2>/dev/null)" == "true" ]] \
  && pass "headless: response.json carries blocked:true" \
  || fail "headless: response.json carries blocked:true" "$(cat "$CD/response.json" 2>/dev/null)"

run_headless $'step 1 of 3 done\n\nSTATUS: AWAITING_REVIEW'
[[ $RC -eq 4 && "$(jq -r '.awaiting_review' <<<"$OUT")" == "true" ]] \
  && pass "headless: AWAITING_REVIEW → exit 4, awaiting_review:true" \
  || fail "headless: AWAITING_REVIEW → exit 4, awaiting_review:true" "rc=$RC out=$OUT"

run_headless $'all done\n\nSTATUS: WORK_COMPLETE'
if [[ $RC -eq 0 ]] && ! jq -e 'has("blocked") or has("awaiting_review")' <<<"$OUT" >/dev/null 2>&1; then
  pass "headless: WORK_COMPLETE → exit 0, no markers"
else
  fail "headless: WORK_COMPLETE → exit 0, no markers" "rc=$RC out=$OUT"
fi

run_headless $'migrated\nSTATUS: DONE\none more thing?\nSTATUS: BLOCKED'
[[ $RC -eq 0 ]] && pass "headless: an earlier DONE wins over a later BLOCKED" \
  || fail "headless: an earlier DONE wins over a later BLOCKED" "rc=$RC out=$OUT"

run_headless $'question?\nSTATUS: BLOCKED\nSTATUS: WORK_IN_PROGRESS\nfound it'
[[ $RC -eq 0 ]] && pass "headless: BLOCKED superseded by a later WORK_IN_PROGRESS → exit 0" \
  || fail "headless: BLOCKED superseded by a later WORK_IN_PROGRESS → exit 0" "rc=$RC out=$OUT"

run_headless 'plain answer, no STATUS at all'
[[ $RC -eq 0 ]] && pass "headless: no STATUS → exit 0 (unchanged)" \
  || fail "headless: no STATUS → exit 0 (unchanged)" "rc=$RC out=$OUT"

run_headless $'question?\nSTATUS: BLOCKED call_id=0123abcd0123abcd'
[[ $RC -eq 7 ]] && pass "headless: a STATUS carrying a call_id suffix still classifies" \
  || fail "headless: a STATUS carrying a call_id suffix still classifies" "rc=$RC out=$OUT"

# A word the caller declared (dial.sh exports HOTLINE_STATUS_CLASSES; the launcher
# writes the call's status_classes.txt) classifies by its class.
export HOTLINE_STATUS_CLASSES="NEEDS_OVERSEER=blocked,SHIPPED=done"
run_headless $'billing PR\nSTATUS: NEEDS_OVERSEER'
[[ $RC -eq 7 && "$(jq -r '.blocked' <<<"$OUT")" == "true" && "$(jq -r '.status' <<<"$OUT")" == "NEEDS_OVERSEER" ]] \
  && pass "headless: a declared blocked word → exit 7, blocked:true, status named" \
  || fail "headless: a declared blocked word → exit 7, blocked:true, status named" "rc=$RC out=$OUT"
[[ "$(cat "$CD/status_classes.txt" 2>/dev/null)" == $'NEEDS_OVERSEER=blocked\nSHIPPED=done' ]] \
  && pass "headless: the launcher writes the declared map into the call dir" \
  || fail "headless: the launcher writes the declared map into the call dir" "$(cat "$CD/status_classes.txt" 2>&1)"
run_headless $'billing PR\nSTATUS: NEEDS_OVERSEER merge PR 12? call_id=0123abcd0123abcd'
[[ $RC -eq 7 && "$(jq -r '.detail' <<<"$OUT")" == "merge PR 12?" ]] \
  && pass "headless: free text before call_id rides as detail" \
  || fail "headless: free text before call_id rides as detail" "rc=$RC out=$OUT"
run_headless $'billing PR\nSTATUS: NEEDS_OVERSEER merge PR 12?'
[[ $RC -eq 0 ]] && ! jq -e 'has("blocked")' <<<"$OUT" >/dev/null 2>&1 \
  && pass "headless: a bare line with trailing text is prose, not a STATUS" \
  || fail "headless: a bare line with trailing text is prose, not a STATUS" "rc=$RC out=$OUT"
unset HOTLINE_STATUS_CLASSES
run_headless $'billing PR\nSTATUS: NEEDS_OVERSEER'
[[ $RC -eq 0 ]] && ! jq -e 'has("blocked")' <<<"$OUT" >/dev/null 2>&1 \
  && pass "headless: an undeclared word is not an ending (exit 0, unmarked)" \
  || fail "headless: an undeclared word is not an ending" "rc=$RC out=$OUT"
run_headless $'billing PR\nSTATUS: NEEDS_OVERSEER merge PR 12? call_id=0123abcd0123abcd'
[[ $RC -eq 9 && "$(jq -r '.class' <<<"$OUT")" == "unknown" && "$(jq -r '.status' <<<"$OUT")" == "NEEDS_OVERSEER" && "$(jq -r '.detail' <<<"$OUT")" == "merge PR 12?" ]] \
  && pass "headless: an undeclared word ending in call_id= → exit 9, class unknown, word and detail" \
  || fail "headless: an undeclared word ending in call_id= → exit 9" "rc=$RC out=$OUT"
run_headless $'fixed it\nSTATUS: done call_id=0123abcd0123abcd'
[[ $RC -eq 9 && "$(jq -r '.class' <<<"$OUT")" == "unknown" && "$(jq -r '.status' <<<"$OUT")" == "done" ]] \
  && pass "headless: a lowercase word ending in call_id= → exit 9, class unknown, raw word" \
  || fail "headless: a lowercase word ending in call_id= → exit 9" "rc=$RC out=$OUT"
run_headless $'still going\nSTATUS: work_in_progress call_id=0123abcd0123abcd'
[[ $RC -eq 0 ]] && ! jq -e 'has("class")' <<<"$OUT" >/dev/null 2>&1 \
  && pass "headless: a lowercase work_in_progress is not an unknown ending" \
  || fail "headless: a lowercase work_in_progress is not an unknown ending" "rc=$RC out=$OUT"
run_headless $'question?\nSTATUS: BLOCKED'
jq -e '(has("detail") or has("status")) | not' <<<"$OUT" >/dev/null 2>&1 \
  && pass "headless: a plain BLOCKED adds no detail/status keys" \
  || fail "headless: a plain BLOCKED adds no detail/status keys" "out=$OUT"

run_headless $'the docs show:\n> STATUS: BLOCKED'
[[ $RC -eq 0 ]] && ! jq -e 'has("blocked")' <<<"$OUT" >/dev/null 2>&1 \
  && pass "headless: a quoted BLOCKED is not the callee's STATUS" \
  || fail "headless: a quoted BLOCKED is not the callee's STATUS" "rc=$RC out=$OUT"

# HOTLINE_CLAUDE_ARGS reaches the headless claude argv.
cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGV_FILE"
cat >/dev/null
jq -nc '{type:"result",session_id:"sess-h",result:"ok\n\nSTATUS: DONE"}'
STUB
env PATH="$TMP/bin:$PATH" HOME="$TMP/home" HOTLINE_CALL_HOME="$TMP/calls" ARGV_FILE="$TMP/argv.txt" \
  HOTLINE_CLAUDE_ARGS="--strict-mcp-config" \
  bash "$DIAL_SCRIPTS/headless-call-async.sh" --cwd "$TMP/target" --prompt "do it" >/dev/null 2>&1
for _ in $(seq 1 50); do [[ -s "$TMP/argv.txt" ]] && break; sleep 0.1; done
grep -qx -- '--strict-mcp-config' "$TMP/argv.txt" 2>/dev/null \
  && pass "headless: HOTLINE_CLAUDE_ARGS reaches the claude argv" \
  || fail "headless: HOTLINE_CLAUDE_ARGS reaches the claude argv" "argv=$(cat "$TMP/argv.txt" 2>/dev/null)"

# An all-whitespace value launches like unset, under macOS's bash 3.2 (`set -u`
# + an empty array expansion dies "unbound variable" there).
rm -f "$TMP/argv.txt"
env PATH="$TMP/bin:$PATH" HOME="$TMP/home" HOTLINE_CALL_HOME="$TMP/calls" ARGV_FILE="$TMP/argv.txt" \
  HOTLINE_CLAUDE_ARGS="  " \
  /bin/bash "$DIAL_SCRIPTS/headless-call-async.sh" --cwd "$TMP/target" --prompt "do it" >/dev/null 2>"$TMP/ws-err.txt"
for _ in $(seq 1 50); do [[ -s "$TMP/argv.txt" ]] && break; sleep 0.1; done
[[ -s "$TMP/argv.txt" ]] && ! grep -qx -- '' "$TMP/argv.txt" && ! grep -q unbound "$TMP/ws-err.txt" \
  && pass "headless: whitespace-only HOTLINE_CLAUDE_ARGS launches like unset under /bin/bash" \
  || fail "headless: whitespace-only HOTLINE_CLAUDE_ARGS launches like unset under /bin/bash" "argv=$(cat "$TMP/argv.txt" 2>/dev/null) err=$(cat "$TMP/ws-err.txt" 2>/dev/null)"

echo ""
echo "headless-status: $PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
