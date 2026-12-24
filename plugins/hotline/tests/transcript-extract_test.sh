#!/usr/bin/env bash
# =============================================================================
# Regression tests for transcript-extract.sh — the JSONL-transcript reader that
# replaces terminal screen-scraping for hotline's cmux transport
# (claude-plugins-0pwc). Drives synthetic transcripts through the extractor and
# asserts the exit-code contract (0 done / 10 working / 11 not-submitted /
# 12 preempted / 13 awaiting review / 14 blocked) and the reconstructed response body.
# =============================================================================
set -u

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/dial/scripts/transcript-extract.sh"
PASS=0; FAIL=0; FAILED=()
pass() { PASS=$((PASS+1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); FAILED+=("$1"); echo "  ✗ $1"; [[ -n "${2:-}" ]] && echo "    $2"; }

NONCE="abc123def456"
mkf() { local f; f=$(mktemp); printf '%s\n' "$1" > "$f"; echo "$f"; }

# Reusable event snippets ------------------------------------------------------
USER_NONCE='{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":"[CALL_ID: '"$NONCE"'] please help"}}'
USER_NONCE_ARRAY='{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":[{"type":"text","text":"[CALL_ID: '"$NONCE"'] please help"}]}}'
WIP='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'"}]}}'
BODY='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"the real answer line 1\nthe real answer line 2\n\nSTATUS: DONE call_id='"$NONCE"'"}]}}'
THINKING='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"thinking","thinking":"secret reasoning that must NOT leak"}]}}'
SIDECHAIN='{"type":"assistant","isSidechain":true,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"subagent chatter that must NOT leak"}]}}'

# Case 1: not submitted (no user event carries the nonce) → exit 11 -------------
F=$(mkf '{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":"unrelated"}}')
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 11 ]] && pass "exit 11 when nonce never appears in a user event" \
  || fail "exit 11 when nonce never appears" "got exit $?"
rm -f "$F"

# Case 2: submitted, no terminal STATUS yet → exit 10 --------------------------
F=$(mkf "$USER_NONCE
$WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 10 ]] && pass "exit 10 when submitted but still working" \
  || fail "exit 10 when submitted but still working" "got exit $?"
rm -f "$F"

# Case 3: complete turn → exit 0, body reconstructed, STATUS lines stripped ----
F=$(mkf "$USER_NONCE
$WIP
$BODY")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
SID=$(printf '%s' "$OUT" | jq -r '.session_id' 2>/dev/null)
[[ $RC -eq 0 ]] && pass "exit 0 on terminal STATUS" || fail "exit 0 on terminal STATUS" "rc=$RC out=$OUT"
[[ "$RESP" == *"the real answer line 1"* && "$RESP" == *"line 2"* ]] \
  && pass "response body reconstructed" || fail "response body reconstructed" "resp=$RESP"
[[ "$RESP" != *"STATUS:"* ]] && pass "STATUS sentinel lines stripped from body" \
  || fail "STATUS sentinel lines stripped" "resp=$RESP"
[[ "$SID" == "sess-1" ]] && pass "session_id extracted" || fail "session_id extracted" "sid=$SID"
rm -f "$F"

# Case 4: thinking + sidechain must NOT leak into the body ---------------------
F=$(mkf "$USER_NONCE
$THINKING
$SIDECHAIN
$WIP
$BODY")
RESP=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null | jq -r '.response' 2>/dev/null)
[[ "$RESP" != *"secret reasoning"* ]] && pass "thinking blocks excluded" \
  || fail "thinking blocks excluded" "resp=$RESP"
[[ "$RESP" != *"subagent chatter"* ]] && pass "sidechain (subagent) turns excluded" \
  || fail "sidechain turns excluded" "resp=$RESP"
rm -f "$F"

# Case 5: array-form user content still matches the nonce ----------------------
F=$(mkf "$USER_NONCE_ARRAY
$WIP
$BODY")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 0 ]] && pass "array-form user.message.content matches nonce" \
  || fail "array-form user content matches nonce" "got exit $?"
rm -f "$F"

# Case 6: WIP reset — a false-start attempt then a fresh WIP+retry. Only the
# prose after the LAST WORK_IN_PROGRESS survives (matches the caller's documented
# "body buffer resets on every WIP" semantics).
ABORTED='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nfalse-start prose that should be discarded"}]}}'
RETRY='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nthe real answer\nSTATUS: DONE call_id='"$NONCE"'"}]}}'
F=$(mkf "$USER_NONCE
$ABORTED
$RETRY")
RESP=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null | jq -r '.response' 2>/dev/null)
[[ "$RESP" != *"false-start"* && "$RESP" == *"the real answer"* ]] \
  && pass "buffer resets at each WORK_IN_PROGRESS (only final attempt kept)" \
  || fail "buffer resets at each WORK_IN_PROGRESS" "resp=$RESP"
rm -f "$F"

# Case 7: another call's nonce in the same transcript is ignored ---------------
OTHER='{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":"[CALL_ID: ffff0000ffff0000] different call"}}'
OTHERDONE='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"other answer\nSTATUS: DONE call_id=ffff0000ffff0000"}]}}'
F=$(mkf "$OTHER
$OTHERDONE
$USER_NONCE
$WIP
$BODY")
RESP=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null | jq -r '.response' 2>/dev/null)
[[ "$RESP" == *"the real answer"* && "$RESP" != *"other answer"* ]] \
  && pass "correlates on our nonce, ignores a sibling call's turn" \
  || fail "correlates on our nonce only" "resp=$RESP"
rm -f "$F"

# ---- queued follow-ups (claude-plugins-1jpz) ---------------------------------
# A message sent into a REPL that is mid-turn is ENQUEUED, and claude then
# delivers it one of two ways. Record shapes below are copied from a live
# 2.1.221 transcript (only the prompt text and ids are substituted), because
# neither path writes a `type:"user"` record at delivery time in path (a).
#
#   (a) tool-boundary injection — the queued text is handed to the model INSIDE
#       the busy turn as an `attachment` record whose `.attachment.type` is
#       "queued_command". No user record is ever written, yet the model answers.
#   (b) turn-end flush — the queue drains after the turn ends as a genuine
#       `type:"user"` record (already covered by the cases above).
ENQUEUE='{"type":"queue-operation","operation":"enqueue","timestamp":"2026-08-04T22:14:36.125Z","sessionId":"sess-1","content":"[CALL_ID: '"$NONCE"'] please help"}'
DEQUEUE='{"type":"queue-operation","operation":"remove","timestamp":"2026-08-04T22:14:38.681Z","sessionId":"sess-1","content":"[CALL_ID: '"$NONCE"'] please help"}'
QUEUED_ATTACH='{"parentUuid":"cf341cc5-f248-4a10-abee-e89efca05220","isSidechain":false,"attachment":{"type":"queued_command","prompt":"[CALL_ID: '"$NONCE"'] please help","commandMode":"prompt","origin":{"kind":"human"},"timestamp":"2026-08-04T22:14:36.125Z"},"type":"attachment","uuid":"7b3e5d13-7ca1-4f8b-8be2-99bc9d5f5f64","timestamp":"2026-08-04T22:14:36.125Z","session_id":"sess-1","userType":"external","entrypoint":"cli","cwd":"/tmp/ws","sessionId":"sess-1","version":"2.1.221","gitBranch":"HEAD"}'

# Case 8: path (a) end to end — enqueue, mid-turn injection, answer. Never a
# user record, so this used to report exit 11 (never submitted) for a call the
# receiver had already ANSWERED.
F=$(mkf "$ENQUEUE
$DEQUEUE
$QUEUED_ATTACH
$WIP
$BODY")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
SID=$(printf '%s' "$OUT" | jq -r '.session_id' 2>/dev/null)
[[ $RC -eq 0 && "$RESP" == *"the real answer line 1"* ]] \
  && pass "queued_command injection (no user record) → exit 0 with the body" \
  || fail "queued_command injection → exit 0 with the body" "rc=$RC out=$OUT"
[[ "$SID" == "sess-1" ]] && pass "session_id read from the queued-command path" \
  || fail "session_id read from the queued-command path" "sid=$SID"
rm -f "$F"

# Case 9: enqueued but not yet delivered → submitted, still working (exit 10).
# The enqueue record lands the instant the REPL accepts the keystrokes, so it is
# proof of submit even before either delivery path resolves.
F=$(mkf "$ENQUEUE")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 10 ]] && pass "queue-operation enqueue alone → exit 10 (submitted, queued)" \
  || fail "queue-operation enqueue alone → exit 10" "got exit $?"
rm -f "$F"

# Case 10: injected mid-turn, no answer yet → exit 10.
F=$(mkf "$ENQUEUE
$QUEUED_ATTACH")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 10 ]] && pass "queued_command with no answer yet → exit 10" \
  || fail "queued_command with no answer yet → exit 10" "got exit $?"
rm -f "$F"

# Case 11: the receiver's own STATUS for our call_id is itself proof the message
# arrived — a completed answer must never be reported as never-submitted, even
# if every submit record is missing (truncated/rotated transcript).
F=$(mkf "$BODY")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
[[ $RC -eq 0 && "$RESP" == *"the real answer line 1"* ]] \
  && pass "assistant STATUS for our call_id alone → exit 0 (never 'not submitted')" \
  || fail "assistant STATUS for our call_id alone → exit 0" "rc=$RC out=$OUT"
rm -f "$F"

# Case 12: only the prose from OUR injection point onward counts. The busy turn
# that swallowed our message keeps emitting its own prose after the enqueue, and
# that prose belongs to the previous task.
PRIOR='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"prior-turn prose that must NOT leak"}]}}'
F=$(mkf "$ENQUEUE
$PRIOR
$QUEUED_ATTACH
$BODY")
RESP=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null | jq -r '.response' 2>/dev/null)
[[ "$RESP" == *"the real answer line 1"* && "$RESP" != *"prior-turn prose"* ]] \
  && pass "prose before the injection point does not leak into the body" \
  || fail "prose before the injection point does not leak" "resp=$RESP"
rm -f "$F"

# Case 13: a SIBLING call's queued command is not our submission.
OTHER_ATTACH='{"isSidechain":false,"attachment":{"type":"queued_command","prompt":"[CALL_ID: ffff0000ffff0000] different call","commandMode":"prompt","origin":{"kind":"human"}},"type":"attachment","sessionId":"sess-1"}'
F=$(mkf "$OTHER_ATTACH")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 11 ]] && pass "another call's queued_command is not our submission" \
  || fail "another call's queued_command is not our submission" "got exit $?"
rm -f "$F"

# Case 14: a sidechain (subagent) attachment is not the main REPL accepting our
# message — the same exclusion the response body already applies.
SIDE_ATTACH='{"isSidechain":true,"attachment":{"type":"queued_command","prompt":"[CALL_ID: '"$NONCE"'] please help","commandMode":"prompt"},"type":"attachment","sessionId":"sess-1"}'
F=$(mkf "$SIDE_ATTACH")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 11 ]] && pass "sidechain queued_command is not counted as submission" \
  || fail "sidechain queued_command is not counted as submission" "got exit $?"
rm -f "$F"

# Case 15: preemption still fires on the queued path — a human prompt after our
# injection means our STATUS is never coming.
F=$(mkf "$ENQUEUE
$QUEUED_ATTACH
{\"type\":\"assistant\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"on it\"}]}}
{\"type\":\"user\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":\"forget that, do the PSR4 migration\"}}")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null); RC=$?
[[ $RC -eq 12 && "$OUT" == *"PSR4"* ]] \
  && pass "preemption still detected after a queued-command injection" \
  || fail "preemption still detected after a queued-command injection" "rc=$RC out=$OUT"
rm -f "$F"

# Case 16: tool_result user records inside the swallowing turn are not preemption
# (path (a) injects at a tool boundary, so these always surround our record).
F=$(mkf "$ENQUEUE
{\"type\":\"user\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t0\",\"content\":\"file1\"}]}}
$QUEUED_ATTACH
$WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 10 ]] && pass "tool_result records around the injection are not preemption" \
  || fail "tool_result records around the injection are not preemption" "got exit $?"
rm -f "$F"

# Case 17: Claude's local-command wrappers can be type:"user" without isMeta.
# They report client-side command output and must not look like a human handed
# the receiver another task. This is the exact shape that caused a live caller
# to exit 3 while the receiver continued and answered normally.
F=$(mkf "$USER_NONCE
$WIP
{\"type\":\"user\",\"sessionId\":\"sess-1\",\"message\":{\"content\":\"<local-command-stderr>Error: dynamic skill command failed</local-command-stderr>\"}}
{\"type\":\"user\",\"sessionId\":\"sess-1\",\"message\":{\"content\":\"<local-command-caveat>Caveat: generated while running a local command</local-command-caveat>\"}}")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1
[[ $? -eq 10 ]] && pass "local-command wrapper records are not preemption" \
  || fail "local-command wrapper records are not preemption" "got exit $?"
rm -f "$F"

# ---- AWAITING_REVIEW (claude-plugins-n4vy) -----------------------------------
# A multi-step work order with review checkpoints has a state the protocol had no
# word for: THIS STEP's reply is complete and the callee is now idle waiting for
# the caller's review, while the work order itself is NOT finished. The only
# honest thing a callee could emit was WORK_IN_PROGRESS, which means "keep
# polling" — so the caller's waiter blocked past its tool timeout with the
# finished report already sitting in the transcript. AWAITING_REVIEW resolves the
# wait like a terminal status, but on exit 13 and with `awaiting_review: true` in
# the payload, so the caller knows the session is still live and owes a follow-up.
AWAIT='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"step 1 report line 1\nstep 1 report line 2\n\nSTATUS: AWAITING_REVIEW call_id='"$NONCE"'"}]}}'

# Case 18: AWAITING_REVIEW resolves the extract with its own exit code + marker.
F=$(mkf "$USER_NONCE
$AWAIT")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
AWFLAG=$(printf '%s' "$OUT" | jq -r '.awaiting_review // false' 2>/dev/null)
[[ $RC -eq 13 ]] && pass "exit 13 on STATUS: AWAITING_REVIEW" \
  || fail "exit 13 on STATUS: AWAITING_REVIEW" "rc=$RC out=$OUT"
[[ "$RESP" == *"step 1 report line 1"* && "$RESP" == *"line 2"* ]] \
  && pass "AWAITING_REVIEW body reconstructed like a terminal status" \
  || fail "AWAITING_REVIEW body reconstructed" "resp=$RESP"
[[ "$RESP" != *"STATUS:"* ]] && pass "AWAITING_REVIEW sentinel stripped from body" \
  || fail "AWAITING_REVIEW sentinel stripped" "resp=$RESP"
[[ "$AWFLAG" == "true" ]] && pass "awaiting_review:true marks the payload" \
  || fail "awaiting_review:true marks the payload" "out=$OUT"
rm -f "$F"

# Case 19: WORK_IN_PROGRESS then AWAITING_REVIEW — the checkpoint shape from the
# live incident. Resolves, and only the prose after the last WIP counts.
F=$(mkf "$USER_NONCE
$WIP
$AWAIT")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
[[ $RC -eq 13 && "$RESP" == *"step 1 report line 1"* ]] \
  && pass "WORK_IN_PROGRESS then AWAITING_REVIEW resolves (exit 13)" \
  || fail "WORK_IN_PROGRESS then AWAITING_REVIEW resolves" "rc=$RC out=$OUT"
rm -f "$F"

# Case 20: WORK_IN_PROGRESS semantics are UNCHANGED — still "keep polling".
F=$(mkf "$USER_NONCE
$WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "WORK_IN_PROGRESS alone still exits 10 (keep polling)" \
  || fail "WORK_IN_PROGRESS alone still exits 10" "got exit $RC"
rm -f "$F"

# Case 21: the existing statuses stay byte-compatible — no marker field appears.
F=$(mkf "$USER_NONCE
$WIP
$BODY")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null); RC=$?
if [[ $RC -eq 0 ]] && ! printf '%s' "$OUT" | jq -e 'has("awaiting_review")' >/dev/null 2>&1; then
  pass "DONE payload unchanged (no awaiting_review key)"
else
  fail "DONE payload unchanged (no awaiting_review key)" "rc=$RC out=$OUT"
fi
rm -f "$F"

# Case 22: a sibling call's AWAITING_REVIEW must not resolve our wait.
OTHER_AWAIT='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"other step report\nSTATUS: AWAITING_REVIEW call_id=ffff0000ffff0000"}]}}'
F=$(mkf "$USER_NONCE
$OTHER_AWAIT")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a sibling call's AWAITING_REVIEW does not resolve ours" \
  || fail "a sibling call's AWAITING_REVIEW does not resolve ours" "got exit $RC"
rm -f "$F"

# ---- mid-call redirect vs. genuine reassignment (claude-plugins-mrpi) --------
# A human who interrupts the callee to STEER the same work order produces exactly
# the preemption signal — an `[Request interrupted by user]` user record plus a
# correction prompt — while the callee folds the correction into OUR order and
# goes on to emit STATUS for OUR nonce. Reporting preemption there is wrong: the
# answer is coming. So a STATUS for our call_id from ANY assistant record AFTER
# the preempting prompt (WORK_IN_PROGRESS included) neutralizes preemption.
# Record shapes copied from the live 2026-08-18 incident (call_id a7d57642a858b188).
INTERRUPT='{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}'
REDIRECT='{"type":"user","isSidechain":false,"sessionId":"sess-1","message":{"content":"phrase those affirmatively instead"}}'
POST_WIP='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nrewriting per the correction"}]}}'
POST_DONE='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nthe redirected answer\nSTATUS: WORK_COMPLETE call_id='"$NONCE"'"}]}}'

# Case 23: interrupt + redirect, then a non-terminal STATUS for OUR nonce → the
# callee is demonstrably still working our order. Exit 10 (keep waiting), not 12.
F=$(mkf "$USER_NONCE
$WIP
$INTERRUPT
$REDIRECT
$POST_WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "post-preempt WORK_IN_PROGRESS for our nonce → exit 10, not 12" \
  || fail "post-preempt WORK_IN_PROGRESS for our nonce → exit 10" "got exit $RC"
rm -f "$F"

# Case 24: same shape, but the callee finishes after the redirect → exit 0, and
# the WORK_IN_PROGRESS reset still keeps only the final attempt's prose.
FIRST_PASS='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nfirst-pass prose that should be discarded"}]}}'
F=$(mkf "$USER_NONCE
$FIRST_PASS
$INTERRUPT
$REDIRECT
$POST_DONE")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
[[ $RC -eq 0 ]] && pass "terminal STATUS after a mid-call redirect → exit 0" \
  || fail "terminal STATUS after a mid-call redirect → exit 0" "rc=$RC out=$OUT"
[[ "$RESP" == *"the redirected answer"* && "$RESP" != *"first-pass prose"* ]] \
  && pass "redirected body extracted from the final attempt (WIP reset unchanged)" \
  || fail "redirected body extracted from the final attempt" "resp=$RESP"
rm -f "$F"

# Case 25: a GENUINE reassignment — a human prompt after our turn with NO later
# STATUS for our nonce — must still exit 12 with the prompt on stdout.
F=$(mkf "$USER_NONCE
$WIP
$INTERRUPT
{\"type\":\"user\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":\"forget that, do the PSR4 migration\"}}
{\"type\":\"assistant\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"starting the PSR4 migration\"}]}}")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null); RC=$?
[[ $RC -eq 12 ]] && pass "genuine reassignment (no later our-nonce STATUS) still exits 12" \
  || fail "genuine reassignment still exits 12" "rc=$RC out=$OUT"
[[ "$OUT" == *"interrupted by user"* || "$OUT" == *"PSR4"* ]] \
  && pass "the preempting prompt is still reported on stdout" \
  || fail "the preempting prompt is still reported on stdout" "out=$OUT"
rm -f "$F"

# Case 26: a SIBLING call's STATUS after the preempting prompt is not evidence we
# are still live — that is exactly the reassignment case.
F=$(mkf "$USER_NONCE
$WIP
$REDIRECT
{\"type\":\"assistant\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"STATUS: WORK_IN_PROGRESS call_id=ffff0000ffff0000\"}]}}")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 12 ]] && pass "a sibling call's post-preempt STATUS does not clear preemption" \
  || fail "a sibling call's post-preempt STATUS does not clear preemption" "got exit $RC"
rm -f "$F"

# Case 27: a STATUS for our nonce BEFORE the preempting prompt proves nothing
# about after it — order matters, so this stays preemption.
F=$(mkf "$USER_NONCE
$WIP
$REDIRECT")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 12 ]] && pass "our-nonce STATUS only counts when it comes AFTER the preempt" \
  || fail "our-nonce STATUS only counts when it comes AFTER the preempt" "got exit $RC"
rm -f "$F"

# Case 28: re-ack then a REAL reassignment. The preemption question is asked about
# the LATEST human prompt, not the first: if the first prompt anchored the scan, the
# re-ack that answered the redirect would sit "after" it forever and absolve every
# prompt that followed — the extractor would report 10 for good and the waiter would
# die of a generic timeout instead of naming the task that actually stole the session.
F=$(mkf "$USER_NONCE
$WIP
$INTERRUPT
$REDIRECT
$POST_WIP
{\"type\":\"user\",\"isSidechain\":false,\"sessionId\":\"sess-1\",\"message\":{\"content\":\"stop, go do the PSR4 migration instead\"}}")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>/dev/null); RC=$?
[[ $RC -eq 12 ]] && pass "a reassignment AFTER a re-ack still exits 12" \
  || fail "a reassignment AFTER a re-ack still exits 12" "rc=$RC out=$OUT"
[[ "$OUT" == *"PSR4 migration"* ]] \
  && pass "the reported prompt is the LATEST one, not the redirect it superseded" \
  || fail "the reported prompt is the LATEST one" "out=$OUT"
rm -f "$F"

# ---- BLOCKED: the callee ended its turn on a question ------------------------
# A callee whose work order defines `STATUS: BLOCKED` ends its turn on it when it
# needs an answer. It is resolving only as the LAST STATUS for our nonce: a BLOCKED
# the callee later worked past (more prose, then a terminal) is superseded.
BLOCKED_REC='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nWhich schema should the migration target?\n\nSTATUS: BLOCKED call_id='"$NONCE"'"}]}}'

# Case 29: a turn ending on BLOCKED resolves on exit 14 with the question as the body.
F=$(mkf "$USER_NONCE
$WIP
$BLOCKED_REC")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
BFLAG=$(printf '%s' "$OUT" | jq -r '.blocked // false' 2>/dev/null)
[[ $RC -eq 14 ]] && pass "exit 14 when the turn ends on STATUS: BLOCKED" \
  || fail "exit 14 when the turn ends on STATUS: BLOCKED" "rc=$RC out=$OUT"
[[ "$RESP" == "Which schema should the migration target?" ]] \
  && pass "BLOCKED body is the callee's question, sentinels stripped" \
  || fail "BLOCKED body is the callee's question" "resp=$RESP"
[[ "$BFLAG" == "true" ]] && pass "blocked:true marks the payload" \
  || fail "blocked:true marks the payload" "out=$OUT"
rm -f "$F"

# Case 30: BLOCKED, then more work, then WORK_COMPLETE → the terminal wins, exit 0,
# and the superseded BLOCKED neither marks the payload nor leaks into the body.
LATER_DONE='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nfound the answer in the docs, migrated\nSTATUS: WORK_COMPLETE call_id='"$NONCE"'"}]}}'
F=$(mkf "$USER_NONCE
$BLOCKED_REC
$LATER_DONE")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
RESP=$(printf '%s' "$OUT" | jq -r '.response' 2>/dev/null)
if [[ $RC -eq 0 ]] && ! printf '%s' "$OUT" | jq -e 'has("blocked")' >/dev/null 2>&1; then
  pass "BLOCKED then WORK_COMPLETE → exit 0, no blocked key"
else
  fail "BLOCKED then WORK_COMPLETE → exit 0, no blocked key" "rc=$RC out=$OUT"
fi
[[ "$RESP" == "found the answer in the docs, migrated" ]] \
  && pass "the terminal's body excludes the superseded BLOCKED" \
  || fail "the terminal's body excludes the superseded BLOCKED" "resp=$RESP"
rm -f "$F"

# Case 31: BLOCKED followed by a WORK_IN_PROGRESS → the callee picked the work back
# up mid-turn, so the wait keeps polling.
F=$(mkf "$USER_NONCE
$BLOCKED_REC
$WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "BLOCKED then WORK_IN_PROGRESS → exit 10 (keep polling)" \
  || fail "BLOCKED then WORK_IN_PROGRESS → exit 10" "got exit $RC"
rm -f "$F"

# Case 32: a sibling call's BLOCKED must not resolve ours.
OTHER_BLOCKED='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"other question\nSTATUS: BLOCKED call_id=ffff0000ffff0000"}]}}'
F=$(mkf "$USER_NONCE
$WIP
$OTHER_BLOCKED")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a sibling call's BLOCKED does not resolve ours" \
  || fail "a sibling call's BLOCKED does not resolve ours" "got exit $RC"
rm -f "$F"

# Case 33: a terminal that comes FIRST still wins over a later BLOCKED.
F=$(mkf "$USER_NONCE
$BODY
$BLOCKED_REC")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 0 ]] && pass "an earlier DONE wins over a later BLOCKED" \
  || fail "an earlier DONE wins over a later BLOCKED" "got exit $RC"
rm -f "$F"

# Case 33b: STATUS words beyond the built-ins come from the call's declared map
# (status_classes.txt, the optional third argument), and any STATUS line may carry
# free text between the word and call_id. The text rides in the payload as
# "detail"; a non-built-in word adds "status". A bare built-in payload is unchanged.
SC="$(mktemp -d)/status_classes.txt"
printf 'NEEDS_OVERSEER=blocked\nSHIPPED=done\nPARKED=awaiting_review\n' > "$SC"
arec() {  # <text> → an end_turn assistant record (text may use \n)
  jq -nc --arg t "$1" '{type:"assistant",isSidechain:false,sessionId:"sess-1",message:{stop_reason:"end_turn",content:[{type:"text",text:$t}]}}'
}
NO_REC=$(arec "STATUS: WORK_IN_PROGRESS call_id=$NONCE
PR 12 is green but touches billing.
STATUS: NEEDS_OVERSEER merge PR 12 or hold? call_id=$NONCE")
F=$(mkf "$USER_NONCE
$NO_REC")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" "$SC" 2>&1); RC=$?
[[ $RC -eq 14 && "$(jq -r '.blocked' <<<"$OUT")" == "true" && "$(jq -r '.status' <<<"$OUT")" == "NEEDS_OVERSEER" ]] \
  && pass "a declared blocked word with free text → exit 14, blocked:true, status named" \
  || fail "a declared blocked word with free text → exit 14" "rc=$RC out=$OUT"
[[ "$(jq -r '.detail' <<<"$OUT")" == "merge PR 12 or hold?" && "$(jq -r '.response' <<<"$OUT")" == "PR 12 is green but touches billing." ]] \
  && pass "the free text rides as detail; the sentinel is dropped from the body" \
  || fail "the free text rides as detail" "out=$OUT"
# Undeclared, the same ending is class unknown: it still ends the wait, on its own
# exit, so a convention the caller never declared wakes it instead of hiding.
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
[[ $RC -eq 15 && "$(jq -r '.class' <<<"$OUT")" == "unknown" && "$(jq -r '.status' <<<"$OUT")" == "NEEDS_OVERSEER" \
   && "$(jq -r '.detail' <<<"$OUT")" == "merge PR 12 or hold?" && "$(jq -r '.response' <<<"$OUT")" == "PR 12 is green but touches billing." ]] \
  && pass "an undeclared word ending the turn → exit 15, class unknown, word, detail and body" \
  || fail "an undeclared word ending the turn → exit 15" "rc=$RC out=$OUT"
! jq -e 'has("blocked")' <<<"$OUT" >/dev/null 2>&1 \
  && pass "an unknown ending is not marked blocked" || fail "an unknown ending is not marked blocked" "out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$NO_REC
$WIP")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "an unknown word the callee worked past → exit 10" || fail "an unknown word worked past → exit 10" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(jq -nc --arg t "STATUS: WORK_IN_PROGRESS call_id=$NONCE
q?
STATUS: NEEDS_OVERSEER ok? call_id=$NONCE" '{type:"assistant",isSidechain:false,sessionId:"sess-1",message:{id:"m1",stop_reason:"tool_use",content:[{type:"text",text:$t},{type:"tool_use",id:"t",name:"Read",input:{}}]}}')")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "an unknown word mid-turn (tool_use) → exit 10" || fail "an unknown word mid-turn → exit 10" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$BODY
$NO_REC")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 0 ]] && pass "an earlier DONE wins over a later unknown word" || fail "an earlier DONE wins over a later unknown word" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "q?
STATUS: BLOCKED which schema? call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
[[ $RC -eq 14 && "$(jq -r '.detail' <<<"$OUT")" == "which schema?" ]] && ! jq -e 'has("status")' <<<"$OUT" >/dev/null \
  && pass "a built-in BLOCKED with free text carries detail and no status key" \
  || fail "a built-in BLOCKED with free text carries detail" "rc=$RC out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "STATUS: WORK_IN_PROGRESS call_id=$NONCE
merged
STATUS: DONE all green call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
[[ $RC -eq 0 && "$(jq -r '.detail' <<<"$OUT")" == "all green" && "$(jq -r '.response' <<<"$OUT")" == "merged" ]] \
  && pass "a terminal with free text resolves (exit 0) with its detail" \
  || fail "a terminal with free text resolves with its detail" "rc=$RC out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "shipped it
STATUS: SHIPPED call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" "$SC" 2>&1); RC=$?
[[ $RC -eq 0 && "$(jq -r '.status' <<<"$OUT")" == "SHIPPED" && "$(jq -r '.response' <<<"$OUT")" == "shipped it" ]] \
  && pass "a declared done word resolves exit 0, naming its status" \
  || fail "a declared done word resolves exit 0" "rc=$RC out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "step 1 done
STATUS: PARKED call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" "$SC" 2>&1); RC=$?
[[ $RC -eq 13 && "$(jq -r '.awaiting_review' <<<"$OUT")" == "true" ]] \
  && pass "a declared awaiting_review word resolves exit 13" \
  || fail "a declared awaiting_review word resolves exit 13" "rc=$RC out=$OUT"
rm -f "$F"
printf 'BLOCKED=done\n' > "$SC.re"
F=$(mkf "$USER_NONCE
$BLOCKED_REC")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" "$SC.re" 2>&1); RC=$?
[[ $RC -eq 0 ]] && pass "a call map can reclass a built-in (BLOCKED=done → exit 0)" \
  || fail "a call map can reclass a built-in" "rc=$RC out=$OUT"
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1)
jq -e 'keys == ["blocked","response","session_id"]' <<<"$OUT" >/dev/null 2>&1 \
  && pass "a plain BLOCKED payload keeps its exact keys" || fail "a plain BLOCKED payload keeps its exact keys" "out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$NO_REC
$WIP")
bash "$SCRIPT" "$F" "$NONCE" "$SC" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a declared blocked word the callee worked past → exit 10" || fail "a declared blocked word worked past → exit 10" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$WIP
$(arec "STATUS: NEEDS_OVERSEER ok? call_id=ffff0000ffff0000")")
bash "$SCRIPT" "$F" "$NONCE" "$SC" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a sibling call's declared blocked word does not resolve ours" || fail "a sibling call's blocked word does not resolve ours" "rc=$RC"
rm -f "$F"
F=$(mkf "$NO_REC")
bash "$SCRIPT" "$F" "$NONCE" "$SC" >/dev/null 2>&1; RC=$?
[[ $RC -eq 14 ]] && pass "a STATUS line with free text counts as submit evidence" || fail "a STATUS line with free text counts as submit evidence" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "the docs say: STATUS: DONE call_id=$NONCE")")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a STATUS mid-line is still not a sentinel" || fail "a STATUS mid-line is still not a sentinel" "rc=$RC"
rm -f "$F"
rm -rf "$(dirname "$SC")"

# Case 34: BLOCKED mid-turn must not resolve. The callee wrote the BLOCKED line,
# then kept going in the same message (a tool call): the record's stop_reason is
# tool_use and the turn is not over, so a poll landing here keeps waiting.
MIDTURN_BLOCKED='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"id":"msg_mid","stop_reason":"tool_use","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nWhich schema?\nSTATUS: BLOCKED call_id='"$NONCE"'\nActually let me check the docs."},{"type":"tool_use","id":"tu1","name":"Read","input":{}}]}}'
F=$(mkf "$USER_NONCE
$MIDTURN_BLOCKED")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "BLOCKED on a tool_use record → exit 10 (turn not over)" \
  || fail "BLOCKED on a tool_use record → exit 10 (turn not over)" "got exit $RC"
rm -f "$F"

# Case 35: BLOCKED on an end_turn record that is followed by another assistant
# record → not the turn's last word, keep waiting.
F=$(mkf "$USER_NONCE
$BLOCKED_REC
$THINKING")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "BLOCKED followed by a later assistant record → exit 10" \
  || fail "BLOCKED followed by a later assistant record → exit 10" "got exit $RC"
rm -f "$F"

# Case 36: claude writes one record per content block, each carrying the message's
# stop_reason. A final message of [text with BLOCKED, then a trailing text block]
# ends the turn on that message, so BLOCKED in an earlier block of it still counts.
SPLIT_A='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"id":"msg_fin","stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nWhich schema?\nSTATUS: BLOCKED call_id='"$NONCE"'"}]}}'
SPLIT_B='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"id":"msg_fin","stop_reason":"end_turn","content":[{"type":"text","text":""}]}}'
F=$(mkf "$USER_NONCE
$SPLIT_A
$SPLIT_B")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 14 ]] && pass "BLOCKED in an earlier block of the final end_turn message → exit 14" \
  || fail "BLOCKED in an earlier block of the final end_turn message → exit 14" "got exit $RC"
rm -f "$F"

# Case 37: a STATUS line that does not start the line is quoted, not emitted —
# real transcripts carry every sentinel at column 0. A blockquote or an indented
# (code-block) DONE for our nonce must not resolve the call.
QUOTED='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nthe old reply said:\n> STATUS: DONE call_id='"$NONCE"'\n    STATUS: WORK_COMPLETE call_id='"$NONCE"'"}]}}'
F=$(mkf "$USER_NONCE
$QUOTED")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "quoted / indented STATUS lines do not resolve (exit 10)" \
  || fail "quoted / indented STATUS lines do not resolve (exit 10)" "got exit $RC"
rm -f "$F"

# Case 38: same for BLOCKED — a quoted BLOCKED at the end of the turn is not ours.
QUOTED_BLK='{"type":"assistant","isSidechain":false,"sessionId":"sess-1","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id='"$NONCE"'\nthe docs show:\n> STATUS: BLOCKED call_id='"$NONCE"'"}]}}'
F=$(mkf "$USER_NONCE
$QUOTED_BLK")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a quoted BLOCKED does not resolve (exit 10)" \
  || fail "a quoted BLOCKED does not resolve (exit 10)" "got exit $RC"
rm -f "$F"

# Case 39: a STATUS word in any case ending the turn on our nonce is an unknown
# ending (exit 15), never a silent "still working". Seen live: a GLM callee ended
# on `STATUS: done call_id=<nonce>` and the herdr wait sat out the stall window.
F=$(mkf "$USER_NONCE
$(arec "STATUS: WORK_IN_PROGRESS call_id=$NONCE
fixed the bug
STATUS: done call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
[[ $RC -eq 15 && "$(jq -r '.class' <<<"$OUT")" == "unknown" && "$(jq -r '.status' <<<"$OUT")" == "done" \
   && "$(jq -r '.response' <<<"$OUT")" == "fixed the bug" ]] \
  && pass "a lowercase 'STATUS: done call_id=' ending the turn → exit 15, class unknown, raw word, body" \
  || fail "a lowercase 'STATUS: done call_id=' ending the turn → exit 15" "rc=$RC out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "all merged
STATUS: Shipped PR 12 call_id=$NONCE")")
OUT=$(bash "$SCRIPT" "$F" "$NONCE" 2>&1); RC=$?
[[ $RC -eq 15 && "$(jq -r '.status' <<<"$OUT")" == "Shipped" && "$(jq -r '.detail' <<<"$OUT")" == "PR 12" ]] \
  && pass "a mixed-case word with free text → exit 15 with word and detail" \
  || fail "a mixed-case word with free text → exit 15" "rc=$RC out=$OUT"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "still building
STATUS: work_in_progress call_id=$NONCE")")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a lowercase work_in_progress is not an ending (exit 10)" \
  || fail "a lowercase work_in_progress is not an ending" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(arec "fixed it
STATUS: done")")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a lowercase word with no call_id is prose (exit 10)" \
  || fail "a lowercase word with no call_id is prose" "rc=$RC"
rm -f "$F"
F=$(mkf "$USER_NONCE
$(jq -nc --arg t "STATUS: done call_id=$NONCE" '{type:"assistant",isSidechain:false,sessionId:"sess-1",message:{id:"m1",stop_reason:"tool_use",content:[{type:"text",text:$t},{type:"tool_use",id:"t",name:"Read",input:{}}]}}')")
bash "$SCRIPT" "$F" "$NONCE" >/dev/null 2>&1; RC=$?
[[ $RC -eq 10 ]] && pass "a lowercase word mid-turn (tool_use) → exit 10" \
  || fail "a lowercase word mid-turn → exit 10" "rc=$RC"
rm -f "$F"

echo ""
echo "transcript-extract: $PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then printf '  - %s\n' "${FAILED[@]}"; exit 1; fi
exit 0
