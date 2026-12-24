#!/usr/bin/env bash
# =============================================================================
# Regression test for wait-for-response.sh + the documented caller patterns.
#
# Feeds synthesized stream.jsonl files through headless-call-async.sh's
# extraction logic, verifies response.json is valid JSON, and confirms that
# the hardened caller patterns (file-direct read and here-string) survive
# under zsh — which is where the original bug (claude-plugins-82u) surfaced.
#
# Runs without invoking real `claude -p`. Should finish in a few seconds.
#
# Usage: bash plugins/hotline/tests/wait-for-response_test.sh
# Exit 0 on success; exit 1 with failing case names on any failure.
# =============================================================================
set -u
# Keep standalone runs under the system temp directory while honoring the runner.
TMP_ROOT="${TMPDIR:-/tmp}"
TMP_ROOT=${TMP_ROOT%/}
export TMP_ROOT
# Collapse the poller's real sleep. wait-for-response.sh accounts its timeout
# budget in fixed 2s ticks and sleeps HOTLINE_POLL_SLEEP per tick, so this runs
# every loop the same number of iterations, down the same branches, to the same
# messages — for none of the wall-clock. Without it this suite spent ~2 minutes
# sleeping out real backoff intervals and dominated the whole repo's test time.
# Patience is therefore asserted on WHICH exit path ran (and on poll counts),
# never on wall-clock; the one case that must see the shipped cadence runs with
# `env -u HOTLINE_POLL_SLEEP`. (claude-plugins-fhn3)
export HOTLINE_POLL_SLEEP=0.02

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIAL_SCRIPTS="$SCRIPT_DIR/../skills/dial/scripts"
FIXTURE_DIR="$SCRIPT_DIR/fixtures/jq-parse-error-zsh-echo"

PASS=0
FAIL=0
FAILED_CASES=()

have_zsh=1
command -v zsh >/dev/null 2>&1 || have_zsh=0

# ---- helpers ---------------------------------------------------------------

# Reproduce the extraction logic from headless-call-async.sh against a
# synthesized stream.jsonl, writing response.json into CALL_DIR.
#
# This mirrors lines 118-150 of headless-call-async.sh so we can exercise
# the emission logic without spawning claude -p.
synthesize_response() {
  local call_dir="$1"
  local stream_file="$call_dir/stream.jsonl"

  if [[ ! -s "$stream_file" ]]; then
    echo "Synthetic stream file empty" > "$call_dir/error.txt"
    touch "$call_dir/done"
    return
  fi

  local result_line session_id response num_turns
  result_line=$(grep '"type":"result"' "$stream_file" 2>/dev/null | tail -1 || true)

  if [[ -z "$result_line" ]]; then
    echo "Stream had data but no result event" > "$call_dir/error.txt"
    touch "$call_dir/done"
    return
  fi

  session_id=$(echo "$result_line" | jq -r '.session_id // empty')
  response=$(echo "$result_line" | jq -r '.result // empty')

  if [[ -z "$response" ]]; then
    response=$(grep '"type":"assistant"' "$stream_file" \
      | jq -r '.message.content[]? | select(.type=="text") | .text' 2>/dev/null \
      | tail -1 || true)
  fi

  if [[ -z "$response" ]]; then
    num_turns=$(echo "$result_line" | jq -r '.num_turns // 0')
    response="[HOTLINE WARNING: Agent ran $num_turns turns but produced no text response. Session ID: $session_id]"
  fi

  jq -n --arg sid "$session_id" --arg resp "$response" \
    '{session_id: $sid, response: $resp}' > "$call_dir/response.json"
  touch "$call_dir/done"
}

pass() {
  PASS=$((PASS + 1))
  echo "  ✓ $1"
}

fail() {
  FAIL=$((FAIL + 1))
  FAILED_CASES+=("$1")
  echo "  ✗ $1"
  [[ -n "${2:-}" ]] && echo "    $2"
  # EXPLICIT, because the `[[ ]] && echo` above returns 1 on an empty detail arg
  # and this suite runs under `set -e` from its first `set +e`/`set -e` pair on.
  # A failing case with no detail then killed the run before the summary block,
  # so the suite exited 1 with no `Result: N passed, M failed` line at all.
  return 0
}

# Run one test case. Takes a name, a stream.jsonl body, and an expected
# response substring (or empty to skip content check).
run_case() {
  local name="$1"
  local stream_body="$2"
  local expected_substring="$3"

  local call_dir
  call_dir=$(mktemp -d "$TMP_ROOT"/hotline-test-XXXXX)
  printf '%s' "$stream_body" > "$call_dir/stream.jsonl"
  synthesize_response "$call_dir"

  # 1. response.json must be valid JSON
  if ! jq -e . "$call_dir/response.json" >/dev/null 2>&1; then
    fail "$name (response.json not valid JSON)"
    rm -rf "$call_dir"
    return
  fi

  # 2. wait-for-response.sh must exit 0 with valid JSON on stdout
  local out
  if ! out=$(bash "$DIAL_SCRIPTS/wait-for-response.sh" "$call_dir" 2>&1); then
    fail "$name (wait-for-response.sh exited non-zero)" "$out"
    rm -rf "$call_dir"
    return
  fi
  if ! printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    fail "$name (wait-for-response.sh stdout not valid JSON)"
    rm -rf "$call_dir"
    return
  fi

  # 3. If a substring was given, decoded .response must contain it
  if [[ -n "$expected_substring" ]]; then
    local decoded
    decoded=$(jq -r '.response' "$call_dir/response.json")
    if [[ "$decoded" != *"$expected_substring"* ]]; then
      fail "$name (expected substring not in decoded response)" "got: $(printf '%s' "$decoded" | head -c 120)"
      rm -rf "$call_dir"
      return
    fi
  fi

  pass "$name"
  rm -rf "$call_dir"
}

# ---- test cases ------------------------------------------------------------

echo "Test matrix:"

# 1. Normal multi-paragraph response with real newlines
run_case "multi-paragraph response with \\n escapes" \
  '{"type":"result","session_id":"s1","result":"Paragraph 1.\n\nParagraph 2.\n\nParagraph 3.","num_turns":1}
' \
  "Paragraph 2."

# 2. Fenced code block with backticks, pipes, quotes
run_case "fenced code block with backticks and quotes" \
  '{"type":"result","session_id":"s2","result":"```bash\necho \"hi\" | jq -r .x\n```","num_turns":1}
' \
  'jq -r'

# 3. Form-feed (0x0C) as \u000c in the result string
run_case "form-feed control byte (\\u000c)" \
  '{"type":"result","session_id":"s3","result":"before\u000cafter","num_turns":1}
' \
  "before"

# 4. Vertical-tab (0x0B) as \u000b
run_case "vertical-tab control byte (\\u000b)" \
  '{"type":"result","session_id":"s4","result":"before\u000bafter","num_turns":1}
' \
  "before"

# 5. ANSI escape sequence (0x1B) — common when the remote prints colored output
run_case "ANSI escape sequence (\\u001b)" \
  '{"type":"result","session_id":"s5","result":"\u001b[31mred\u001b[0m normal","num_turns":1}
' \
  "red"

# 6. Non-ASCII UTF-8: em dashes, smart quotes, emoji
run_case "non-ASCII UTF-8 (em dash, smart quote, emoji)" \
  '{"type":"result","session_id":"s6","result":"Hello — “world” 🎉","num_turns":1}
' \
  "world"

# 7. Empty .result, fallback to last assistant text
run_case "empty .result falls back to last assistant text" \
  '{"type":"assistant","message":{"content":[{"type":"text","text":"early chatter"}]}}
{"type":"assistant","message":{"content":[{"type":"text","text":"final text"}]}}
{"type":"result","session_id":"s7","result":"","num_turns":2}
' \
  "final text"

# 8. Zero assistant events, empty .result → HOTLINE WARNING placeholder
run_case "no assistant events, empty result → warning placeholder" \
  '{"type":"system","session_id":"s8"}
{"type":"result","session_id":"s8","result":"","num_turns":0}
' \
  "HOTLINE WARNING"

# 9. NUL byte as \u0000 — may or may not survive the extraction, but
#    whatever happens must produce either valid JSON or a loud non-zero exit.
#    (Shell variables cannot hold NUL, so the extraction silently drops it;
#    the important invariant is that stdout remains valid JSON.)
run_case "NUL byte (\\u0000) must not produce invalid JSON" \
  '{"type":"result","session_id":"s9","result":"before\u0000after","num_turns":1}
' \
  ""

# ---- caller-pattern cases --------------------------------------------------

echo ""
echo "Caller pattern regression (zsh-safe):"

run_caller_case() {
  local name="$1"
  local shell="$2"
  local snippet="$3"
  local expected_substring="$4"

  # Build a call_dir from the committed fixture
  local call_dir
  call_dir=$(mktemp -d "$TMP_ROOT"/hotline-caller-XXXXX)
  cp "$FIXTURE_DIR/response.json" "$call_dir/response.json"
  touch "$call_dir/done"

  local cmd
  cmd="CALL_DIR='$call_dir'; DIAL_SCRIPTS='$DIAL_SCRIPTS'; $snippet"

  local out status
  out=$("$shell" -c "$cmd" 2>&1) || status=$?
  status=${status:-0}

  if [[ $status -ne 0 ]]; then
    fail "$name (exit $status)" "$out"
  elif [[ "$out" != *"$expected_substring"* ]]; then
    fail "$name (missing expected substring)" "got: $(printf '%s' "$out" | head -c 120)"
  else
    pass "$name"
  fi

  rm -rf "$call_dir"
}

# Safe pattern: read from the file directly (shell-agnostic)
run_caller_case "bash: read response.json from call_dir" bash \
  'bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CALL_DIR" >/dev/null && jq -r .response "$CALL_DIR/response.json"' \
  "multi-paragraph"

if [[ $have_zsh -eq 1 ]]; then
  run_caller_case "zsh: read response.json from call_dir" zsh \
    'bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CALL_DIR" >/dev/null && jq -r .response "$CALL_DIR/response.json"' \
    "multi-paragraph"

  # Safe pattern: here-string <<<"$VAR" preserves raw bytes
  run_caller_case "zsh: here-string <<<\"\$VAR\" preserves JSON" zsh \
    'RESPONSE_JSON=$(bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CALL_DIR"); jq -r .response <<<"$RESPONSE_JSON"' \
    "multi-paragraph"

  # Unsafe pattern: echo pipe — must NOT be documented as the caller pattern.
  # We expect this to fail; if it stops failing (e.g., because emitter swaps
  # to a form without backslash escapes), update SKILL.md accordingly.
  #
  # Pass paths via env so the zsh script body can stay single-quoted (no
  # shell-meta interpolation at bash-parse time) and survives paths with
  # spaces, quotes, or other shell-special characters.
  out=$(FIXTURE_DIR="$FIXTURE_DIR" DIAL_SCRIPTS="$DIAL_SCRIPTS" zsh -c '
    FIX_DIR=$(mktemp -d "$TMP_ROOT"/hotline-unsafe-XXXXX)
    cp "$FIXTURE_DIR/response.json" "$FIX_DIR/response.json"
    touch "$FIX_DIR/done"
    RESPONSE_JSON=$(bash "$DIAL_SCRIPTS/wait-for-response.sh" "$FIX_DIR")
    echo "$RESPONSE_JSON" | jq -r .response 2>&1
    rm -rf "$FIX_DIR"
  ')
  if echo "$out" | grep -q "parse error"; then
    pass "zsh: \`echo \$VAR | jq\` correctly fails (documented as unsafe)"
  else
    fail "zsh: \`echo \$VAR | jq\` unexpectedly did NOT fail — SKILL.md may need re-audit" "$out"
  fi
else
  echo "  - zsh not found; skipping zsh-specific caller cases"
fi

# ---- CMUX transcript mode (claude-plugins-0pwc) ----------------------------
# wait-for-response.sh should prefer the callee's JSONL transcript over screen-
# scraping. We sandbox HOME so the derived ~/.claude/projects path lands in a
# temp tree, and stub `cmux` to a no-op (transcript success path makes no cmux
# calls when keep_workspace=true, but CMUX mode still resolves the surface ref).
echo ""
echo "CMUX transcript mode:"

TNONCE="testnonce0pwc01"
setup_transcript_call() {  # $1 = transcript body (JSONL); echoes "HOME|CALL_DIR|STUBDIR"
  local body="$1"
  local h cd sd cwd enc
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-tcm-XXXXX); sd=$(mktemp -d)
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  printf '%s\n' "$body" > "$h/.claude/projects/$enc/sess-tcm.jsonl"
  echo "$cwd"      > "$cd/cwd.txt"
  echo "sess-tcm"  > "$cd/session_id.txt"
  echo "$TNONCE"   > "$cd/call_id.txt"
  echo "w1:s1"     > "$cd/surface_ref.txt"
  echo "true"      > "$cd/keep_workspace.txt"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$sd/cmux"; chmod +x "$sd/cmux"
  echo "$h|$cd|$sd"
}

# Complete turn in the transcript → transcript mode returns the response.
CT=$(setup_transcript_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] hi"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\ntranscript-sourced answer\nSTATUS: DONE call_id='"$TNONCE"'"}]}}')
H1=${CT%%|*}; rest=${CT#*|}; CD1=${rest%%|*}; SD1=${rest#*|}
set +e
OUT1=$(HOME="$H1" PATH="$SD1:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD1" --timeout 20 --submit-deadline 6 2>/dev/null)
RC1=$?
set -e
if [[ $RC1 -eq 0 ]] && [[ "$(printf '%s' "$OUT1" | jq -r .response 2>/dev/null)" == *"transcript-sourced answer"* ]]; then
  pass "reads response from the JSONL transcript (no screen scrape)"
else
  fail "reads response from the JSONL transcript" "rc=$RC1 out=$OUT1"
fi
rm -rf "$H1" "$CD1" "$SD1"

# Transcript exists but no user event carries the nonce → fast-fail as
# never-submitted within the submit deadline (well under --timeout).
CT2=$(setup_transcript_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unrelated chatter"}}')
H2=${CT2%%|*}; rest2=${CT2#*|}; CD2=${rest2%%|*}; SD2=${rest2#*|}
START=$SECONDS
set +e
ERR2=$(HOME="$H2" PATH="$SD2:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD2" --timeout 8 --submit-deadline 4 2>&1 >/dev/null)
RC2=$?
set -e
EL2=$((SECONDS - START))
# CONTRACT CHANGED (mo8m). This used to assert a fast-fail claiming "the message
# never submitted into the REPL". That cause is not observable from a timer: a
# follow-up sent while the callee is mid-turn is queued and its user event only
# lands when that turn ends, so the old assertion pinned a guess. This fixture's
# cmux stub is a bare `exit 0`, so read-screen yields nothing and the box check
# is inconclusive — the script must now stay patient and report uncertainty.
# The evidence-backed fast-fail is covered under "Submit discrimination" below.
if [[ $RC2 -ne 0 ]] && printf '%s' "$ERR2" | grep -qiE "could not confirm|no submit confirmation"; then
  pass "no nonce user event + unreadable screen → reports uncertainty, not a cause (${EL2}s)"
else
  fail "no nonce user event + unreadable screen → reports uncertainty, not a cause" \
    "rc=$RC2 elapsed=${EL2}s err=$ERR2"
fi
if printf '%s' "$ERR2" | grep -qiE "the message never submitted|never submitted into the REPL"; then
  fail "no longer asserts the unobservable 'never submitted' cause" "err=$ERR2"
else
  pass "no longer asserts the unobservable 'never submitted' cause"
fi
rm -rf "$H2" "$CD2" "$SD2"

# ---- preemption: the receiver was handed a different task (claude-plugins-dvjo)
# A visible surface is one the human can type into — that is the point of
# side-by-side placement. When they do, the receiver never emits OUR nonce's
# STATUS, and before this the caller sat through the full 1800s cmux timeout with
# no way to tell "still working" from "will never answer". Observed for real:
# dotfiles session 84bab936 did the work, got reassigned, and the waiter had to be
# killed by hand.
echo ""
echo "Preemption detection:"

# Preemption now lives in the extractor itself (one jq pass, not two) — exit 12.
PREEMPT_CHECK="$DIAL_SCRIPTS/transcript-extract.sh"

mk_transcript() {   # $1 = body → echoes path
  local d; d=$(mktemp -d)
  printf '%s\n' "$1" > "$d/t.jsonl"
  echo "$d/t.jsonl"
}

# Our prompt submitted, model still working, nobody else spoke → NOT preempted.
T_OK=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","sessionId":"s","message":{"content":[{"type":"text","text":"working on it"}]}}')
set +e; bash "$PREEMPT_CHECK" "$T_OK" "$TNONCE" >/dev/null 2>&1; RCP=$?; set -e
if [[ $RCP -ne 12 ]]; then
  pass "a working receiver is not reported as preempted"
else
  fail "a working receiver is not reported as preempted" "rc=$RCP"
fi
rm -rf "$(dirname "$T_OK")"

# A human prompt after ours → preempted, and the prompt is reported.
T_PRE=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","sessionId":"s","message":{"content":[{"type":"text","text":"on it"}]}}
{"type":"user","sessionId":"s","message":{"content":"actually go do the PSR4 migration instead"}}')
set +e; OUTP=$(bash "$PREEMPT_CHECK" "$T_PRE" "$TNONCE" 2>/dev/null); RCP=$?; set -e
if [[ $RCP -eq 12 ]] && printf '%s' "$OUTP" | grep -q "PSR4 migration"; then
  pass "a human prompt after ours is reported as preemption"
else
  fail "a human prompt after ours is reported as preemption" "rc=$RCP out=$OUTP"
fi
rm -rf "$(dirname "$T_PRE")"

# Tool results, meta records and subagent turns are NOT preemption.
T_NOISE=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"user","sessionId":"s","message":{"content":[{"type":"tool_result","tool_use_id":"t0","content":"file1"}]}}
{"type":"user","isMeta":true,"sessionId":"s","message":{"content":"injected context"}}
{"type":"user","isSidechain":true,"sessionId":"s","message":{"content":"subagent prompt"}}
{"type":"user","isCompactSummary":true,"sessionId":"s","message":{"content":"Summary: things"}}')
set +e; bash "$PREEMPT_CHECK" "$T_NOISE" "$TNONCE" >/dev/null 2>&1; RCP=$?; set -e
if [[ $RCP -ne 12 ]]; then
  pass "tool results, meta, subagent and compaction records are not preemption"
else
  fail "tool results, meta, subagent and compaction records are not preemption" "rc=$RCP"
fi
rm -rf "$(dirname "$T_NOISE")"

# A user interrupt is preemption too — the receiver will never finish our turn.
T_INT=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"user","sessionId":"s","message":{"content":"[Request interrupted by user for tool use]"}}')
set +e; bash "$PREEMPT_CHECK" "$T_INT" "$TNONCE" >/dev/null 2>&1; RCP=$?; set -e
if [[ $RCP -eq 12 ]]; then
  pass "a user interrupt counts as preemption"
else
  fail "a user interrupt counts as preemption" "rc=$RCP"
fi
rm -rf "$(dirname "$T_INT")"

# Our own prompt before the nonce turn must not count (no false positive on the
# ringing prompt or a prior call in the same session).
T_PRIOR=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"an earlier unrelated human prompt"}}
{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","sessionId":"s","message":{"content":[{"type":"text","text":"working"}]}}')
set +e; bash "$PREEMPT_CHECK" "$T_PRIOR" "$TNONCE" >/dev/null 2>&1; RCP=$?; set -e
if [[ $RCP -ne 12 ]]; then
  pass "prompts BEFORE our nonce turn are not preemption"
else
  fail "prompts BEFORE our nonce turn are not preemption" "rc=$RCP"
fi
rm -rf "$(dirname "$T_PRIOR")"

# Answered, THEN reassigned → the response is still owed to us. Preemption must
# never outrank a terminal STATUS that already arrived, or a caller loses a reply
# it had already earned.
T_DONE_THEN=$(mk_transcript \
'{"type":"user","sessionId":"s","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","sessionId":"s","message":{"content":[{"type":"text","text":"here is the answer\nSTATUS: DONE call_id='"$TNONCE"'"}]}}
{"type":"user","sessionId":"s","message":{"content":"now go do something completely different"}}')
set +e; OUTD=$(bash "$PREEMPT_CHECK" "$T_DONE_THEN" "$TNONCE" 2>/dev/null); RCD=$?; set -e
if [[ $RCD -eq 0 ]] && printf '%s' "$OUTD" | jq -r .response 2>/dev/null | grep -q "here is the answer"; then
  pass "a completed answer still wins when the receiver is reassigned afterwards"
else
  fail "a completed answer still wins when reassigned afterwards" "rc=$RCD out=$OUTD"
fi
rm -rf "$(dirname "$T_DONE_THEN")"

# End to end: wait-for-response.sh must report the reassignment as exit 3 with its
# informative error, never as a bare timeout. The default grace (180s) outlasts this
# 10s budget on purpose — that is the "budget expired while the grace window was
# still open" branch, and it has to leave through the preempt path too
# (claude-plugins-mrpi).
CT3=$(setup_transcript_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"content":[{"type":"text","text":"on it"}]}}
{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"never mind, do something else entirely"}}')
H3=${CT3%%|*}; rest3=${CT3#*|}; CD3=${rest3%%|*}; SD3=${rest3#*|}
START3=$SECONDS
set +e
ERR3=$(HOME="$H3" PATH="$SD3:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD3" --timeout 10 --submit-deadline 6 2>&1 >/dev/null)
RC3=$?
set -e
EL3=$((SECONDS - START3))
if [[ $RC3 -eq 3 && $EL3 -lt 30 ]] && printf '%s' "$ERR3" | grep -qi "reassigned\|preempt"; then
  pass "wait-for-response exits 3 on preemption, not a bare timeout (${EL3}s)"
else
  fail "wait-for-response exits 3 on preemption" "rc=$RC3 elapsed=${EL3}s err=$ERR3"
fi
if printf '%s' "$ERR3" | grep -q "Timed out waiting for the callee"; then
  fail "a budget that expires mid-grace reports the preemption, not the generic timeout" "err=$ERR3"
else
  pass "a budget that expires mid-grace reports the preemption, not the generic timeout"
fi
rm -rf "$H3" "$CD3" "$SD3"

# ---- mid-call redirect: preemption is a grace window, not a verdict ----------
# (claude-plugins-mrpi) The human who types into a visible surface is often
# STEERING the same work order, not reassigning it. That correction produces the
# identical signal — an interrupt record plus a new prompt — and the callee then
# folds it in and emits STATUS for OUR nonce. Exiting 3 the instant a preempting
# prompt appears therefore abandoned calls that were still very much live
# (observed 2026-08-18, call_id a7d57642a858b188: the waiter bailed, the callee
# went on to report WORK_COMPLETE). RC 12 now opens a bounded grace window
# instead: keep polling, and only give up if no STATUS for our nonce shows up
# within it.
echo ""
echo "Mid-call redirect grace window:"

transcript_path_in() {  # $1 = sandboxed HOME → the path setup_transcript_call wrote
  local enc; enc=$(printf '%s' "/fake/callee/ws" | sed 's|[^a-zA-Z0-9]|-|g')
  echo "$1/.claude/projects/$enc/sess-tcm.jsonl"
}

# The interrupt + correction shape, verbatim from the live incident.
REDIR_BODY='{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nfirst pass"}]}}
{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}
{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"phrase those affirmatively instead"}}'
REDIR_DONE='{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nredirected answer delivered\nSTATUS: WORK_COMPLETE call_id='"$TNONCE"'"}]}}'

# CASE 6 — the callee resolves OUR nonce inside the grace window. The transcript
# is replaced atomically (write + mv) so the poller can never read a half-written
# line. Grace is set enormous in tick terms so the swap always lands inside it;
# the case still costs only the appender's sleep, because the very next poll after
# the swap resolves and exits.
CT5=$(setup_transcript_call "$REDIR_BODY")
HD=${CT5%%|*}; rD=${CT5#*|}; CDD=${rD%%|*}; SDD=${rD#*|}
TFD=$(transcript_path_in "$HD")
(
  sleep 0.4
  printf '%s\n%s\n' "$REDIR_BODY" "$REDIR_DONE" > "$TFD.next"
  mv "$TFD.next" "$TFD"
) &
APPENDER=$!
set +e
OUTD=$(HOME="$HD" PATH="$SDD:$PATH" HOTLINE_PREEMPT_GRACE=400 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDD" --timeout 600 --submit-deadline 99 2>/dev/null)
RCD5=$?
set -e
wait $APPENDER 2>/dev/null || true
if [[ $RCD5 -eq 0 ]] && [[ "$(printf '%s' "$OUTD" | jq -r .response 2>/dev/null)" == *"redirected answer delivered"* ]]; then
  pass "a redirect answered inside the grace window resolves normally (exit 0)"
else
  fail "a redirect answered inside the grace window resolves normally" "rc=$RCD5 out=$OUTD"
fi
if [[ -f "$CDD/response.json" ]] && jq -e . "$CDD/response.json" >/dev/null 2>&1; then
  pass "the redirect's response.json is written and parseable"
else
  fail "the redirect's response.json is written and parseable" \
    "response.json: $(cat "$CDD/response.json" 2>/dev/null || echo '<missing>')"
fi
rm -rf "$HD" "$CDD" "$SDD"

# CASE 7 — nothing ever names our nonce again: a real reassignment. The waiter
# gives up at the grace boundary (NOT at the first sighting) and says so. Rigged
# with keep_workspace=false and a logging cmux stub, because exit 3 must ALSO leave
# the surface live: the verdict is inferred from a human's typing and the message
# sends the caller to that surface to check it.
CT6=$(setup_transcript_call "$REDIR_BODY")
HE=${CT6%%|*}; rE=${CT6#*|}; CDE=${rE%%|*}; SDE=${rE#*|}
echo "false" > "$CDE/keep_workspace.txt"
LOGE="$SDE/cmux.log"
{
  echo '#!/usr/bin/env bash'
  echo "printf '%s\\n' \"\$*\" >> '$LOGE'"
  echo 'exit 0'
} > "$SDE/cmux"
chmod +x "$SDE/cmux"
: > "$LOGE"
set +e
ERRE=$(HOME="$HE" PATH="$SDE:$PATH" HOTLINE_PREEMPT_GRACE=6 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDE" --timeout 60 --submit-deadline 99 2>&1 >/dev/null)
RCE=$?
set -e
if [[ $RCE -eq 3 ]]; then
  pass "preemption that outlasts the grace window still exits 3"
else
  fail "preemption that outlasts the grace window still exits 3" "rc=$RCE err=$ERRE"
fi
# The message has to say the waiter WAITED, or the reader re-learns the old
# (wrong) model of exit 3: "bailed the instant someone typed".
if printf '%s' "$ERRE" | grep -q "6s grace window"; then
  pass "the exit-3 message names the grace window it waited out"
else
  fail "the exit-3 message names the grace window it waited out" "err=$ERRE"
fi
if [[ -f "$CDE/error.txt" ]] && grep -q "grace window" "$CDE/error.txt"; then
  pass "error.txt records the grace window for a file-reading caller"
else
  fail "error.txt records the grace window" \
    "error.txt: $(cat "$CDE/error.txt" 2>/dev/null || echo '<missing>')"
fi
# Exit 3 is a judgement about what a human meant, and the message it writes tells
# the caller to go read the surface. Closing that surface would delete the evidence
# and make a wrong verdict unrecoverable, so keep_workspace=false must not close it.
if grep -qE "close-surface|close-workspace" "$LOGE" 2>/dev/null; then
  fail "exit 3 must leave the callee surface live for inspection" "cmux calls: $(cat "$LOGE")"
else
  pass "exit 3 leaves the surface live even with keep_workspace=false"
fi
if printf '%s' "$ERRE" | grep -qi "left OPEN"; then
  pass "the exit-3 message says the surface was left open"
else
  fail "the exit-3 message says the surface was left open" "err=$ERRE"
fi
# Exit 3 is resumable: a re-run on the same call_dir (the caller knows the
# interjection was its own side note) must keep waiting, not replay the verdict.
set +e
ERRE2=$(HOME="$HE" PATH="$SDE:$PATH" HOTLINE_PREEMPT_GRACE=6 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDE" --timeout 60 --submit-deadline 99 2>&1 >/dev/null)
set -e
if printf '%s' "$ERRE2" | grep -q "resuming with a fresh"; then
  pass "a re-run after exit 3 resumes the wait instead of replaying the verdict"
else
  fail "a re-run after exit 3 resumes the wait instead of replaying the verdict" "err=$ERRE2"
fi
rm -rf "$HE" "$CDE" "$SDE"

# ---- submit discrimination (claude-plugins-mo8m) ---------------------------
# The submit deadline expiring is NOT evidence the message never submitted. A
# follow-up sent to a REPL that is mid-turn is queued, and its user event only
# lands when that turn ends — measured at 3.1-4.2s for short turns, and bounded
# only by the callee's current turn in principle. So a bare timer cannot tell
# "never submitted" from "submitted, still queued".
#
# What CAN tell them apart is the input box. If no user event carries the nonce
# and the nonce is nonetheless visible on the callee's screen, the text is
# sitting unsubmitted in the prompt box — that is real evidence. If it is not
# visible, we do not know, and must not assert a cause.
echo ""
echo "Submit discrimination:"

# Same fixture shape as setup_transcript_call, but the cmux stub can render a
# screen and the surface ref is optional.
setup_discrim_call() {  # $1=transcript body  $2=screen text  $3=with_surface(true/false)
  local body="$1" screen="$2" with_surface="${3:-true}"
  local h cd sd cwd enc
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-disc-XXXXX); sd=$(mktemp -d)
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  printf '%s\n' "$body" > "$h/.claude/projects/$enc/sess-tcm.jsonl"
  echo "$cwd"     > "$cd/cwd.txt"
  echo "sess-tcm" > "$cd/session_id.txt"
  echo "$TNONCE"  > "$cd/call_id.txt"
  echo "true"     > "$cd/keep_workspace.txt"
  [[ "$with_surface" == "true" ]] && echo "w1:s1" > "$cd/surface_ref.txt"
  # The stub logs every invocation to $sd/cmux.log so a test can count poll ticks
  # directly instead of inferring them from wall-clock (claude-plugins-fhn3).
  {
    echo '#!/usr/bin/env bash'
    echo "printf '%s\\n' \"\$*\" >> '$sd/cmux.log'"
    echo 'if [[ "$1" == "read-screen" ]]; then'
    printf '  cat <<%s\n' "'SCREENEOF'"
    printf '%s\n' "$screen"
    echo "SCREENEOF"
    echo '  exit 0'
    echo 'fi'
    echo 'exit 0'
  } > "$sd/cmux"
  chmod +x "$sd/cmux"
  : > "$sd/cmux.log"
  echo "$h|$cd|$sd"
}

# Same, but `cmux read-screen` fails outright (surface gone).
setup_discrim_call_broken_screen() {  # $1=transcript body
  local body="$1" h cd sd cwd enc
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-disc-XXXXX); sd=$(mktemp -d)
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  printf '%s\n' "$body" > "$h/.claude/projects/$enc/sess-tcm.jsonl"
  echo "$cwd"     > "$cd/cwd.txt"
  echo "sess-tcm" > "$cd/session_id.txt"
  echo "$TNONCE"  > "$cd/call_id.txt"
  echo "true"     > "$cd/keep_workspace.txt"
  echo "w1:s1"    > "$cd/surface_ref.txt"
  {
    echo '#!/usr/bin/env bash'
    echo '[[ "$1" == "read-screen" ]] && { echo "Error: internal_error" >&2; exit 1; }'
    echo 'exit 0'
  } > "$sd/cmux"
  chmod +x "$sd/cmux"
  echo "$h|$cd|$sd"
}

NO_EVENT_BODY='{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unrelated chatter"}}'

# CASE 1 — nonce visible in the input box, no user event: a real non-submit.
# The script has evidence, so it may fast-fail AND name the cause. The box is the
# real `❯` + U+00A0 one input_box_content reads: the old `│ > ` frame is not a box
# it recognizes, so that fixture fell through to the patient path and passed on the
# full-budget timeout's own mention of "input box".
GLYPH=$'\xe2\x9d\xaf'; NBSP=$'\xc2\xa0'
D1=$(setup_discrim_call "$NO_EVENT_BODY" \
"────────────────────────────────────────
${GLYPH}${NBSP}[CALL_ID: $TNONCE] do the thing
────────────────────────────────────────
  ? for shortcuts" true)
H4=${D1%%|*}; r4=${D1#*|}; CD4=${r4%%|*}; SD4=${r4#*|}
START4=$SECONDS
set +e
ERR4=$(HOME="$H4" PATH="$SD4:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD4" --timeout 60 --submit-deadline 4 2>&1 >/dev/null)
RC4=$?
set -e
EL4=$((SECONDS - START4))
if [[ $RC4 -ne 0 ]] && printf '%s' "$ERR4" | grep -q "still sitting UNSUBMITTED in the callee's input box"; then
  pass "unsubmitted text visible in the box → fast-fail naming the real cause (${EL4}s)"
else
  fail "unsubmitted text visible in the box → fast-fail naming the real cause" \
    "rc=$RC4 elapsed=${EL4}s err=$ERR4"
fi
rm -rf "$H4" "$CD4" "$SD4"

# CASE 1b — the SAME non-submit, but the payload collapsed. CC renders any paste
# over ~800 chars or 3 lines as `[Pasted text #N +M lines]`, so a parked work order
# — which is most of them — puts nothing carrying the nonce on screen. Looking only
# for the nonce answers "not visible" here and the waiter then sits out its entire
# budget on a message that is never going to submit (claude-plugins-y4rl). The
# placeholder in the LIVE INPUT BOX is the same evidence and must fast-fail the same
# way. Same real `❯` + U+00A0 box as CASE 1.
D1B=$(setup_discrim_call "$NO_EVENT_BODY" \
"$GLYPH do the thing
────────────────────────────────────────
${GLYPH}${NBSP}[Pasted text #2 +18 lines]
────────────────────────────────────────
  ? for shortcuts" true)
H4B=${D1B%%|*}; r4b=${D1B#*|}; CD4B=${r4b%%|*}; SD4B=${r4b#*|}
START4B=$SECONDS
set +e
ERR4B=$(HOME="$H4B" PATH="$SD4B:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD4B" --timeout 60 --submit-deadline 4 2>&1 >/dev/null)
RC4B=$?
set -e
EL4B=$((SECONDS - START4B))
# Asserted on the MESSAGE, not on wall-clock or a bare "input box" grep: the sleeps
# are collapsed (claude-plugins-fhn3) and the patient 60s-timeout message ALSO names
# the input box, as the recovery step to try. Only the fast-fail branch says the
# payload is sitting there — so that string is the one thing that separates
# "detected and reported" from "waited out the whole budget", which is the bug.
if [[ $RC4B -ne 0 ]] && printf '%s' "$ERR4B" | grep -q "still sitting UNSUBMITTED in the callee's input box"; then
  pass "collapsed placeholder parked in the box → fast-fail naming the real cause (${EL4B}s)"
else
  fail "collapsed placeholder parked in the box → fast-fail naming the real cause" \
    "rc=$RC4B elapsed=${EL4B}s err=$ERR4B"
fi
# And it says what it actually saw. Claiming the nonce is visible when a placeholder
# is hiding it sends the reader looking for text that is not there.
if printf '%s' "$ERR4B" | grep -qi "placeholder"; then
  pass "collapsed placeholder → the diagnostic reports the placeholder, not a visible nonce"
else
  fail "collapsed placeholder → the diagnostic reports the placeholder, not a visible nonce" \
    "err=$ERR4B"
fi
# The waiter must never submit for the callee: an extra Enter on a payload that DID
# submit is a double submit, and it cannot tell the two apart.
if grep -qi 'send-key\|send ' "$SD4B/cmux.log" 2>/dev/null; then
  fail "collapsed placeholder → the waiter must not press Enter" "log=$(cat "$SD4B/cmux.log")"
else
  pass "collapsed placeholder → the waiter reports and sends nothing"
fi
rm -rf "$H4B" "$CD4B" "$SD4B"

# CASE 2 — nonce NOT on screen, no user event: indistinguishable from a queued
# submit behind a long turn. The script must NOT claim it never submitted, and
# must NOT give up at the submit deadline — it stays patient until --timeout.
D2=$(setup_discrim_call "$NO_EVENT_BODY" \
"╭──────────────────────────────────────╮
│ >                                    │
╰──────────────────────────────────────╯
  ? for shortcuts" true)
H5=${D2%%|*}; r5=${D2#*|}; CD5=${r5%%|*}; SD5=${r5#*|}
set +e
ERR5=$(HOME="$H5" PATH="$SD5:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD5" --timeout 12 --submit-deadline 4 2>&1 >/dev/null)
RC5=$?
set -e
# Match the ASSERTIVE claim, not the words — the correct hedge legitimately
# contains "may never have submitted", which a naive grep would flag.
if printf '%s' "$ERR5" | grep -qiE "the message never submitted|never submitted into the REPL"; then
  fail "empty box → must not assert 'never submitted'" "err=$ERR5"
else
  pass "empty box → does not assert 'never submitted'"
fi
# Patience is asserted on BUDGET, not wall-clock, because the sleeps are collapsed
# (claude-plugins-fhn3). Giving up at the 4s submit deadline leaves via the
# input-box branch with a different message; only consuming the whole 12s budget
# reaches "Timed out after 12s". Both exits are rc 1, so the message IS the
# discriminator — a stricter test than a stopwatch, which only saw duration.
if [[ $RC5 -ne 0 ]] && printf '%s' "$ERR5" | grep -q "Timed out after 12s in transcript mode"; then
  pass "empty box → spends the whole 12s budget, not just the submit deadline"
else
  fail "empty box → spends the whole 12s budget, not just the submit deadline" \
    "rc=$RC5 err=$ERR5"
fi
# Independent proof it really iterated: one box check per tick from the 4s deadline
# to the 12s budget (ticks at 4, 6, 8, 10).
BOX_CHECKS=0
[[ -f "$SD5/cmux.log" ]] && BOX_CHECKS=$(grep -c "read-screen" "$SD5/cmux.log" || true)
if [[ ${BOX_CHECKS:-0} -ge 3 ]]; then
  pass "empty box → re-checks the input box on every tick past the deadline (${BOX_CHECKS}x)"
else
  fail "empty box → re-checks the input box on every tick past the deadline" \
    "only ${BOX_CHECKS} read-screen calls with a 4s deadline and a 12s budget; rc=$RC5"
fi

# CASE 3 — the surface ref exists but read-screen FAILS (surface died between
# the send and now), so the discriminator is unavailable. Transcript mode only
# runs in CMUX mode, which requires a surface/workspace ref — a call_dir with no
# ref is headless and never reaches the submit deadline at all, so an unreadable
# surface is the real "cannot discriminate" case, not a missing one.
D3=$(setup_discrim_call_broken_screen "$NO_EVENT_BODY")
H6=${D3%%|*}; r6=${D3#*|}; CD6=${r6%%|*}; SD6=${r6#*|}
set +e
ERR6=$(HOME="$H6" PATH="$SD6:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD6" --timeout 12 --submit-deadline 4 2>&1 >/dev/null)
RC6=$?
set -e
if printf '%s' "$ERR6" | grep -qiE "the message never submitted|never submitted into the REPL"; then
  fail "unreadable surface → must not assert 'never submitted'" "err=$ERR6"
else
  pass "unreadable surface → does not assert 'never submitted'"
fi
if printf '%s' "$ERR6" | grep -qiE "could not confirm|no submit confirmation|may (still )?be"; then
  pass "unreadable surface → reports the uncertainty instead of a cause"
else
  fail "unreadable surface → reports the uncertainty instead of a cause" "err=$ERR6"
fi
rm -rf "$H5" "$CD5" "$SD5" "$H6" "$CD6" "$SD6"

# ---- queued follow-ups (claude-plugins-1jpz) -------------------------------
# A follow-up sent while the callee is mid-turn is ENQUEUED, and claude delivers
# it one of two ways: (a) injected into the SAME turn at the next tool boundary
# as an `attachment` record of type "queued_command" — no user record is EVER
# written, yet the model answers it; or (b) flushed after turn end as a genuine
# user record. Correlating on user records only made path (a) look like a
# never-submitted message the receiver had already answered.
echo ""
echo "Queued follow-up delivery:"

# Record shapes copied from a live 2.1.221 transcript.
Q_ENQ='{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-04T22:14:36.125Z","sessionId":"sess-tcm","content":"[CALL_ID: '"$TNONCE"'] do the thing"}'
Q_ATT='{"parentUuid":"cf341cc5-f248-4a10-abee-e89efca05220","isSidechain":false,"attachment":{"type":"queued_command","prompt":"[CALL_ID: '"$TNONCE"'] do the thing","commandMode":"prompt","origin":{"kind":"human"},"timestamp":"2026-08-04T22:14:36.125Z"},"type":"attachment","uuid":"7b3e5d13-7ca1-4f8b-8be2-99bc9d5f5f64","timestamp":"2026-08-04T22:14:36.125Z","sessionId":"sess-tcm","version":"2.1.221","gitBranch":"HEAD"}'

# CASE 4 — path (a) end to end: the answer must come back on exit 0, promptly,
# with no user record anywhere in the transcript.
CT4=$(setup_transcript_call \
"$Q_ENQ
$Q_ATT
{\"type\":\"assistant\",\"isSidechain\":false,\"sessionId\":\"sess-tcm\",\"message\":{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"STATUS: WORK_IN_PROGRESS call_id=$TNONCE\nqueued-injection answer\nSTATUS: DONE call_id=$TNONCE\"}]}}")
H7=${CT4%%|*}; r7=${CT4#*|}; CD7=${r7%%|*}; SD7=${r7#*|}
START7=$SECONDS
set +e
OUT7=$(HOME="$H7" PATH="$SD7:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD7" --timeout 20 --submit-deadline 4 2>/dev/null)
RC7=$?
set -e
EL7=$((SECONDS - START7))
if [[ $RC7 -eq 0 && $EL7 -lt 15 ]] && [[ "$(printf '%s' "$OUT7" | jq -r .response 2>/dev/null)" == *"queued-injection answer"* ]]; then
  pass "mid-turn injection with no user record → returns the answer (${EL7}s)"
else
  fail "mid-turn injection with no user record → returns the answer" "rc=$RC7 elapsed=${EL7}s out=$OUT7"
fi
rm -rf "$H7" "$CD7" "$SD7"

# CASE 5 — a queued message is RENDERED on the callee's screen while it waits,
# so the input-box discriminator would call it "unsubmitted" if the enqueue
# record didn't already prove otherwise. It must stay patient and never blame
# the transport.
D4=$(setup_discrim_call "$Q_ENQ" \
"╭──────────────────────────────────────╮
│ >                                    │
╰──────────────────────────────────────╯
  ⏵⏵ queued: [CALL_ID: $TNONCE] do the thing" true)
H8=${D4%%|*}; r8=${D4#*|}; CD8=${r8%%|*}; SD8=${r8#*|}
set +e
ERR8=$(HOME="$H8" PATH="$SD8:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD8" --timeout 12 --submit-deadline 4 2>&1 >/dev/null)
RC8=$?
set -e
if printf '%s' "$ERR8" | grep -qi "input box"; then
  fail "queued-and-visible → must not be blamed on the input box" "err=$ERR8"
else
  pass "queued-and-visible → not blamed on the input box"
fi
# The enqueue record marks it submitted, so this must reach the plain
# "callee is slower than the budget" timeout — the full 12s, patiently.
if [[ $RC8 -ne 0 ]] && printf '%s' "$ERR8" | grep -q "transcript mode, 12s"; then
  pass "queued-and-visible → spends the whole 12s budget as submitted work"
else
  fail "queued-and-visible → spends the whole 12s budget as submitted work" \
    "rc=$RC8 err=$ERR8"
fi
rm -rf "$H8" "$CD8" "$SD8"

# ---- AWAITING_REVIEW (claude-plugins-n4vy) ---------------------------------
# A checkpointed work order — do step 1, report, hold for the lead's review — had
# no honest terminal STATUS. WORK_IN_PROGRESS was the only truthful thing to emit
# ("the work order is not finished"), and that is exactly what this script treats
# as "keep polling", so the waiter blocked past its 600s tool timeout while the
# callee's finished report sat complete in its transcript and had to be scraped by
# hand. AWAITING_REVIEW returns the body like a terminal status does, but on
# exit 4 and with `awaiting_review: true` in the JSON — and it must NEVER close
# the surface, because the whole point is that a follow-up is coming.
echo ""
echo "AWAITING_REVIEW checkpoint:"

# Same shape as setup_transcript_call, but keep_workspace=false and the cmux stub
# logs every invocation, so we can prove the live surface was left alone.
setup_await_call() {  # $1 = transcript body → echoes "HOME|CALL_DIR|STUBDIR|LOG"
  local body="$1" h cd sd cwd enc log
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-await-XXXXX); sd=$(mktemp -d)
  log="$sd/cmux.log"
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  printf '%s\n' "$body" > "$h/.claude/projects/$enc/sess-tcm.jsonl"
  echo "$cwd"     > "$cd/cwd.txt"
  echo "sess-tcm" > "$cd/session_id.txt"
  echo "$TNONCE"  > "$cd/call_id.txt"
  echo "w1:s1"    > "$cd/surface_ref.txt"
  echo "false"    > "$cd/keep_workspace.txt"   # would normally close the surface
  {
    echo '#!/usr/bin/env bash'
    echo "printf '%s\\n' \"\$*\" >> '$log'"
    echo 'exit 0'
  } > "$sd/cmux"
  chmod +x "$sd/cmux"
  : > "$log"
  echo "$h|$cd|$sd|$log"
}

AW=$(setup_await_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] task 1 of 3, report and hold"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\ntask 1 done, holding for review\nSTATUS: AWAITING_REVIEW call_id='"$TNONCE"'"}]}}')
H9=${AW%%|*}; r9=${AW#*|}; CD9=${r9%%|*}; r9b=${r9#*|}; SD9=${r9b%%|*}; LOG9=${r9b#*|}
START9=$SECONDS
set +e
OUT9=$(HOME="$H9" PATH="$SD9:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CD9" --timeout 40 --submit-deadline 6 2>/dev/null)
RC9=$?
set -e
EL9=$((SECONDS - START9))
if [[ $RC9 -eq 4 && $EL9 -lt 20 ]]; then
  pass "AWAITING_REVIEW returns instead of polling, exit 4 (${EL9}s)"
else
  fail "AWAITING_REVIEW returns instead of polling, exit 4" "rc=$RC9 elapsed=${EL9}s out=$OUT9"
fi
if [[ "$(printf '%s' "$OUT9" | jq -r .response 2>/dev/null)" == *"holding for review"* ]]; then
  pass "AWAITING_REVIEW delivers the response body like a terminal status"
else
  fail "AWAITING_REVIEW delivers the response body" "out=$OUT9"
fi
if [[ "$(printf '%s' "$OUT9" | jq -r '.awaiting_review // false' 2>/dev/null)" == "true" ]]; then
  pass "stdout JSON carries awaiting_review:true"
else
  fail "stdout JSON carries awaiting_review:true" "out=$OUT9"
fi
if [[ "$(jq -r '.awaiting_review // false' "$CD9/response.json" 2>/dev/null)" == "true" ]]; then
  pass "response.json carries awaiting_review:true for a file-reading caller"
else
  fail "response.json carries awaiting_review:true" "$(cat "$CD9/response.json" 2>/dev/null)"
fi
if grep -qE "close-surface|close-workspace" "$LOG9" 2>/dev/null; then
  fail "AWAITING_REVIEW must leave the surface live for the follow-up" "cmux calls: $(cat "$LOG9")"
else
  pass "AWAITING_REVIEW leaves the surface live even with keep_workspace=false"
fi
rm -rf "$H9" "$CD9" "$SD9"

# WORK_IN_PROGRESS semantics unchanged: a WIP-only transcript is still "keep
# polling", so the waiter must sit out the timeout rather than resolving early.
AW2=$(setup_await_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] task 1 of 3"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nstill grinding"}]}}')
HA=${AW2%%|*}; rA=${AW2#*|}; CDA=${rA%%|*}; rAb=${rA#*|}; SDA=${rAb%%|*}; LOGA=${rAb#*|}
set +e
ERRA=$(HOME="$HA" PATH="$SDA:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDA" --timeout 12 --submit-deadline 4 2>&1 >/dev/null)
RCA=$?
set -e
# Resolving early would exit 0 with a response; the only other way out is the
# 12s-budget timeout. So rc 1 plus that message is the whole claim.
if [[ $RCA -eq 1 ]] && printf '%s' "$ERRA" | grep -q "transcript mode, 12s"; then
  pass "WORK_IN_PROGRESS still means keep polling (whole 12s budget, then timeout)"
else
  fail "WORK_IN_PROGRESS still means keep polling" "rc=$RCA err=$ERRA"
fi
rm -rf "$HA" "$CDA" "$SDA"

# ---- BLOCKED: the callee ended its turn on a question ----------------------
# A callee whose work order defines `STATUS: BLOCKED` ends its turn on it to ask
# something. Unrecognized, that read as "still working" and the wait ran on to its
# timeout (herdr: to the stall window). It resolves like AWAITING_REVIEW — body
# delivered, surface left live for the answer — but on its own exit, 7, so a
# caller can tell "callee asked a question" from "checkpoint" and from exit 0.
echo ""
echo "BLOCKED question:"

BL=$(setup_await_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] migrate the schema"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nwhich schema should it target?\nSTATUS: BLOCKED call_id='"$TNONCE"'"}]}}')
HBL=${BL%%|*}; rBL=${BL#*|}; CDBL=${rBL%%|*}; rBLb=${rBL#*|}; SDBL=${rBLb%%|*}; LOGBL=${rBLb#*|}
START_BL=$SECONDS
set +e
OUTBL=$(HOME="$HBL" PATH="$SDBL:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBL" --timeout 40 --submit-deadline 6 2>/dev/null)
RCBL=$?
set -e
ELBL=$((SECONDS - START_BL))
if [[ $RCBL -eq 7 && $ELBL -lt 20 ]]; then
  pass "BLOCKED returns instead of polling, exit 7 (${ELBL}s)"
else
  fail "BLOCKED returns instead of polling, exit 7" "rc=$RCBL elapsed=${ELBL}s out=$OUTBL"
fi
if [[ "$(printf '%s' "$OUTBL" | jq -r .response 2>/dev/null)" == "which schema should it target?" ]]; then
  pass "BLOCKED delivers the callee's question as the response"
else
  fail "BLOCKED delivers the callee's question as the response" "out=$OUTBL"
fi
if [[ "$(jq -r '.blocked // false' "$CDBL/response.json" 2>/dev/null)" == "true" && -f "$CDBL/done" ]]; then
  pass "response.json carries blocked:true, and done is written"
else
  fail "response.json carries blocked:true, and done is written" "$(cat "$CDBL/response.json" 2>/dev/null)"
fi
if grep -qE "close-surface|close-workspace" "$LOGBL" 2>/dev/null; then
  fail "BLOCKED must leave the surface live for the answer" "cmux calls: $(cat "$LOGBL")"
else
  pass "BLOCKED leaves the surface live even with keep_workspace=false"
fi
rm -rf "$HBL" "$CDBL" "$SDBL"

# Scrape fallback (no session id → no transcript): the same contract off the screen.
BS=$(setup_await_call '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unused"}}')
HBS=${BS%%|*}; rBS=${BS#*|}; CDBS=${rBS%%|*}; rBSb=${rBS#*|}; SDBS=${rBSb%%|*}; LOGBS=${rBSb#*|}
rm -f "$CDBS/session_id.txt"
{
  echo '#!/usr/bin/env bash'
  echo "printf '%s\\n' \"\$*\" >> '$LOGBS'"
  echo 'if [[ "$1" == "read-screen" ]]; then'
  echo "  printf '%s\\n' 'STATUS: WORK_IN_PROGRESS call_id=$TNONCE' 'which schema should it target?' 'STATUS: BLOCKED call_id=$TNONCE'"
  echo 'fi'
  echo 'exit 0'
} > "$SDBS/cmux"
set +e
OUTBS=$(HOME="$HBS" PATH="$SDBS:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBS" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBS=$?
set -e
if [[ $RCBS -eq 7 && "$(printf '%s' "$OUTBS" | jq -r '.blocked // false' 2>/dev/null)" == "true" ]] \
   && [[ "$(printf '%s' "$OUTBS" | jq -r .response 2>/dev/null)" == *"which schema should it target?"* ]]; then
  pass "scrape fallback: BLOCKED → exit 7 with the question and blocked:true"
else
  fail "scrape fallback: BLOCKED → exit 7 with the question and blocked:true" "rc=$RCBS out=$OUTBS"
fi
if grep -qE "close-surface|close-workspace" "$LOGBS" 2>/dev/null; then
  fail "scrape fallback: BLOCKED leaves the surface live" "cmux calls: $(cat "$LOGBS")"
else
  pass "scrape fallback: BLOCKED leaves the surface live"
fi
rm -rf "$HBS" "$CDBS" "$SDBS"

# A word the caller declared blocked (status_classes.txt in the call dir) ends the
# wait like BLOCKED, in transcript mode and off the screen, free text and all.
BD=$(setup_await_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] ship it"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nPR 12 touches billing.\nSTATUS: NEEDS_OVERSEER merge PR 12 or hold? call_id='"$TNONCE"'"}]}}')
HBD=${BD%%|*}; rBD=${BD#*|}; CDBD=${rBD%%|*}; rBDb=${rBD#*|}; SDBD=${rBDb%%|*}
printf 'NEEDS_OVERSEER=blocked\n' > "$CDBD/status_classes.txt"
set +e
OUTBD=$(HOME="$HBD" PATH="$SDBD:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBD" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBD=$?
set -e
if [[ $RCBD -eq 7 && "$(jq -r '.status // empty' <<<"$OUTBD")" == "NEEDS_OVERSEER" \
      && "$(jq -r '.detail // empty' <<<"$OUTBD")" == "merge PR 12 or hold?" \
      && "$(jq -r .response <<<"$OUTBD")" == "PR 12 touches billing." ]]; then
  pass "transcript: a declared blocked word → exit 7 with status, detail and the body"
else
  fail "transcript: a declared blocked word → exit 7 with status, detail and the body" "rc=$RCBD out=$OUTBD"
fi
rm -rf "$HBD" "$CDBD" "$SDBD"

# The same ending undeclared is class unknown: exit 9, in transcript mode and off the screen.
BU=$(setup_await_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] ship it"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nPR 12 touches billing.\nSTATUS: NEEDS_OVERSEER merge PR 12 or hold? call_id='"$TNONCE"'"}]}}')
HBU=${BU%%|*}; rBU=${BU#*|}; CDBU=${rBU%%|*}; rBUb=${rBU#*|}; SDBU=${rBUb%%|*}; LOGBU=${rBUb#*|}
START_BU=$SECONDS
set +e
OUTBU=$(HOME="$HBU" PATH="$SDBU:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBU" --timeout 30 --submit-deadline 4 2>/dev/null)
RCBU=$?
set -e
if [[ $RCBU -eq 9 && $((SECONDS - START_BU)) -lt 15 && "$(jq -r '.class // empty' <<<"$OUTBU")" == "unknown" \
      && "$(jq -r '.status // empty' <<<"$OUTBU")" == "NEEDS_OVERSEER" && "$(jq -r '.detail // empty' <<<"$OUTBU")" == "merge PR 12 or hold?" \
      && "$(jq -r '.class // empty' "$CDBU/response.json" 2>/dev/null)" == "unknown" && -f "$CDBU/done" ]]; then
  pass "transcript: an undeclared word → exit 9 fast, class unknown with word and detail"
else
  fail "transcript: an undeclared word → exit 9 fast" "rc=$RCBU out=$OUTBU"
fi
if grep -qE "close-surface|close-workspace" "$LOGBU" 2>/dev/null; then
  fail "an unknown ending leaves the surface live" "cmux calls: $(cat "$LOGBU")"
else
  pass "an unknown ending leaves the surface live"
fi
rm -rf "$HBU" "$CDBU" "$SDBU"

BV=$(setup_await_call '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unused"}}')
HBV=${BV%%|*}; rBV=${BV#*|}; CDBV=${rBV%%|*}; rBVb=${rBV#*|}; SDBV=${rBVb%%|*}; LOGBV=${rBVb#*|}
rm -f "$CDBV/session_id.txt"
{
  echo '#!/usr/bin/env bash'
  echo "printf '%s\\n' \"\$*\" >> '$LOGBV'"
  echo 'if [[ "$1" == "read-screen" ]]; then'
  echo "  printf '%s\\n' 'STATUS: WORK_IN_PROGRESS call_id=$TNONCE' 'PR 12 touches billing.' '⏺ STATUS: NEEDS_OVERSEER merge PR 12 or hold? call_id=$TNONCE'"
  echo 'fi'
  echo 'exit 0'
} > "$SDBV/cmux"
set +e
OUTBV=$(HOME="$HBV" PATH="$SDBV:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBV" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBV=$?
set -e
if [[ $RCBV -eq 9 && "$(jq -r '.class // empty' <<<"$OUTBV")" == "unknown" && "$(jq -r '.detail // empty' <<<"$OUTBV")" == "merge PR 12 or hold?" \
      && "$(jq -r .response <<<"$OUTBV")" == *"PR 12 touches billing."* ]]; then
  pass "scrape fallback: an undeclared word → exit 9 with class unknown and detail"
else
  fail "scrape fallback: an undeclared word → exit 9" "rc=$RCBV out=$OUTBV"
fi
rm -rf "$HBV" "$CDBV" "$SDBV"

# A lowercase word on our nonce off the screen is an unknown ending too.
BW=$(setup_await_call '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unused"}}')
HBW=${BW%%|*}; rBW=${BW#*|}; CDBW=${rBW%%|*}; rBWb=${rBW#*|}; SDBW=${rBWb%%|*}; LOGBW=${rBWb#*|}
rm -f "$CDBW/session_id.txt"
{
  echo '#!/usr/bin/env bash'
  echo 'if [[ "$1" == "read-screen" ]]; then'
  echo "  printf '%s\\n' 'STATUS: WORK_IN_PROGRESS call_id=$TNONCE' 'fixed it.' '⏺ STATUS: done call_id=$TNONCE'"
  echo 'fi'
  echo 'exit 0'
} > "$SDBW/cmux"
set +e
OUTBW=$(HOME="$HBW" PATH="$SDBW:$PATH" HOTLINE_POLL_SLEEP=0 bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBW" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBW=$?
set -e
if [[ $RCBW -eq 9 && "$(jq -r '.class // empty' <<<"$OUTBW")" == "unknown" && "$(jq -r '.status // empty' <<<"$OUTBW")" == "done" \
      && "$(jq -r .response <<<"$OUTBW")" == *"fixed it."* ]]; then
  pass "scrape fallback: a lowercase word on our nonce → exit 9, class unknown"
else
  fail "scrape fallback: a lowercase word on our nonce → exit 9" "rc=$RCBW out=$OUTBW"
fi
rm -rf "$HBW" "$CDBW" "$SDBW"

BN=$(setup_await_call '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unused"}}')
HBN=${BN%%|*}; rBN=${BN#*|}; CDBN=${rBN%%|*}; rBNb=${rBN#*|}; SDBN=${rBNb%%|*}; LOGBN=${rBNb#*|}
rm -f "$CDBN/session_id.txt"
printf 'NEEDS_OVERSEER=blocked\n' > "$CDBN/status_classes.txt"
{
  echo '#!/usr/bin/env bash'
  echo "printf '%s\\n' \"\$*\" >> '$LOGBN'"
  echo 'if [[ "$1" == "read-screen" ]]; then'
  echo "  printf '%s\\n' 'STATUS: WORK_IN_PROGRESS call_id=$TNONCE' 'PR 12 touches billing.' '⏺ STATUS: NEEDS_OVERSEER merge PR 12 or hold? call_id=$TNONCE'"
  echo 'fi'
  echo 'exit 0'
} > "$SDBN/cmux"
set +e
OUTBN=$(HOME="$HBN" PATH="$SDBN:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBN" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBN=$?
set -e
if [[ $RCBN -eq 7 && "$(printf '%s' "$OUTBN" | jq -r '.blocked // false' 2>/dev/null)" == "true" ]] \
   && [[ "$(printf '%s' "$OUTBN" | jq -r '.detail // empty' 2>/dev/null)" == "merge PR 12 or hold?" ]] \
   && [[ "$(printf '%s' "$OUTBN" | jq -r '.status // empty' 2>/dev/null)" == "NEEDS_OVERSEER" ]] \
   && [[ "$(printf '%s' "$OUTBN" | jq -r .response 2>/dev/null)" == *"PR 12 touches billing."* ]]; then
  pass "scrape fallback: a declared blocked word → exit 7 with blocked:true, status and detail"
else
  fail "scrape fallback: a declared blocked word → exit 7 with blocked:true, status and detail" "rc=$RCBN out=$OUTBN"
fi
rm -rf "$HBN" "$CDBN" "$SDBN"

# Scrape fallback, DONE then BLOCKED for the same nonce: the transcript path
# resolves on the earlier terminal (exit 0), so the scrape must too, not exit 7.
BT=$(setup_await_call '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unused"}}')
HBT=${BT%%|*}; rBT=${BT#*|}; CDBT=${rBT%%|*}; rBTb=${rBT#*|}; SDBT=${rBTb%%|*}; LOGBT=${rBTb#*|}
rm -f "$CDBT/session_id.txt"
{
  echo '#!/usr/bin/env bash'
  echo "printf '%s\\n' \"\$*\" >> '$LOGBT'"
  echo 'if [[ "$1" == "read-screen" ]]; then'
  echo "  printf '%s\\n' 'STATUS: WORK_IN_PROGRESS call_id=$TNONCE' 'migrated' 'STATUS: DONE call_id=$TNONCE' 'one more thing?' 'STATUS: BLOCKED call_id=$TNONCE'"
  echo 'fi'
  echo 'exit 0'
} > "$SDBT/cmux"
set +e
OUTBT=$(HOME="$HBT" PATH="$SDBT:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDBT" --timeout 20 --submit-deadline 4 2>/dev/null)
RCBT=$?
set -e
if [[ $RCBT -eq 0 ]] && ! printf '%s' "$OUTBT" | jq -e 'has("blocked")' >/dev/null 2>&1 \
   && [[ "$(printf '%s' "$OUTBT" | jq -r .response 2>/dev/null)" == *"migrated"* ]]; then
  pass "scrape fallback: an earlier DONE wins over a later BLOCKED (exit 0, like transcript mode)"
else
  fail "scrape fallback: an earlier DONE wins over a later BLOCKED" "rc=$RCBT out=$OUTBT"
fi
rm -rf "$HBT" "$CDBT" "$SDBT"

# ---- resumable waiter timeout (claude-plugins-tyaj) ------------------------
# A waiter that runs out of budget writes done+error.txt so a caller who does not
# want to wait again sees the failure without re-polling. That made a long work
# order unwaitable: after the 1800s budget expired once, every re-invocation on the
# same call_dir replayed "Timed out" within seconds, so the caller could not resume
# the wait at all (hit live 2026-08-12; worked around with a hand-rolled monitor).
# A timeout now also drops waiter_timeout.txt, and finding it means "resume", not
# "this call failed".
echo ""
echo "Resuming after a waiter timeout:"

transcript_file_for() {  # $1 = sandboxed HOME → path setup_transcript_call wrote
  local enc; enc=$(printf '%s' "/fake/callee/ws" | sed 's|[^a-zA-Z0-9]|-|g')
  echo "$1/.claude/projects/$enc/sess-tcm.jsonl"
}

# A callee still working when the budget runs out.
RT=$(setup_transcript_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] long work order"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\ngrinding"}]}}')
HB=${RT%%|*}; rB=${RT#*|}; CDB=${rB%%|*}; SDB=${rB#*|}
set +e
ERRB1=$(HOME="$HB" PATH="$SDB:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDB" \
  --timeout 6 --submit-deadline 99 2>&1 >/dev/null)
RCB1=$?
set -e
if [[ $RCB1 -eq 1 && -f "$CDB/waiter_timeout.txt" ]]; then
  pass "an expired budget is recorded as resumable (waiter_timeout.txt)"
else
  fail "an expired budget is recorded as resumable" \
    "rc=$RCB1 files=$(ls "$CDB" | tr '\n' ' ') err=$ERRB1"
fi
if printf '%s' "$ERRB1" | grep -qi "fresh"; then
  pass "the timeout message tells the caller re-running resumes the wait"
else
  fail "the timeout message tells the caller re-running resumes the wait" "err=$ERRB1"
fi

# The callee finishes after the first waiter has already given up.
printf '%s\n' '{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nlate but finished\nSTATUS: WORK_COMPLETE call_id='"$TNONCE"'"}]}}' \
  >> "$(transcript_file_for "$HB")"
set +e
OUTB2=$(HOME="$HB" PATH="$SDB:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDB" \
  --timeout 6 --submit-deadline 99 2>"$SDB/err2.txt")
RCB2=$?
set -e
if [[ $RCB2 -eq 0 ]] && \
   [[ "$(printf '%s' "$OUTB2" | jq -r .response 2>/dev/null)" == *"late but finished"* ]]; then
  pass "re-invoking after a timeout opens a fresh window and returns the answer"
else
  fail "re-invoking after a timeout opens a fresh window and returns the answer" \
    "rc=$RCB2 out=$OUTB2 err=$(cat "$SDB/err2.txt" 2>/dev/null)"
fi
if grep -q "previous waiter gave up" "$SDB/err2.txt" 2>/dev/null; then
  pass "the resume is announced on stderr rather than silently swallowing the marker"
else
  fail "the resume is announced on stderr" "err=$(cat "$SDB/err2.txt" 2>/dev/null)"
fi
if [[ ! -f "$CDB/waiter_timeout.txt" ]]; then
  pass "the marker is cleared once the wait is resumed"
else
  fail "the marker is cleared once the wait is resumed"
fi
rm -rf "$HB" "$CDB" "$SDB"

# A real remote failure — done + error.txt and NO marker — must still short-circuit
# instantly and stay terminal. That fast path is what the marker exists to keep
# intact while making a mere timeout resumable.
TF=$(mktemp -d "$TMP_ROOT"/hotline-term-XXXXX)
echo "w1:s1"            > "$TF/surface_ref.txt"
echo "true"             > "$TF/keep_workspace.txt"
echo "launcher blew up" > "$TF/error.txt"
touch "$TF/done"
set +e
ERRT=$(bash "$DIAL_SCRIPTS/wait-for-response.sh" "$TF" --timeout 6 2>&1 >/dev/null)
RCT=$?
set -e
if [[ $RCT -eq 1 ]] && printf '%s' "$ERRT" | grep -q "launcher blew up" \
   && [[ -f "$TF/done" && -f "$TF/error.txt" ]]; then
  pass "a remote failure with no marker still short-circuits and stays terminal"
else
  fail "a remote failure with no marker still short-circuits and stays terminal" \
    "rc=$RCT err=$ERRT"
fi
rm -rf "$TF"

# A stale marker must never discard a call that actually produced a response.
TG=$(mktemp -d "$TMP_ROOT"/hotline-guard-XXXXX)
echo '{"session_id":"s-guard","response":"already answered"}' > "$TG/response.json"
printf 'budget=6s mode=transcript' > "$TG/waiter_timeout.txt"
touch "$TG/done"
set +e
OUTG=$(bash "$DIAL_SCRIPTS/wait-for-response.sh" "$TG" --timeout 6 2>/dev/null)
RCG=$?
set -e
if [[ $RCG -eq 0 ]] && [[ "$(printf '%s' "$OUTG" | jq -r .response 2>/dev/null)" == "already answered" ]]; then
  pass "a stale marker never discards a call that already produced response.json"
else
  fail "a stale marker never discards a call that already produced response.json" \
    "rc=$RCG out=$OUTG"
fi
rm -rf "$TG"

# ---- shipped poll cadence (claude-plugins-fhn3) ----------------------------
# Every other case in this file runs with HOTLINE_POLL_SLEEP collapsed, so nothing
# else here would notice if the DEFAULT were broken — and a 0 default would turn the
# production poller into a spin-loop hammering jq and cmux. This is the one case
# that runs the shipped cadence: a 2s budget is 1 tick and must cost ~2s. $SECONDS
# differences floor, so a real 2s sleep reads >= 2 and the collapsed ~0.2s tick
# reads <= 1.
echo ""
echo "Shipped poll cadence (override unset):"

DC=$(setup_transcript_call \
'{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] work"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nworking"}]}}')
HC=${DC%%|*}; rC=${DC#*|}; CDC=${rC%%|*}; SDC=${rC#*|}
STARTC=$SECONDS
set +e
env -u HOTLINE_POLL_SLEEP HOME="$HC" PATH="$SDC:$PATH" \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDC" --timeout 2 --submit-deadline 99 \
  >/dev/null 2>&1
RCC=$?
set -e
ELC=$((SECONDS - STARTC))
if [[ $RCC -eq 1 && $ELC -ge 2 ]]; then
  pass "unset override → poller sleeps the shipped 2s per tick (${ELC}s for a 2s budget)"
else
  fail "unset override → poller sleeps the shipped 2s per tick" \
    "rc=$RCC elapsed=${ELC}s; a 2s budget should cost ~2s of wall-clock"
fi
rm -rf "$HC" "$CDC" "$SDC"

# ===========================================================================
# Response-time cleanup: the right verb, scoped, and never silent.
#
# TWO BUGS MEET HERE. `cmux close-surface --surface <handle>` resolves inside the
# caller's inherited workspace context and answers "Surface not found" out of it,
# so the close that passed --surface alone silently no-op'd and leaked the surface
# (claude-plugins-5k43) — under `|| true`, so nothing anywhere recorded it. And a
# DETACHED call now records a surface handle of its own so a follow-up can reuse
# its tab (claude-plugins-zaus), which means the surface-vs-workspace decision can
# no longer be read off which handle files exist: cmux refuses to close the last
# surface in a workspace, so closing the surface would leave the detached tab open
# forever. placement.txt decides.
# ===========================================================================
echo ""
echo "Response-time cleanup:"

CLEAN_SURF="11111111-2222-4333-8444-555555555555"

# A finished turn, keep_workspace=false, and a cmux stub that logs every call and
# answers `tree` so a scoped close can resolve its workspace.
setup_cleanup_call() {  # $1 = placement  → echoes "HOME|CALL_DIR|STUBDIR|LOG"
  local placement="$1" h cd sd cwd enc log
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-clean-XXXXX); sd=$(mktemp -d)
  log="$sd/cmux.log"
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  cat > "$h/.claude/projects/$enc/sess-tcm.jsonl" <<JSONL
{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: $TNONCE] finish up"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id=$TNONCE\\nall done\\nSTATUS: DONE call_id=$TNONCE"}]}}
JSONL
  echo "$cwd"       > "$cd/cwd.txt"
  echo "sess-tcm"   > "$cd/session_id.txt"
  echo "$TNONCE"    > "$cd/call_id.txt"
  echo "$placement" > "$cd/placement.txt"
  echo "false"      > "$cd/keep_workspace.txt"
  # BOTH handles, on BOTH placements. That is the point of this section: the files
  # no longer say which verb to use, and a detached call really does carry a
  # surface handle now.
  echo "$CLEAN_SURF" > "$cd/surface_ref.txt"
  # workspace_id.txt alongside the ref, exactly as the detached launcher writes
  # both: the ref is the send/read target, the UUID is what a close scopes with.
  if [[ "$placement" == "detached" ]]; then
    echo "workspace:7" > "$cd/workspace_ref.txt"
    [[ -z "${CLEAN_NO_WS_ID:-}" ]] && echo "WS-UUID-7" > "$cd/workspace_id.txt"
  fi
  cat > "$sd/cmux" <<STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> '$log'
if [[ "\$1" == "tree" ]]; then
  jq -nc --arg s '$CLEAN_SURF' '{windows:[{workspaces:[{id:"WS-UUID-7",ref:"workspace:7",
    panes:[{selected_surface_id:\$s, surfaces:[{id:\$s,ref:"surface:7"}]}]}]}]}'
fi
# CMUX_REFUSE_CLOSE models the failure this whole section exists for: a close cmux
# will not perform, which used to vanish into \`|| true\`.
if [[ "\$1" == "close-surface" && -n "\${CMUX_REFUSE_CLOSE:-}" ]]; then
  echo 'not_found: Surface not found' >&2
  exit 1
fi
# CMUX_NEEDS_FORCE models cmux 0.65.0: a close of anything holding a live process
# (the callee's REPL, always) is refused unless --force rides along.
# CMUX_SCREEN_FILE feeds read-screen, for the paths that read the callee's box.
if [[ "\$1" == "read-screen" && -n "\${CMUX_SCREEN_FILE:-}" ]]; then cat "\$CMUX_SCREEN_FILE"; fi
# CMUX_REFUSE_CONFIRM: 0.65.0's refusal verbatim, preceded by the deprecation banner
# the aliased verbs print, and refused even WITH --force so a failure can be forced.
# CMUX_QUIET as seen by the close is logged so a test can pin that it is set.
if [[ "\$1" == "close-surface" || "\$1" == "close-workspace" ]]; then
  printf '%s\\n' "\${CMUX_QUIET:-unset}" >> '$sd/quiet.log'
  if [[ -n "\${CMUX_REFUSE_CONFIRM:-}" ]]; then
    echo "cmux: '\$1' is now an alias for 'cmux workspace close'. The legacy form keeps working indefinitely; set CMUX_QUIET=1 to silence this notice." >&2
    echo 'Error: confirmation_required: Workspace has a running process; retry with --force' >&2
    exit 1
  fi
fi
if [[ ( "\$1" == "close-surface" || "\$1" == "close-workspace" ) && -n "\${CMUX_NEEDS_FORCE:-}" && " \$* " != *" --force "* ]]; then
  echo 'Error: confirmation_required: has a running process; retry with --force' >&2
  exit 1
fi
exit 0
STUB
  chmod +x "$sd/cmux"
  : > "$log"
  echo "$h|$cd|$sd|$log"
}

# --- Surface placement: close the SURFACE, scoped to its workspace, by UUID ---
CL=$(setup_cleanup_call side)
HL=${CL%%|*}; rL=${CL#*|}; CDL=${rL%%|*}; rLb=${rL#*|}; SDL=${rLb%%|*}; LOGL=${rLb#*|}
set +e
OUTL=$(HOME="$HL" PATH="$SDL:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDL" \
  --timeout 20 --submit-deadline 6 2>/dev/null)
RCL=$?
set -e
if [[ $RCL -eq 0 && "$(printf '%s' "$OUTL" | jq -r .response 2>/dev/null)" == *"all done"* ]]; then
  pass "a finished surface-placement call returns its response, exit 0"
else
  fail "a finished surface-placement call returns its response, exit 0" "rc=$RCL out=$OUTL"
fi
if grep -q "close-surface --workspace WS-UUID-7 --surface $CLEAN_SURF" "$LOGL" 2>/dev/null; then
  pass "…and its close-surface carries --workspace, both halves as UUIDs"
else
  fail "…and its close-surface carries --workspace, both halves as UUIDs" \
       "cmux calls: $(cat "$LOGL" 2>/dev/null || echo NONE)"
fi
if ! grep -q "close-workspace" "$LOGL" 2>/dev/null; then
  pass "…and closes no workspace: the surface lives in the caller's own window"
else
  fail "…and closes no workspace" "cmux calls: $(cat "$LOGL")"
fi
rm -rf "$HL" "$CDL" "$SDL"

# --- Detached placement: still the WORKSPACE, surface handle notwithstanding ---
# THE AUTO-CLOSE GUARD. Were the sub-mode still inferred from surface_ref.txt this
# would close the surface — which cmux refuses for the last surface in a workspace
# — and a detached tab would survive every call it hosted.
CL=$(setup_cleanup_call detached)
HM=${CL%%|*}; rM=${CL#*|}; CDM=${rM%%|*}; rMb=${rM#*|}; SDM=${rMb%%|*}; LOGM=${rMb#*|}
set +e
OUTM=$(HOME="$HM" PATH="$SDM:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDM" \
  --timeout 20 --submit-deadline 6 2>/dev/null)
RCM=$?
set -e
if [[ $RCM -eq 0 ]]; then
  pass "a finished detached call returns its response too, exit 0"
else
  fail "a finished detached call returns its response too, exit 0" "rc=$RCM out=$OUTM"
fi
# BY UUID, not by the `workspace:7` ref the launcher sent to. The close fires up
# to 30 minutes later, and a tab closing earlier in the window renumbers slot 7
# onto the user's own workspace — which is then what gets reaped. workspace_id.txt
# exists for this; pinning the positional form here is what kept it unread.
if grep -q "close-workspace --workspace WS-UUID-7" "$LOGM" 2>/dev/null; then
  pass "…and its tab auto-closes by CLOSE-WORKSPACE, by UUID, even though it cached a surface"
else
  fail "…and its tab auto-closes by CLOSE-WORKSPACE, by UUID, even though it cached a surface" \
       "cmux calls: $(cat "$LOGM" 2>/dev/null || echo NONE)"
fi
if ! grep -q "close-workspace --workspace workspace:7" "$LOGM" 2>/dev/null; then
  pass "…and never the positional ref, which names whatever sits in slot 7 at close time"
else
  fail "…and never the positional ref, which names whatever sits in slot 7 at close time" \
       "cmux calls: $(cat "$LOGM" 2>/dev/null || echo NONE)"
fi
if ! grep -q "close-surface" "$LOGM" 2>/dev/null; then
  pass "…closing no surface: cmux refuses the last one in a workspace, so the tab would survive"
else
  fail "…closing no surface" "cmux calls: $(cat "$LOGM")"
fi
rm -rf "$HM" "$CDM" "$SDM"

# --- A LEGACY detached call dir has only the ref, and still closes ------------
# Call dirs written before workspace_id.txt existed must keep working, on exactly
# the handle they always used. The fallback is the ref, not "do not close".
CL=$(CLEAN_NO_WS_ID=1 setup_cleanup_call detached)
HO=${CL%%|*}; rO=${CL#*|}; CDO=${rO%%|*}; rOb=${rO#*|}; SDO=${rOb%%|*}; LOGO=${rOb#*|}
set +e
HOME="$HO" PATH="$SDO:$PATH" bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDO" \
  --timeout 20 --submit-deadline 6 >/dev/null 2>&1
set -e
if grep -q "close-workspace --workspace workspace:7" "$LOGO" 2>/dev/null; then
  pass "a legacy detached dir with no workspace_id.txt falls back to the ref"
else
  fail "a legacy detached dir with no workspace_id.txt falls back to the ref" \
       "cmux calls: $(cat "$LOGO" 2>/dev/null || echo NONE)"
fi
rm -rf "$HO" "$CDO" "$SDO"

# --- A close cmux REFUSES is recorded, not swallowed -------------------------
CL=$(setup_cleanup_call side)
HN=${CL%%|*}; rN=${CL#*|}; CDN=${rN%%|*}; rNb=${rN#*|}; SDN=${rNb%%|*}; LOGN=${rNb#*|}
set +e
OUTN=$(HOME="$HN" PATH="$SDN:$PATH" CMUX_REFUSE_CLOSE=1 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDN" --timeout 20 --submit-deadline 6 \
  2>"$CDN/stderr.txt")
RCN=$?
set -e
# The CALL succeeded — the response was captured. Only the cleanup failed, so the
# exit code must not move; what changes is that the failure is visible at all.
if [[ $RCN -eq 0 && "$(printf '%s' "$OUTN" | jq -r .response 2>/dev/null)" == *"all done"* ]]; then
  pass "a refused close does not fail the call: the response was still captured"
else
  fail "a refused close does not fail the call" "rc=$RCN out=$OUTN"
fi
if [[ "$(printf '%s' "$OUTN" | jq -r '.cleanup_error // empty' 2>/dev/null)" == *"Surface not found"* ]]; then
  pass "…and the refusal rides out on the response JSON, which is what an agent reads"
else
  fail "…and the refusal rides out on the response JSON" "out=$OUTN"
fi
if grep -q "Surface not found" "$CDN/cleanup_err.txt" 2>/dev/null; then
  pass "…and lands in cleanup_err.txt for whoever goes looking in the call dir"
else
  fail "…and lands in cleanup_err.txt" "$(cat "$CDN/cleanup_err.txt" 2>/dev/null || echo NONE)"
fi
if grep -q "Surface not found" "$CDN/stderr.txt" 2>/dev/null; then
  pass "…and on stderr, leaving stdout pure JSON"
else
  fail "…and on stderr, leaving stdout pure JSON" "$(cat "$CDN/stderr.txt" 2>/dev/null || echo NONE)"
fi
rm -rf "$HN" "$CDN" "$SDN"

# --- cmux 0.65.0 prints a deprecation banner BEFORE the real error ----------
# The recorded error was cut to its first 140 chars, so the banner filled it and
# `confirmation_required` never showed. Both closes must record the error itself,
# and must set CMUX_QUIET=1 so a cmux that honors it never prints the banner.
for _pl in side detached; do
  CL=$(setup_cleanup_call "$_pl")
  HB=${CL%%|*}; rB=${CL#*|}; CDB=${rB%%|*}; rBb=${rB#*|}; SDB=${rBb%%|*}; LOGB=${rBb#*|}
  set +e
  OUTB=$(HOME="$HB" PATH="$SDB:$PATH" CMUX_REFUSE_CONFIRM=1 \
    bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDB" --timeout 20 --submit-deadline 6 2>/dev/null)
  set -e
  _rec=$(printf '%s' "$OUTB" | jq -r '.cleanup_error // empty' 2>/dev/null)
  if [[ "$_rec" == *"confirmation_required"* && "$_rec" != *"is now an alias"* ]]; then
    pass "a $_pl close refused behind the deprecation banner records confirmation_required, not the banner"
  else
    fail "a $_pl close refused behind the deprecation banner records confirmation_required" "cleanup_error=[$_rec]"
  fi
  if grep -qx "1" "$SDB/quiet.log" 2>/dev/null; then
    pass "…and the $_pl close runs with CMUX_QUIET=1"
  else
    fail "…and the $_pl close runs with CMUX_QUIET=1" "quiet.log=$(cat "$SDB/quiet.log" 2>/dev/null || echo NONE)"
  fi
  rm -rf "$HB" "$CDB" "$SDB"
done

# --- cmux 0.65.0 refuses a live process: the captured response is the proof ---
# Both placements are closed with --force, and ONLY after the response was captured.
for _pl in side detached; do
  CL=$(setup_cleanup_call "$_pl")
  HF=${CL%%|*}; rF=${CL#*|}; CDF=${rF%%|*}; rFb=${rF#*|}; SDF=${rFb%%|*}; LOGF=${rFb#*|}
  set +e
  OUTF=$(HOME="$HF" PATH="$SDF:$PATH" CMUX_NEEDS_FORCE=1 \
    bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDF" --timeout 20 --submit-deadline 6 2>/dev/null)
  set -e
  if [[ "$_pl" == "side" ]]; then _verb="close-surface --workspace WS-UUID-7 --surface $CLEAN_SURF --force"
  else _verb="close-workspace --workspace WS-UUID-7 --force"; fi
  if grep -qF -- "$_verb" "$LOGF" 2>/dev/null && [[ -z "$(printf '%s' "$OUTF" | jq -r '.cleanup_error // empty' 2>/dev/null)" ]] \
     && [[ ! -s "$CDF/cleanup_err.txt" ]]; then
    pass "a $_pl call closes with --force on a cmux that demands it, recording no failure"
  else
    fail "a $_pl call closes with --force on a cmux that demands it" \
         "cmux calls: $(cat "$LOGF" 2>/dev/null || echo NONE) out=$OUTF"
  fi
  rm -rf "$HF" "$CDF" "$SDF"
done

# The same function closes after a TIMEOUT, where nothing was captured. That close
# must never carry --force: it has no proof the callee is done, and a refusal here
# is the right outcome.
CL=$(setup_cleanup_call detached)
HT=${CL%%|*}; rT=${CL#*|}; CDT=${rT%%|*}; rTb=${rT#*|}; SDT=${rTb%%|*}; LOGT=${rTb#*|}
printf '%s\n' '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] finish up"}}' \
  > "$HT/.claude/projects/-fake-callee-ws/sess-tcm.jsonl"
set +e
HOME="$HT" PATH="$SDT:$PATH" CMUX_NEEDS_FORCE=1 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDT" --timeout 4 --submit-deadline 2 >/dev/null 2>&1
RCT=$?
set -e
if [[ $RCT -ne 0 ]] && grep -q "close-workspace" "$LOGT" 2>/dev/null && ! grep -q -- "--force" "$LOGT" 2>/dev/null; then
  pass "a timed-out call's close never carries --force"
else
  fail "a timed-out call's close never carries --force" "rc=$RCT cmux calls: $(cat "$LOGT" 2>/dev/null || echo NONE)"
fi
rm -rf "$HT" "$CDT" "$SDT"

# The two OTHER exits that close without proof, pinned the same way: a mutation that
# added `force` to either survived the suite. Both leave a callee that may well still
# be working, so a refusal is the correct outcome there.
# (a) Message parked UNSUBMITTED in the callee's box: the BOX_RC=0 fast-fail, exit 1.
BOXSCREEN=$(mktemp)
printf '%s\n' "$GLYPH do the thing" "────────────────────────────────────────" \
  "${GLYPH}${NBSP}[Pasted text #2 +18 lines]" "────────────────────────────────────────" > "$BOXSCREEN"
CL=$(setup_cleanup_call detached)
HU=${CL%%|*}; rU=${CL#*|}; CDU=${rU%%|*}; rUb=${rU#*|}; SDU=${rUb%%|*}; LOGU=${rUb#*|}
printf '%s\n' '{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"unrelated chatter"}}' \
  > "$HU/.claude/projects/-fake-callee-ws/sess-tcm.jsonl"
set +e
ERRU=$(HOME="$HU" PATH="$SDU:$PATH" CMUX_NEEDS_FORCE=1 CMUX_SCREEN_FILE="$BOXSCREEN" \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDU" --timeout 60 --submit-deadline 4 2>&1 >/dev/null)
RCU=$?
set -e
if [[ $RCU -eq 1 ]] && printf '%s' "$ERRU" | grep -q "still sitting UNSUBMITTED" \
   && grep -q "close-workspace" "$LOGU" 2>/dev/null && ! grep -q -- "--force" "$LOGU" 2>/dev/null; then
  pass "an unsubmitted-transport fast-fail's close never carries --force"
else
  fail "an unsubmitted-transport fast-fail's close never carries --force" "rc=$RCU err=$ERRU cmux calls: $(cat "$LOGU" 2>/dev/null || echo NONE)"
fi
rm -rf "$HU" "$CDU" "$SDU" "$BOXSCREEN"

# (b) Scrape mode (no session id → no transcript) that never sees a STATUS: timeout, exit 1.
CL=$(setup_cleanup_call detached)
HV=${CL%%|*}; rV=${CL#*|}; CDV=${rV%%|*}; rVb=${rV#*|}; SDV=${rVb%%|*}; LOGV=${rVb#*|}
rm -f "$CDV/session_id.txt"
set +e
ERRV=$(HOME="$HV" PATH="$SDV:$PATH" CMUX_NEEDS_FORCE=1 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$CDV" --timeout 4 --submit-deadline 2 2>&1 >/dev/null)
RCV=$?
set -e
if [[ $RCV -eq 1 ]] && printf '%s' "$ERRV" | grep -q "Timed out waiting for STATUS" \
   && grep -q "close-workspace" "$LOGV" 2>/dev/null && ! grep -q -- "--force" "$LOGV" 2>/dev/null; then
  pass "a scrape-mode timeout's close never carries --force"
else
  fail "a scrape-mode timeout's close never carries --force" "rc=$RCV err=$ERRV cmux calls: $(cat "$LOGV" 2>/dev/null || echo NONE)"
fi
rm -rf "$HV" "$CDV" "$SDV"

# ---- the when-to-read gate: cmux events instead of a 2s tick ---------------
# Once the transcript has confirmed our message submitted, the only thing left to
# look for is the turn ending — and re-deriving that from the transcript every 2s
# is ~900 reads across a 30-minute work order. The gate blocks on
# agent.hook.Stop for the callee's SESSION instead.
#
# What these cases pin is WHEN it arms and what it is allowed to arm on, because
# both halves have a failure mode worse than the polling they replace:
#   • Arming BEFORE submit is confirmed would swallow the submit deadline and the
#     input-box check, which are the only things that tell "sitting unsubmitted in
#     the box" from "submitted, model working" (claude-plugins-mo8m).
#   • Arming without the before-marker would match a REPLAYED Stop from the
#     retained buffer and return instantly — a gate that silently degenerates into
#     the poll it replaced, which no behavioural assertion would notice.
# The session-attribution half is pinned in events-primitives_test.sh, against the
# primitive, where a foreign frame's rejection is deterministic.
echo ""
echo "when-to-read gate (cmux events):"

GNONCE="gatenonce3c0001"
GSESS="d1d722b9-d8c1-42ef-987e-468ce2662c73"
GCOMPOSITE="cmux-feed-v1:Y2xhdWRl:$(printf '%s' "$GSESS" | base64 | tr -d '\n')"

# setup_gate_call <transcript-body> <events:on|off> → "HOME|CALL_DIR|STUBDIR"
# The cmux stub logs every call. `events`:
#   --snapshot  → the ack alone, which is what a real cmux prints (and what
#                 --no-ack would suppress entirely).
#   otherwise   → one Stop frame for OUR session, AND — modelling the real
#                 sequence — it appends the callee's terminal STATUS to the
#                 transcript as it serves that frame. The turn ends, then the
#                 answer is on disk; the read at the top of the next iteration is
#                 what finds it. So a gate wired into the wrong place in the loop
#                 shows up as a timeout rather than as a response.
setup_gate_call() {
  local body="$1" events="$2"
  local h cd sd cwd enc tx
  h=$(mktemp -d); cd=$(mktemp -d "$TMP_ROOT"/hotline-gate-XXXXX); sd=$(mktemp -d)
  cwd="/fake/callee/ws"
  enc=$(printf '%s' "$cwd" | sed 's|[^a-zA-Z0-9]|-|g')
  mkdir -p "$h/.claude/projects/$enc"
  tx="$h/.claude/projects/$enc/$GSESS.jsonl"
  printf '%s\n' "$body" > "$tx"
  echo "$cwd"   > "$cd/cwd.txt"
  echo "$GSESS" > "$cd/session_id.txt"
  echo "$GNONCE" > "$cd/call_id.txt"
  echo "w1:s1"  > "$cd/surface_ref.txt"
  echo "true"   > "$cd/keep_workspace.txt"
  # The callee's answer is written HERE, in the suite's own quoting, and the stub
  # only cats it. Building that JSONL record inside the stub heredoc meant printf
  # rendering the \n inside its text field as a real newline, which split the record
  # and left the extractor an unparseable transcript — and an unparseable transcript
  # FALLS BACK to the screen scrape, so the case failed as an opaque timeout with no
  # hint that the fixture was what was broken.
  printf '%s\n' '{"type":"assistant","isSidechain":false,"sessionId":"'"$GSESS"'","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$GNONCE"'\ngate-sourced answer\nSTATUS: DONE call_id='"$GNONCE"'"}]}}' > "$sd/answer.jsonl"
  cat > "$sd/cmux" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$sd/calls.log"
[[ "\$1" != "events" ]] && exit 0
[[ "$events" != "on" ]] && exit 0
shift
snap=0; noack=0
for a in "\$@"; do
  [[ "\$a" == "--snapshot" ]] && snap=1
  [[ "\$a" == "--no-ack" ]] && noack=1
done
if [[ \$snap -eq 1 ]]; then
  [[ \$noack -eq 1 ]] && exit 0
  printf '{"type":"ack","resume":{"oldest_seq":1,"latest_seq":900,"gap":false}}\n'
  exit 0
fi
cat "$sd/answer.jsonl" >> "$tx"
printf '{"name":"agent.hook.Stop","seq":901,"surface_id":null,"payload":{"phase":"completed","session_id":"$GCOMPOSITE","cwd":"/fake/callee/ws"}}\n'
echo "Error: Timed out waiting for a matching event" >&2
exit 0
STUB
  chmod +x "$sd/cmux"
  echo "$h|$cd|$sd"
}

# The transcript as it stands at the moment of the first read: our message is IN
# (so the submit is confirmed and the gate may arm) and the callee has not
# answered yet.
GATE_SUBMITTED='{"type":"user","isSidechain":false,"sessionId":"'"$GSESS"'","message":{"content":"[CALL_ID: '"$GNONCE"'] do the thing"}}'

# --- 1. It arms once the submit is confirmed, and the answer still comes back --
GC=$(setup_gate_call "$GATE_SUBMITTED" on)
GH=${GC%%|*}; grest=${GC#*|}; GCD=${grest%%|*}; GSD=${grest#*|}
set +e
GOUT=$(HOME="$GH" PATH="$GSD:$PATH" HOTLINE_CMUX_TURN_WAIT_SLICE=2 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$GCD" --timeout 30 --submit-deadline 6 2>/dev/null)
GRC=$?
set -e
if [[ $GRC -eq 0 ]] && [[ "$(printf '%s' "$GOUT" | jq -r .response 2>/dev/null)" == *"gate-sourced answer"* ]]; then
  pass "the gated wait still returns the transcript's answer"
else
  fail "the gated wait still returns the transcript's answer" "rc=$GRC out=$GOUT"
fi
if grep -q 'events .*--name agent.hook.Stop' "$GSD/calls.log" 2>/dev/null; then
  pass "…by blocking on a turn-end event rather than ticking"
else
  fail "…by blocking on a turn-end event rather than ticking" "calls: $(cat "$GSD/calls.log" 2>/dev/null)"
fi
# THE BEFORE-MARKER. Without --after, the retained buffer replays a Stop from a
# turn that ended before this wait began, the gate returns instantly on every
# tick, and it becomes the 2s poll again with nothing to show that it did.
if grep 'events .*--name agent.hook.Stop' "$GSD/calls.log" | grep -qv -- '--after'; then
  fail "every turn-end wait is scoped by a before-marker" "calls: $(grep events "$GSD/calls.log")"
else
  pass "every turn-end wait is scoped by a before-marker (--after)"
fi
rm -rf "$GH" "$GCD" "$GSD"

# --- 2. It does NOT arm while the submit is unconfirmed -----------------------
# The fast-fail path owns those ticks: the submit deadline and the input-box check
# are what distinguish a parked payload from a working callee, and a 30s block
# would swallow both.
GC=$(setup_gate_call '{"type":"user","isSidechain":false,"sessionId":"'"$GSESS"'","message":{"content":"unrelated chatter"}}' on)
GH=${GC%%|*}; grest=${GC#*|}; GCD=${grest%%|*}; GSD=${grest#*|}
set +e
HOME="$GH" PATH="$GSD:$PATH" HOTLINE_CMUX_TURN_WAIT_SLICE=2 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$GCD" --timeout 8 --submit-deadline 2 >/dev/null 2>&1
set -e
if grep -q 'events .*--name agent.hook.Stop' "$GSD/calls.log" 2>/dev/null; then
  fail "no turn-end wait runs before the submit is confirmed" "calls: $(cat "$GSD/calls.log")"
else
  pass "no turn-end wait runs before the submit is confirmed"
fi
rm -rf "$GH" "$GCD" "$GSD"

# --- 3. A cmux with no event stream keeps the poll ---------------------------
# The screen-reading and transcript-polling paths are the only thing that works
# outside cmux or on a build predating the stream, so the gate has to be absent,
# not merely unsuccessful.
GC=$(setup_gate_call "$GATE_SUBMITTED" off)
GH=${GC%%|*}; grest=${GC#*|}; GCD=${grest%%|*}; GSD=${grest#*|}
set +e
HOME="$GH" PATH="$GSD:$PATH" HOTLINE_CMUX_TURN_WAIT_SLICE=2 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$GCD" --timeout 8 --submit-deadline 6 >/dev/null 2>&1
set -e
if grep -q 'events .*--name agent.hook.Stop' "$GSD/calls.log" 2>/dev/null; then
  fail "a cmux whose event stream is unreadable runs no turn-end wait" "calls: $(cat "$GSD/calls.log")"
else
  pass "a cmux whose event stream is unreadable runs no turn-end wait"
fi
rm -rf "$GH" "$GCD" "$GSD"

# --- 4. The escape hatch -----------------------------------------------------
GC=$(setup_gate_call "$GATE_SUBMITTED" on)
GH=${GC%%|*}; grest=${GC#*|}; GCD=${grest%%|*}; GSD=${grest#*|}
set +e
HOME="$GH" PATH="$GSD:$PATH" HOTLINE_CMUX_TURN_WAIT_SLICE=0 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$GCD" --timeout 8 --submit-deadline 6 >/dev/null 2>&1
set -e
if grep -q 'events .*--name agent.hook.Stop' "$GSD/calls.log" 2>/dev/null; then
  fail "HOTLINE_CMUX_TURN_WAIT_SLICE=0 restores the plain poll" "calls: $(cat "$GSD/calls.log")"
else
  pass "HOTLINE_CMUX_TURN_WAIT_SLICE=0 restores the plain poll"
fi
rm -rf "$GH" "$GCD" "$GSD"

# --- 5. The SHIPPED default arms it ------------------------------------------
# Every case above sets the slice, so a default of "" or 0 would leave the gate
# permanently disarmed in production while all four of them still passed. This one
# runs with HOTLINE_CMUX_TURN_WAIT_SLICE unset. (The stub answers immediately, so
# the 30s default costs nothing here.)
GC=$(setup_gate_call "$GATE_SUBMITTED" on)
GH=${GC%%|*}; grest=${GC#*|}; GCD=${grest%%|*}; GSD=${grest#*|}
set +e
GOUT=$(env -u HOTLINE_CMUX_TURN_WAIT_SLICE HOME="$GH" PATH="$GSD:$PATH" \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$GCD" --timeout 30 --submit-deadline 6 2>/dev/null)
GRC=$?
set -e
if grep -q 'events .*--name agent.hook.Stop' "$GSD/calls.log" 2>/dev/null \
   && [[ $GRC -eq 0 ]]; then
  pass "the shipped default (no HOTLINE_CMUX_TURN_WAIT_SLICE) arms the gate"
else
  fail "the shipped default (no HOTLINE_CMUX_TURN_WAIT_SLICE) arms the gate" \
    "rc=$GRC calls: $(cat "$GSD/calls.log" 2>/dev/null)"
fi
rm -rf "$GH" "$GCD" "$GSD"

# ---- supersede: the same caller's own follow-up is not a reassignment ---------
# A follow-up the caller dials into the same busy session reads, in the transcript,
# exactly like a human handing the callee a new task. dial.sh records it as
# superseded_by.json in this call dir, and the waiter exits 8 at once naming the
# new call dir — no grace window, no "reassigned" verdict. No marker (a different
# caller's dial, or a human) keeps exit 3.
echo ""
echo "Supersede marker:"

SUP_NEW_NONCE="newnonce0sup0001"
SUP_BODY='{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"[CALL_ID: '"$TNONCE"'] do the thing"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nworking"}]}}
{"type":"user","isSidechain":false,"sessionId":"sess-tcm","message":{"content":"<command-name>/hotline:hotline-ringing</command-name>\n<command-args>[CALL_ID: '"$SUP_NEW_NONCE"'] [FOLLOW_UP] [MODE: work_order] [CALLER: /c] [SESSION: caller-x]\nand one more thing</command-args>"}}'

setup_sup_call() {  # $1 = transcript body, $2 = write marker (true/false) → "HOME|CALL_DIR|STUBDIR|LOG"
  local ct h rest cd sd log
  ct=$(setup_transcript_call "$1")
  h=${ct%%|*}; rest=${ct#*|}; cd=${rest%%|*}; sd=${rest#*|}
  # keep_workspace=false + a logging cmux: exit 8 must close NOTHING, because the
  # follow-up it names is running in that same surface.
  echo "false" > "$cd/keep_workspace.txt"
  log="$sd/cmux.log"; : > "$log"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\nexit 0\n' "$log" > "$sd/cmux"
  chmod +x "$sd/cmux"
  if [[ "$2" == true ]]; then
    jq -n --arg d "$TMP_ROOT/hotline-call-NEWDIR" --arg id "$SUP_NEW_NONCE" \
      '{call_dir:$d, call_id:$id}' > "$cd/superseded_by.json"
  fi
  echo "$h|$cd|$sd|$log"
}

# S1 — marker + the follow-up's prompt in the transcript → exit 8, immediately.
# Grace and budget are both enormous, so only the marker can end it fast.
SC=$(setup_sup_call "$SUP_BODY" true)
SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}; SLOG=${r#*|}
set +e
SERR=$(HOME="$SH" PATH="$SSD:$PATH" HOTLINE_PREEMPT_GRACE=4000 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 6000 --submit-deadline 99 2>&1 >/dev/null)
SRC=$?
set -e
if [[ $SRC -eq 8 ]] && printf '%s' "$SERR" | grep -q "hotline-call-NEWDIR" \
   && printf '%s' "$SERR" | grep -q "$SUP_NEW_NONCE"; then
  pass "a superseded call exits 8 naming the new call dir and nonce"
else
  fail "a superseded call exits 8 naming the new call dir and nonce" "rc=$SRC err=$SERR"
fi
if printf '%s' "$SERR" | grep -qi "reassigned\|grace window"; then
  fail "exit 8 does not say reassigned or wait out the grace" "err=$SERR"
else
  pass "exit 8 does not say reassigned or wait out the grace"
fi
if grep -q "close-" "$SLOG"; then
  fail "exit 8 leaves the surface the follow-up is running in open" "cmux: $(cat "$SLOG")"
else
  pass "exit 8 leaves the surface the follow-up is running in open"
fi
rm -rf "$SH" "$SCD" "$SSD"

# S2 — same transcript, NO marker (another caller's dial, or a human) → exit 3.
SC=$(setup_sup_call "$SUP_BODY" false)
SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}
set +e
SERR=$(HOME="$SH" PATH="$SSD:$PATH" HOTLINE_PREEMPT_GRACE=6 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 60 --submit-deadline 99 2>&1 >/dev/null)
SRC=$?
set -e
if [[ $SRC -eq 3 ]]; then
  pass "without a marker the same prompt still preempts (exit 3)"
else
  fail "without a marker the same prompt still preempts (exit 3)" "rc=$SRC err=$SERR"
fi
rm -rf "$SH" "$SCD" "$SSD"

# S3 — marker, but our STATUS is already in the transcript → the answer wins.
SC=$(setup_sup_call "$SUP_BODY
"'{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nfirst order done\nSTATUS: WORK_COMPLETE call_id='"$TNONCE"'"}]}}' true)
SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}
set +e
SOUT=$(HOME="$SH" PATH="$SSD:$PATH" \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 60 --submit-deadline 99 2>/dev/null)
SRC=$?
set -e
if [[ $SRC -eq 0 ]] && [[ "$(printf '%s' "$SOUT" | jq -r .response 2>/dev/null)" == *"first order done"* ]]; then
  pass "a superseded call whose answer already landed still returns it (exit 0)"
else
  fail "a superseded call whose answer already landed still returns it (exit 0)" "rc=$SRC out=$SOUT"
fi
rm -rf "$SH" "$SCD" "$SSD"

# The follow-up is only QUEUED: the REPL accepted it (an enqueue record) but the old
# turn is still running, so the callee may yet answer the OLD nonce.
SUP_QUEUED="$(printf '%s\n' "$SUP_BODY" | sed -n 1,2p)
"'{"type":"queue-operation","operation":"enqueue","sessionId":"sess-tcm","content":"/hotline:hotline-ringing [CALL_ID: '"$SUP_NEW_NONCE"'] [FOLLOW_UP] and one more thing"}'

# S4 — marker, follow-up still queued → no exit 8; the waiter keeps waiting on the
# old nonce (here until its small budget runs out).
SC=$(setup_sup_call "$SUP_QUEUED" true)
SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}
set +e
SERR=$(HOME="$SH" PATH="$SSD:$PATH" HOTLINE_POLL_SLEEP=0 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 8 --submit-deadline 99 2>&1 >/dev/null)
SRC=$?
set -e
if [[ $SRC -ne 8 ]] && ! printf '%s' "$SERR" | grep -q "Superseded"; then
  pass "a follow-up still queued behind the old turn does not supersede it"
else
  fail "a follow-up still queued behind the old turn does not supersede it" "rc=$SRC err=$SERR"
fi
rm -rf "$SH" "$SCD" "$SSD"

# S5 — same, and the old turn then finishes under the OLD nonce while the waiter is
# polling → that answer resolves the call (0, and 4/7 for the other endings).
for sup_end in "WORK_COMPLETE:0" "AWAITING_REVIEW:4" "BLOCKED:7"; do
  sup_status=${sup_end%%:*}; sup_rc=${sup_end#*:}
  SC=$(setup_sup_call "$SUP_QUEUED" true)
  SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}; SLOG=${r#*|}
  STP=$(transcript_path_in "$SH")
  set +e
  HOME="$SH" PATH="$SSD:$PATH" HOTLINE_POLL_SLEEP=0.1 \
    bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 600 --submit-deadline 99 \
    >"$SCD/t-out" 2>"$SCD/t-err" &
  swp=$!
  # Append only once the waiter is polling: its first cmux call (the event-stream
  # probe, made once the queued follow-up reads as submitted) comes from inside the
  # poll loop. Bounded, so a waiter that never gets there fails the case below
  # instead of hanging it.
  for _ in $(seq 1 100); do [[ -s "$SLOG" ]] && break; sleep 0.05; done
  printf '%s\n' '{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$TNONCE"'\nold order answered\nSTATUS: '"$sup_status"' call_id='"$TNONCE"'"}]}}' >> "$STP"
  wait "$swp"; SRC=$?
  set -e
  if [[ $SRC -eq $sup_rc ]] && [[ "$(jq -r .response "$SCD/t-out" 2>/dev/null)" == *"old order answered"* ]]; then
    pass "an old-nonce $sup_status after a queued follow-up still resolves (exit $sup_rc)"
  else
    fail "an old-nonce $sup_status after a queued follow-up still resolves (exit $sup_rc)" "rc=$SRC err=$(cat "$SCD/t-err")"
  fi
  rm -rf "$SH" "$SCD" "$SSD"
done

# S6 — the follow-up was injected into the busy turn (queued_command attachment, no
# user record) and the callee has started answering it under the NEW nonce → 8.
SC=$(setup_sup_call "$SUP_QUEUED
"'{"type":"attachment","isSidechain":false,"sessionId":"sess-tcm","attachment":{"type":"queued_command","prompt":"/hotline:hotline-ringing [CALL_ID: '"$SUP_NEW_NONCE"'] [FOLLOW_UP] and one more thing"}}
{"type":"assistant","isSidechain":false,"sessionId":"sess-tcm","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$SUP_NEW_NONCE"'\non it"}]}}' true)
SH=${SC%%|*}; r=${SC#*|}; SCD=${r%%|*}; r=${r#*|}; SSD=${r%%|*}
set +e
SERR=$(HOME="$SH" PATH="$SSD:$PATH" HOTLINE_PREEMPT_GRACE=4000 \
  bash "$DIAL_SCRIPTS/wait-for-response.sh" "$SCD" --timeout 6000 --submit-deadline 99 2>&1 >/dev/null)
SRC=$?
set -e
if [[ $SRC -eq 8 ]]; then
  pass "an injected follow-up the callee is answering under its own nonce supersedes (exit 8)"
else
  fail "an injected follow-up the callee is answering under its own nonce supersedes (exit 8)" "rc=$SRC err=$SERR"
fi
rm -rf "$SH" "$SCD" "$SSD"

# S7/S8 — screen-scrape path (no transcript): the screen must show the callee
# answering under the NEW nonce before 8; a queued follow-up drawn on screen is not it.
sup_screen_case() {  # $1 = name  $2 = screen text  $3 = expect 8 (true/false)
  local dc h cd sd rc err
  dc=$(setup_discrim_call "" "$2" true)
  h=${dc%%|*}; r=${dc#*|}; cd=${r%%|*}; sd=${r#*|}
  rm -f "$cd/cwd.txt"
  jq -n --arg d "$TMP_ROOT/hotline-call-NEWDIR" --arg id "$SUP_NEW_NONCE" \
    '{call_dir:$d, call_id:$id}' > "$cd/superseded_by.json"
  set +e
  err=$(HOME="$h" PATH="$sd:$PATH" HOTLINE_POLL_SLEEP=0 \
    bash "$DIAL_SCRIPTS/wait-for-response.sh" "$cd" --timeout 8 2>&1 >/dev/null)
  rc=$?
  set -e
  if { [[ "$3" == true ]] && [[ $rc -eq 8 ]]; } || { [[ "$3" == false ]] && [[ $rc -ne 8 ]]; }; then
    pass "$1"
  else
    fail "$1" "rc=$rc err=$err"
  fi
  rm -rf "$h" "$cd" "$sd"
}
sup_screen_case "screen: a follow-up still queued does not supersede" \
"STATUS: WORK_IN_PROGRESS call_id=$TNONCE
working
> /hotline:hotline-ringing [CALL_ID: $SUP_NEW_NONCE] [FOLLOW_UP] and one more thing" false
sup_screen_case "screen: the callee answering under the new nonce supersedes (exit 8)" \
"STATUS: WORK_IN_PROGRESS call_id=$TNONCE
working
STATUS: WORK_IN_PROGRESS call_id=$SUP_NEW_NONCE
on it" true

# ---- summary ---------------------------------------------------------------

echo ""
echo "Result: $PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  echo ""
  echo "Failed cases:"
  for c in "${FAILED_CASES[@]}"; do echo "  - $c"; done
  exit 1
fi
exit 0
