#!/usr/bin/env bash
# =============================================================================
# --expected-session when the cache slot holds a DIFFERENT callee.
#
# The session cache keeps one callee per caller+workspace. A boss that dials phase
# A, then phase B into the same workspace, leaves the slot on B; a later
# `--expected-session <A>` follow-up must still reach A's live herdr agent — found
# in the caller's recorded call dirs — WITHOUT moving the slot off B.
# =============================================================================
set -u
# shellcheck source=lib/herdr-transport-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/herdr-transport-harness.sh"

SID_A="aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa"
SID_B="bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb"
AGENT_A="hotline-target-aaaaaa"
AGENT_B="hotline-target-bbbbbb"

stage_cache_b() {  # stage_cache_b <scratch>
  local t="$1"
  mkdir -p "$t/home/.agents-hotline/sessions"
  jq -nc --arg t "$(cd "$t/target" && pwd -P)" --arg s "$SID_B" --arg h "$AGENT_B" \
    '{caller_session_id:"caller-dial-1",
      connections:{($t): {session_id:$s, mode:"work_order", started:1, last_contact:1,
                          exchange_count:1, last_call_id:"b-nonce", surface_ref:$h,
                          transport:"herdr", agent_kind:"claude"}}}' \
    > "$t/home/.agents-hotline/sessions/caller-dial-1.json"
}

# Phase A's first-contact call dir as the launcher + persist-call-meta.sh leave it.
stage_a_dir() {  # stage_a_dir <scratch> [caller-session]
  local t="$1" d
  d=$(mktemp -d "$HOTLINE_CALL_HOME/hotline-call-XXXXXX")
  stage_herdr_dir "$d" "$AGENT_A" "$SID_A" "a-nonce" "$(cd "$t/target" && pwd -P)"
  echo claude > "$d/agent_kind.txt"
  echo "${2:-caller-dial-1}" > "$d/caller_session.txt"
  printf '%s' "$d"
}

side_dial() {  # side_dial <scratch> <extra-env...>
  local t="$1"; shift
  dial "$t" HERDR_PANE_ID=w1:p1 HERDR_STUB_AGENT_ANY=1 HERDR_STUB_OBSERVED_SID="$SID_A" "$@" \
    -- --target "$t/target" --mode work_order --prompt "phase A, round 2" \
       --transport herdr --detached --expected-session "$SID_A"
}
# Call dirs live in one shared HOTLINE_CALL_HOME; a scenario must not inherit another's.
scn() { rm -rf "$HOTLINE_CALL_HOME"/*; local e; e=$(new_env); stage_cache_b "$e"; printf '%s' "$e"; }
cache_json() { cat "$1/home/.agents-hotline/sessions/caller-dial-1.json"; }
prompted() { grep -c 'agent prompt' "$1/herdr.log" 2>/dev/null || true; }

echo ""
echo "--expected-session reaches a live callee the cache slot no longer holds:"

# --- A is live, the slot is B ------------------------------------------------
t=$(scn); wrap_herdr_transcript "$t" "$SID_A"; stage_a_dir "$t" >/dev/null
before=$(cache_json "$t")
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 0 && "$(jq -r .status <<<"$out")" == connected \
   && "$(jq -r .surface_ref <<<"$out")" == "$AGENT_A" \
   && "$(jq -r .remote_session_id <<<"$out")" == "$SID_A" ]]
check "follow-up by --expected-session connects to phase A's recorded agent" $? "rc=$rc out=$out err=$(cat "$t/err.txt")"
log=$(tr -d '\\' < "$t/herdr.log")
[[ "$log" == *"agent prompt $AGENT_A"* && "$log" != *"agent prompt $AGENT_B"* \
   && "$log" != *"agent start"* && "$log" != *"pane split"* ]]
check "…delivered into A by agent prompt, nothing launched, B untouched" $? "herdr: $log"
[[ "$(cache_json "$t")" == "$before" ]]
check "…and the cache slot is byte-for-byte unchanged (still names B)" $? "after=$(cache_json "$t")"

# A plain follow-up into the same workspace still reaches B.
wrap_herdr_transcript "$t" "$SID_B"
out=$(dial "$t" HERDR_PANE_ID=w1:p1 HERDR_STUB_AGENT_ANY=1 HERDR_STUB_OBSERVED_SID="$SID_B" \
        -- --target "$t/target" --mode work_order --prompt "phase B, round 2" --transport herdr --detached)
log=$(tr -d '\\' < "$t/herdr.log")
[[ "$(jq -r .status <<<"$out")" == connected && "$(jq -r .remote_session_id <<<"$out")" == "$SID_B" \
   && "$log" == *"agent prompt $AGENT_B"* ]]
check "a plain follow-up afterwards still lands in B" $? "out=$out herdr: $log"

# --- A's agent is gone -------------------------------------------------------
t=$(scn); stage_a_dir "$t" >/dev/null
out=$(side_dial "$t" HERDR_STUB_GONE_NAMES="$AGENT_A"); rc=$?
[[ "$rc" == 9 && "$(jq -r .stage <<<"$out")" == identity \
   && "$(jq -r .detail <<<"$out")" == *"no live herdr agent"*"$AGENT_A"* ]] && [[ "$(prompted "$t")" == 0 ]]
check "a dead phase-A agent refuses (exit 9, stage identity) naming the liveness check, no input" $? "rc=$rc out=$out"
! grep -q 'agent start' "$t/herdr.log" 2>/dev/null
check "…and starts nothing" $? "herdr: $(cat "$t/herdr.log")"

# --- A's recorded pane or session no longer matches --------------------------
t=$(scn); stage_a_dir "$t" >/dev/null
out=$(side_dial "$t" HERDR_STUB_AGENT_PANE=w1:p99); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"not the recorded pane"* ]] && [[ "$(prompted "$t")" == 0 ]]
check "a name now living in a different pane refuses, naming the pane" $? "rc=$rc out=$out"
t=$(scn); stage_a_dir "$t" >/dev/null
out=$(side_dial "$t" HERDR_STUB_OBSERVED_SID=cccccccc-3333-4333-8333-cccccccccccc); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"live session"* ]] && [[ "$(prompted "$t")" == 0 ]]
check "a name whose live session differs refuses, naming the session" $? "rc=$rc out=$out"

t=$(scn); d=$(stage_a_dir "$t"); : > "$d/herdr_pane.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"no recorded herdr pane"* ]] && [[ "$(prompted "$t")" == 0 ]]
check "a record with no pane refuses instead of trusting the agent name alone" $? "rc=$rc out=$out"

# --- recorded by someone else ------------------------------------------------
t=$(scn); stage_a_dir "$t" other-caller >/dev/null
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .stage <<<"$out")" == identity \
   && "$(jq -r .detail <<<"$out")" == *"different caller session"* ]] && [[ "$(prompted "$t")" == 0 ]]
check "a call recorded by a different caller session refuses, no input" $? "rc=$rc out=$out"

# --- recorded for a different workspace --------------------------------------
t=$(scn); d=$(stage_a_dir "$t"); echo "$t/elsewhere" > "$d/cwd.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(prompted "$t")" == 0 ]]
check "a call recorded for a different workspace refuses" $? "rc=$rc out=$out"

# --- different host / agent kind / transport ---------------------------------
t=$(scn); d=$(stage_a_dir "$t"); echo box.example > "$d/remote_target.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"on host box.example"* && "$(prompted "$t")" == 0 ]]
check "a record from another host refuses, naming the host" $? "rc=$rc out=$out"
t=$(scn); d=$(stage_a_dir "$t"); echo codex > "$d/agent_kind.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"agent kind"* && "$(prompted "$t")" == 0 ]]
check "a record of another agent kind refuses, naming the kind" $? "rc=$rc out=$out"
t=$(scn); d=$(stage_a_dir "$t"); echo cmux > "$d/transport.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *"used transport cmux"* && "$(prompted "$t")" == 0 ]]
check "a record on another transport refuses, naming the transport" $? "rc=$rc out=$out"

# --- swept / never recorded --------------------------------------------------
t=$(scn)
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *swept* && "$(prompted "$t")" == 0 ]]
check "no surviving call dir refuses, naming the sweep" $? "rc=$rc out=$out"

# --- two different agents claim the session ----------------------------------
t=$(scn); stage_a_dir "$t" >/dev/null
d2=$(stage_a_dir "$t"); echo hotline-target-dddddd > "$d2/herdr_agent.txt"
out=$(side_dial "$t"); rc=$?
[[ "$rc" == 9 && "$(jq -r .detail <<<"$out")" == *ambiguous* && "$(prompted "$t")" == 0 ]]
check "two distinct agents recorded for one session refuse as ambiguous" $? "rc=$rc out=$out"

# --- the slot's own session still takes the cached path ----------------------
t=$(scn); wrap_herdr_transcript "$t" "$SID_B"; stage_a_dir "$t" >/dev/null
out=$(dial "$t" HERDR_PANE_ID=w1:p1 HERDR_STUB_AGENT_ANY=1 HERDR_STUB_OBSERVED_SID="$SID_B" \
        -- --target "$t/target" --mode work_order --prompt "b" --transport herdr --detached \
           --expected-session "$SID_B"); rc=$?
[[ "$rc" == 0 && "$(jq -r .surface_ref <<<"$out")" == "$AGENT_B" ]] && [[ "$(cache_json "$t" | jq -r '.connections[].exchange_count')" == 2 ]]
check "expecting the slot's own session is the ordinary cached follow-up (exchange count bumps)" $? "rc=$rc out=$out"

herdr_suite_finish
