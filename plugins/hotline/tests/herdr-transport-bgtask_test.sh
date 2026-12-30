#!/usr/bin/env bash
# =============================================================================
# herdr quiet-window stall vs. the callee's own background work.
#
# A callee that ended its turn to wait on a background Bash / Monitor / async
# Agent sits `idle` with a flat transcript — indistinguishable, by the quiet
# window alone, from a dead turn. The waiter reads the transcript for a
# background task launched after our prompt that has neither a terminal
# <task-notification> nor a TaskStop, and keeps waiting until the separate
# HOTLINE_BACKGROUND_STALL_SECONDS budget runs out. Fixtures use the shapes real
# Claude Code transcripts carry (launch: toolUseResult.backgroundTaskId /
# taskId+timeoutMs / agentId+isAsync; notice: a user row whose string content is
# a <task-notification> with <task-id> and <status>).
#
# No real sleeps: HOTLINE_POLL_SLEEP=0, and the budgets run on the waiter's tick
# accounting (same seam as the HOTLINE_STALL_SECONDS cases in the delivery shard).
# =============================================================================
set -u
# shellcheck source=lib/herdr-transport-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/herdr-transport-harness.sh"

echo ""
echo "Quiet-window stall and the callee's own background tasks:"

API_ERR_ROW='{"type":"assistant","isSidechain":false,"isApiErrorMessage":true,"error":"server_error","message":{"model":"<synthetic>","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error: Connection lost mid-response. The response above may be incomplete."}]}}'

# Row builders. ids are plain tokens; the shapes mirror real rows.
bash_launch() {  # <id>
  printf '{"type":"assistant","isSidechain":false,"message":{"content":[{"type":"tool_use","id":"tu-%s","name":"Bash","input":{"command":"sleep 9999","run_in_background":true}}]}}\n' "$1"
  printf '{"type":"user","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"tu-%s","content":"Command running in background with ID: %s. Output is being written to: /tmp/x/tasks/%s.output"}]},"toolUseResult":{"stdout":"","stderr":"","interrupted":false,"isImage":false,"noOutputExpected":false,"backgroundTaskId":"%s"}}\n' "$1" "$1" "$1" "$1"
}
monitor_launch() {  # <id>
  printf '{"type":"user","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"tu-%s","content":"Monitor started (task %s, expires in 30m unless the source ends first; you get one notice at expiry — re-arm if you still need the watch)."}]},"toolUseResult":{"taskId":"%s","timeoutMs":1800000,"persistent":false}}\n' "$1" "$1" "$1"
}
agent_launch() {  # <id>
  printf '{"type":"user","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"tu-%s","content":"Async agent launched successfully.\\nagentId: %s"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"%s","description":"d","outputFile":"/tmp/x/%s.output"}}\n' "$1" "$1" "$1" "$1"
}
notice() {  # <id> <status|''>   — '' is a Monitor "event" notice (no <status>)
  local st=""; [[ -n "$2" ]] && st="<status>$2</status>"
  printf '{"type":"user","isSidechain":false,"message":{"role":"user","content":"<task-notification>\\n<task-id>%s</task-id>\\n<tool-use-id>tu-%s</tool-use-id>\\n<output-file>/tmp/x/%s.output</output-file>\\n%s\\n<summary>s</summary>\\n</task-notification>"}}\n' "$1" "$1" "$1" "$st"
}
# A notice that arrives mid-turn: attachment row, text in .attachment.prompt.
queued_notice() {  # <id> <status|''>
  local st=""; [[ -n "$2" ]] && st="<status>$2</status>"
  printf '{"type":"attachment","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"task-notification","origin":{"kind":"task-notification","producer":"session-task"},"prompt":"<task-notification>\\n<task-id>%s</task-id>\\n<tool-use-id>tu-%s</tool-use-id>\\n<output-file>/tmp/x/%s.output</output-file>\\n%s\\n<summary>s</summary>\\n</task-notification>"}}\n' "$1" "$1" "$1" "$st"
}
queue_op() {  # <operation> <id>
  printf '{"type":"queue-operation","operation":"%s","content":"<task-notification>\\n<task-id>%s</task-id>\\n<status>completed</status>\\n</task-notification>"}\n' "$1" "$2"
}
task_stop() {  # <id>
  printf '{"type":"assistant","isSidechain":false,"message":{"content":[{"type":"tool_use","id":"tu-stop-%s","name":"TaskStop","input":{"task_id":"%s"}}]}}\n' "$1" "$1"
}

# run_case <nonce> <stall-secs> <bg-secs|unset> <timeout> <rows-file>  → sets rc, cd_path
run_case() {
  local nonce="$1" stall="$2" bg="$3" tmo="$4" rows="$5"
  t=$(new_env)
  cd_path="$t/call"
  stage_herdr_dir "$cd_path" "hotline-bg-$nonce" "herdr-sess" "$nonce" "$t/target"
  local tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
  transcript_with "$tf" "$nonce" "" "waiting on my background task"
  cat "$rows" >> "$tf"
  local bgenv=()
  [[ "$bg" != "unset" ]] && bgenv=(HOTLINE_BACKGROUND_STALL_SECONDS="$bg")
  env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0 \
      HOTLINE_STALL_SECONDS="$stall" "${bgenv[@]}" \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout "$tmo" >/dev/null 2>"$t/err.txt"
  rc=$?
}
err() { cat "$cd_path/error.txt" 2>/dev/null; }

R=$(mktemp -d "$ROOT/rows-XXXXXX")

# --- Open background work: not stalled -------------------------------------
bash_launch bgone > "$R/open-bash"
run_case "b6a5000000000001" 6 40 30 "$R/open-bash"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "an open background Bash task keeps the wait going past HOTLINE_STALL_SECONDS (no exit 6)" $? "rc=$rc error=$(err)"

{ monitor_launch mon1; notice mon1 ''; notice mon1 ''; } > "$R/open-mon"
run_case "b6a5000000000002" 6 40 30 "$R/open-mon"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a Monitor that has only emitted event notices (no <status>) is still open" $? "rc=$rc error=$(err)"

agent_launch agt1 > "$R/open-agent"
run_case "b6a5000000000003" 6 40 30 "$R/open-agent"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "an async Agent with no terminal notice is still open" $? "rc=$rc error=$(err)"

# --- Finished / stopped work: the old stall -------------------------------
for st in completed failed killed stopped; do
  { bash_launch bgdone; notice bgdone "$st"; } > "$R/done-$st"
  run_case "b6a5000000000a$(printf '%02d' ${#st})" 6 40 600 "$R/done-$st"
  [[ $rc -eq 6 ]] && grep -q 'unchanged transcript' <<<"$(err)" && ! grep -q 'background task' <<<"$(err)"
  check "a background task whose notice says <status>$st</status> no longer hides a stall" $? "rc=$rc error=$(err)"
done

# The notice as a queued_command attachment (mid-turn delivery), with its queue-operation rows.
{ bash_launch bgq; queue_op enqueue bgq; queued_notice bgq completed; queue_op remove bgq; } > "$R/queued-done"
run_case "b6a5000000000011" 6 40 600 "$R/queued-done"
[[ $rc -eq 6 ]] && grep -q 'unchanged transcript' <<<"$(err)" && ! grep -q 'background task' <<<"$(err)"
check "a completed notice delivered as a queued_command attachment closes the task (plain stall window)" $? "rc=$rc error=$(err)"

{ bash_launch bgq2; queued_notice bgq2 ''; } > "$R/queued-nostatus"
run_case "b6a5000000000012" 6 40 30 "$R/queued-nostatus"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a queued_command notice with no terminal <status> leaves the task open" $? "rc=$rc error=$(err)"

{ bash_launch bgq3; queued_notice other completed; } > "$R/queued-other"
run_case "b6a5000000000013" 6 40 30 "$R/queued-other"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a queued_command notice for a different task id leaves the task open" $? "rc=$rc error=$(err)"

{ bash_launch bgq4; queue_op enqueue bgq4; } > "$R/queued-enqueue-only"
run_case "b6a5000000000014" 6 40 30 "$R/queued-enqueue-only"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "a queue-operation row alone does not close the task" $? "rc=$rc error=$(err)"

{ bash_launch bgstp; task_stop bgstp; } > "$R/stopped"
run_case "b6a5000000000004" 6 40 600 "$R/stopped"
[[ $rc -eq 6 ]] && ! grep -q 'background task' <<<"$(err)"
check "a TaskStop of the task closes it" $? "rc=$rc error=$(err)"

# One open task among several closed ones still counts.
{ bash_launch c1; notice c1 completed; bash_launch c2; bash_launch c3; notice c3 completed; } > "$R/mixed"
run_case "b6a5000000000005" 6 40 30 "$R/mixed"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "one open task among closed ones keeps the wait going" $? "rc=$rc error=$(err)"

# Launched before our prompt (an earlier call's task): not this call's wait.
run_case_pre() {
  local nonce="b6a5000000000006"
  t=$(new_env); cd_path="$t/call"
  stage_herdr_dir "$cd_path" hotline-bg-pre "herdr-sess" "$nonce" "$t/target"
  local tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
  mkdir -p "$(dirname "$tf")"
  bash_launch oldtask > "$tf"
  transcript_with "$t/after.jsonl" "$nonce" "" "no background work this turn"
  cat "$t/after.jsonl" >> "$tf"
  env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=6 \
      HOTLINE_BACKGROUND_STALL_SECONDS=40 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 >/dev/null 2>"$t/err.txt"
  rc=$?
}
run_case_pre
[[ $rc -eq 6 ]]
check "a task launched before this call's prompt does not hold the wait open" $? "rc=$rc error=$(err)"

# --- The bound ---------------------------------------------------------------
run_case "b6a5000000000007" 6 20 600 "$R/open-bash"
[[ $rc -eq 6 ]] && grep -q 'background task bgone' <<<"$(err)" \
  && grep -q 'HOTLINE_BACKGROUND_STALL_SECONDS=20' <<<"$(err)"
check "past HOTLINE_BACKGROUND_STALL_SECONDS the stall fires and error.txt names the background task" $? "rc=$rc error=$(err)"

run_case "b6a5000000000008" 6 0 600 "$R/open-bash"
[[ $rc -eq 6 ]] && ! grep -q 'background task' <<<"$(err)"
check "HOTLINE_BACKGROUND_STALL_SECONDS=0 turns the carve-out off (old quiet-window stall)" $? "rc=$rc error=$(err)"

run_case "b6a5000000000009" 0 40 12 "$R/open-bash"
[[ $rc -eq 1 ]] && grep -q 'Timed out' <<<"$(err)"
check "HOTLINE_STALL_SECONDS=0 still disables the whole quiet window" $? "rc=$rc error=$(err)"

# --- The API-error branch is unchanged ---------------------------------------
{ bash_launch bgapi; printf '%s\n' "$API_ERR_ROW"; } > "$R/api"
run_case "b6a5000000000010" 6 40 600 "$R/api"
[[ $rc -eq 6 ]] && grep -q 'API error' <<<"$(err)"
check "a turn ended on an API error stalls immediately even with a background task open" $? "rc=$rc error=$(err)"

rm -rf "$R"
herdr_suite_finish
