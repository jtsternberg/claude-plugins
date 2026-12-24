#!/usr/bin/env bash
# =============================================================================
# herdr: a callee whose turn has ENDED off-protocol is not waited out for the full
# HOTLINE_STALL_SECONDS (600s).
#
# Seen live (overseer, 2026-12-23): a GLM callee finished its follow-up on
# `STATUS: done call_id=<nonce>`. The lowercase word was not read as a STATUS at
# all, herdr settled the agent idle, and the boss slept 30 minutes. Two rules:
#   - a STATUS line in any case on our nonce that ends the turn is class unknown
#     (exit 9), delivered at once;
#   - a turn that ended with no STATUS for us (end_turn, nothing after it), settled
#     idle/done, with no WORK_IN_PROGRESS in the ending message and no background
#     task or self-scheduled wake of its own, stalls (exit 6) after the shorter
#     HOTLINE_ENDED_STALL_SECONDS (default 120) instead of HOTLINE_STALL_SECONDS.
#
# No real sleeps: HOTLINE_POLL_SLEEP=0 and the windows run on the waiter's tick
# accounting, as in the bgtask shard. The one case that runs on the 120s default
# costs ~60 loop iterations (~10s wall): it is the only check that the default,
# not an override, ends the live case inside two minutes.
# =============================================================================
set -u
# shellcheck source=lib/herdr-transport-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/herdr-transport-harness.sh"

echo ""
echo "A turn that ended off-protocol ends the wait early:"

ended() {  # <text> → an end_turn assistant row
  jq -nc --arg t "$1" '{type:"assistant",isSidechain:false,sessionId:"herdr-sess",message:{id:"m-end",stop_reason:"end_turn",content:[{type:"text",text:$t}]}}'
}
started() {  # <nonce> → our prompt and an opening WIP row that went on to a tool call
  printf '{"type":"user","isSidechain":false,"sessionId":"herdr-sess","message":{"content":"[CALL_ID: %s] do the thing"}}\n' "$1"
  jq -nc --arg t "STATUS: WORK_IN_PROGRESS call_id=$1" '{type:"assistant",isSidechain:false,sessionId:"herdr-sess",message:{id:"m-wip",stop_reason:"tool_use",content:[{type:"text",text:$t},{type:"tool_use",id:"tu-r",name:"Read",input:{}}]}}'
  printf '{"type":"user","isSidechain":false,"sessionId":"herdr-sess","message":{"content":[{"type":"tool_result","tool_use_id":"tu-r","content":"ok"}]}}\n'
}
bash_launch() {  # <id>
  printf '{"type":"assistant","isSidechain":false,"message":{"id":"m-bg","stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu-%s","name":"Bash","input":{"command":"sleep 9999","run_in_background":true}}]}}\n' "$1"
  printf '{"type":"user","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"tu-%s","content":"Command running in background with ID: %s."}]},"toolUseResult":{"backgroundTaskId":"%s"}}\n' "$1" "$1" "$1"
}
wakeup() {
  printf '{"type":"assistant","isSidechain":false,"message":{"id":"m-wk","stop_reason":"tool_use","content":[{"type":"tool_use","id":"tu-wk","name":"ScheduleWakeup","input":{"delaySeconds":1200}}]}}\n'
  printf '{"type":"user","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"tu-wk","content":"scheduled"}]}}\n'
}

# run_case <nonce> <rows-file> <timeout> [env...]  → sets rc, cd_path
run_case() {
  local nonce="$1" rows="$2" tmo="$3"; shift 3
  t=$(new_env)
  cd_path="$t/call"
  stage_herdr_dir "$cd_path" "hotline-te-$nonce" "herdr-sess" "$nonce" "$t/target"
  local tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
  mkdir -p "$(dirname "$tf")"
  cp "$rows" "$tf"
  env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0 \
      "$@" bash "$WAIT_RESPONSE" "$cd_path" --timeout "$tmo" >"$t/out.txt" 2>"$t/err.txt"
  rc=$?
}
err() { cat "$cd_path/error.txt" 2>/dev/null; }
quiet_secs() { grep -oE 'unchanged transcript for [0-9]+s' <<<"$(err)" | grep -oE '[0-9]+'; }

R=$(mktemp -d "$ROOT/rows-XXXXXX")

# --- The live case: a lowercase STATUS word on our nonce ---------------------
N=7e0000000000000a
{ started $N; ended "fixed the follow-up
STATUS: done call_id=$N"; } > "$R/lower"
run_case $N "$R/lower" 1800
[[ $rc -eq 9 && "$(jq -r .class "$t/out.txt")" == unknown && "$(jq -r .status "$t/out.txt")" == done \
   && "$(jq -r .response "$t/out.txt")" == "fixed the follow-up" ]]
check "'STATUS: done call_id=<nonce>' ending the turn → exit 9 at once, class unknown, last message delivered" $? \
  "rc=$rc out=$(cat "$t/out.txt") err=$(cat "$t/err.txt")"

# --- No STATUS at all: the short settle ---------------------------------------
N=7e0000000000000b
{ started $N; ended "fixed the follow-up, all tests pass"; } > "$R/prose"
run_case $N "$R/prose" 400
q=$(quiet_secs)
[[ $rc -eq 6 && -n "$q" && $q -ge 120 && $q -lt 130 ]] \
  && grep -q 'HOTLINE_ENDED_STALL_SECONDS=120' <<<"$(err)" \
  && grep -q 'no STATUS' <<<"$(err)" && grep -q 'fixed the follow-up, all tests pass' <<<"$(err)"
check "turn ended, idle, no STATUS → exit 6 after the default 120s (not 600s), error.txt quotes its last message" $? \
  "rc=$rc quiet=$q error=$(err)"

run_case 7e0000000000000b "$R/prose" 40 HOTLINE_ENDED_STALL_SECONDS=0 HOTLINE_STALL_SECONDS=20
q=$(quiet_secs)
[[ $rc -eq 6 && -n "$q" && $q -ge 20 ]] && grep -q "HOTLINE_STALL_SECONDS=20" <<<"$(err)"
check "HOTLINE_ENDED_STALL_SECONDS=0 turns the short settle off (the plain window applies)" $? "rc=$rc quiet=$q error=$(err)"

# --- Still working or waiting on its own work: never the short settle --------
N=7e0000000000000d
{ started $N; ended "STATUS: WORK_IN_PROGRESS call_id=$N
waiting for CI"; } > "$R/wip-end"
run_case $N "$R/wip-end" 16 HOTLINE_ENDED_STALL_SECONDS=6 HOTLINE_STALL_SECONDS=40
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "an ending message carrying WORK_IN_PROGRESS keeps the plain window" $? "rc=$rc error=$(err)"

N=7e0000000000000e
{ started $N; bash_launch bg1; ended "build is running in the background"; } > "$R/bg"
run_case $N "$R/bg" 16 HOTLINE_ENDED_STALL_SECONDS=6 HOTLINE_STALL_SECONDS=8 HOTLINE_BACKGROUND_STALL_SECONDS=400
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "an open background task keeps the background window" $? "rc=$rc error=$(err)"

N=7e0000000000000f
{ started $N; wakeup; ended "checking back in 20 minutes"; } > "$R/wake"
run_case $N "$R/wake" 16 HOTLINE_ENDED_STALL_SECONDS=6 HOTLINE_STALL_SECONDS=40
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a self-scheduled wake (ScheduleWakeup) keeps the plain window" $? "rc=$rc error=$(err)"

run_case 7e00000000000010 "$R/prose" 16 HOTLINE_ENDED_STALL_SECONDS=6 \
  HERDR_STUB_STATUS=working HERDR_STUB_WAIT_STATUS=working
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "herdr 'working' never takes the short settle, whatever the transcript says" $? "rc=$rc error=$(err)"

# A turn whose last row is a tool_result has not ended (the existing stall fixture).
N=7e00000000000011
started $N > "$R/mid"
run_case $N "$R/mid" 16 HOTLINE_ENDED_STALL_SECONDS=6 HOTLINE_STALL_SECONDS=40
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a turn not ended (last row a tool_result) keeps the plain window" $? "rc=$rc error=$(err)"

rm -rf "$R"
herdr_suite_finish
