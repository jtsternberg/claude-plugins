#!/usr/bin/env bash
# =============================================================================
# herdr transport regression tests: delivery (herdr-prompt.sh), the waiters' herdr
# branch, blocked-state reporting, and stalled turns (sections 3, 4, 7, 8).
#
# One shard of the herdr-transport suite. What the suite pins, the stubs and
# their knobs live in lib/herdr-transport-harness.sh; the sibling
# herdr-transport-*_test.sh shards hold the other sections.
# =============================================================================
set -u
# shellcheck source=lib/herdr-transport-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/herdr-transport-harness.sh"

# ===========================================================================
echo ""
echo "3. Delivery (herdr-prompt.sh) — one proof tier, and no pretending:"
# ===========================================================================

t=$(new_env)
SID="herdr-deliver-1"
NONCE="ab12cd34ef56aa01"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nthe work order\n' "$NONCE" > "$t/payload.md"
mkdir -p "$t/state"; printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-x-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.confirmed' <<<"$out" 2>/dev/null)" == "transcript" ]]
check "nonce lands in the callee's transcript → delivered, confirmed:transcript" $? "out=$out"
grep -q 'agent prompt hotline-x-1' <(tr -d '\\' < "$t/herdr.log")
check "…submitted by AGENT NAME (no surface to resolve, no input box to prove)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"
! grep -q -- '--wait' "$t/herdr.log" 2>/dev/null
check "…without --wait (a quietly thinking callee would return agent_prompt_stalled)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# The symlinked-cwd case: the callee writes under the REALPATH encoding, so a
# confirmation derived only from the path we were handed would miss — silently.
t=$(new_env)
SID="herdr-deliver-2"
NONCE="bb22cc33dd44ee55"
LINKED="$t/link-to-target"
ln -s "$t/target" "$LINKED"
REAL_TRANS="$t/home/.claude/projects/$(encode_cwd "$(cd "$t/target" && pwd -P)")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$REAL_TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-x-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$LINKED" --session "$SID" 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "a symlinked cwd is confirmed via the REALPATH transcript spelling too" $? "out=$out"

# --- first contact's budget vs. a slow-starting callee ----------------------
# Claude Code creates the transcript in the SAME write as the first user row, and the
# SessionStart hook rows go in with it — so nothing observable precedes the nonce, and
# the only defence against slow hooks is a budget long enough to outlast them. The
# stub clock is one tick per poll (0.3s): tick 80 = 24s, past the old 40-poll (12s)
# budget and well inside the 300-poll (90s) one. (The harness exports a tiny budget for
# speed; blanking it here is what exercises the real default.)
t=$(new_env)
SID="herdr-late-1"; NONCE="1a2b3c4d5e6f7081"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
stub_late_landing "$t" "$TRANS" "$NONCE" 80
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_HERDR_FIRST_CONFIRM_TRIES= \
      bash "$HERDR_PROMPT" --agent hotline-late-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.confirmed' <<<"$out" 2>/dev/null)" == "transcript" ]]
check "first contact: hooks + nonce landing together at 24s (past the old 12s) is CONFIRMED" $? \
  "ticks=$(cat "$t/ticks.count" 2>/dev/null) out=$out"

t=$(new_env)
SID="herdr-late-2"; NONCE="2b3c4d5e6f708192"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
stub_late_landing "$t" "$TRANS" "$NONCE" 0
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_HERDR_FIRST_CONFIRM_TRIES= \
      bash "$HERDR_PROMPT" --agent hotline-late-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
ticks=$(cat "$t/ticks.count" 2>/dev/null || echo 0)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" && "$ticks" -ge 295 && "$ticks" -le 305 ]]
check "first contact: a nonce that never lands fails at the 300-poll budget (not sooner, not never)" $? \
  "ticks=$ticks out=$out"

# --- the argv exposure boundary (claude-plugins-bwu1) -----------------------
# The repo rule is that payloads ride files or stdin, never argv (compounding.md,
# claude-plugins-86ka). herdr 0.8.0 offers no file or stdin form for a prompt, so
# this one delivery verb is the documented exception — and an exception is only
# scoped if its edge is pinned. The payload may appear in the `agent prompt` argv
# and NOWHERE else: not in a second herdr call, not in the status read that precedes
# it, not in the JSON this script emits.
t=$(new_env)
SID="herdr-argv-1"
NONCE="cc33dd44ee55ff66"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
SENTINEL="PAYLOAD-SENTINEL-DO-NOT-LEAK-9f3a"
printf '[CALL_ID: %s]\n%s\n' "$NONCE" "$SENTINEL" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-x-argv --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
[[ "$(grep -c "$SENTINEL" "$t/herdr.log" 2>/dev/null)" == "1" ]]
check "the payload reaches EXACTLY ONE herdr invocation (the argv exception, scoped)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"
[[ "$(grep "$SENTINEL" "$t/herdr.log" 2>/dev/null)" == *"agent prompt"* ]]
check "…and that one is \`agent prompt\`, the verb with no file or stdin form" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"
[[ "$out" != *"$SENTINEL"* ]]
check "…and never the emitted JSON, which names the payload FILE instead" $? "out=$out"

t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_GONE=1 \
      bash "$HERDR_PROMPT" --agent hotline-x-3 --payload-file "$t/payload.md" \
        --call-id nonce3 --cwd "$t/target" --session s3 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" ]]
check "a dead agent → delivered:false sent:FALSE (safe to re-dial: nobody got anything)" $? "out=$out"
! grep -q 'agent prompt' "$t/herdr.log" 2>/dev/null
check "…and nothing is submitted after that check fails" $? "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_PROMPT_FAIL=1 \
      bash "$HERDR_PROMPT" --agent hotline-x-4 --payload-file "$t/payload.md" \
        --call-id nonce4 --cwd "$t/target" --session s4 2>/dev/null)
[[ "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" ]]
check "a refused submit → sent:false (herdr validates before writing any bytes)" $? "out=$out"

t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 \
      bash "$HERDR_PROMPT" --agent hotline-x-5 --payload-file "$t/payload.md" \
        --call-id nonce5 --cwd "$t/target" --session s5 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" ]] \
  && [[ "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"no screen fallback"* ]]
check "submitted but never confirmed → sent:TRUE and an honest 'no screen fallback' reason" $? "out=$out"
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "…and an EMPTY box after the submit gets no corrective Enter" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# --- A paste whose Enter was lost gets ONE corrective Enter (tpq.284) ---------
# Live on a memory-starved host, 2027-01-02: five first contacts in a row left the work order
# pasted in the callee's box (`❯ /hotline:hotline-ringing [CALL_ID: …]` over
# `[Pasted text #1 +292 lines]`, agent idle) until a human sent Enter. An Enter on
# that box submits the one copy of the payload that was ever sent; the payload
# itself is never re-sent.
t=$(new_env)
SID="herdr-park-1"; NONCE="aa11bb22cc33dd44"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s] [MODE: work_order]\n' "$NONCE"
  printf 'line one\nline two\nline three\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
log=$(tr -d '\\' < "$t/herdr.log")
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.confirmed' <<<"$out" 2>/dev/null)" == "transcript" \
   && "$(jq -r '.retried_enter' <<<"$out" 2>/dev/null)" == "true" ]]
check "first contact parked in the box → one Enter, then confirmed by transcript, retried_enter:true" $? \
  "out=$out herdr calls: $log"
[[ "$(grep -c 'agent send-keys hotline-p-1 Enter' <<<"$log")" == "1" \
   && "$(grep -c 'agent prompt' <<<"$log")" == "1" ]]
check "…exactly one Enter and exactly one submit of the payload" $? "herdr calls: $log"
[[ "$(grep -n 'agent send-keys' <<<"$log" | head -1 | cut -d: -f1)" -gt \
   "$(grep -n 'agent prompt' <<<"$log" | head -1 | cut -d: -f1)" ]]
check "…and the Enter comes after the submit, never before" $? "herdr calls: $log"

# A follow-up goes through the same submit, so it gets the same rescue.
t=$(new_env)
SID="herdr-park-2"; NONCE="bb22cc33dd44ee55"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nfollow-up\nsecond line\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.retried_enter' <<<"$out" 2>/dev/null)" == "true" ]]
check "a parked FOLLOW-UP is rescued the same way" $? "out=$out"

# A clean delivery says so, and sends no keys at all.
t=$(new_env)
SID="herdr-park-3"; NONCE="cc33dd44ee55ff66"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-p-3 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.retried_enter' <<<"$out" 2>/dev/null)" == "false" ]] \
  && ! grep -q 'send-keys' "$t/herdr.log"
check "a delivery that lands on its own reports retried_enter:false and sends no keys" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# Parked, Enter sent, and STILL nothing lands: undelivered, sent:true, and never a
# second Enter.
t=$(new_env)
SID="herdr-park-4"; NONCE="dd44ee55ff66aa77"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_ENTER_LOST=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-4 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.retried_enter' <<<"$out" 2>/dev/null)" == "true" ]] \
  && [[ "$(grep -c 'send-keys' "$t/herdr.log")" == "1" ]]
check "an Enter that does not take → undelivered sent:true retried_enter:true, no second Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The Enter keystroke itself failing is reported, not papered over.
t=$(new_env)
SID="herdr-park-5"; NONCE="ee55ff66aa77bb88"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_SENDKEYS_FAIL=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-5 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"Enter"* ]]
check "a corrective Enter that fails to send → undelivered sent:true, saying so" $? "out=$out"

# herdr reading the agent as WORKING means the payload already left the box: no Enter.
t=$(new_env)
SID="herdr-park-6"; NONCE="ff66aa77bb88cc99"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_STATUS=working \
      bash "$HERDR_PROMPT" --agent hotline-p-6 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "box shows the paste but herdr reads the agent WORKING → no Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# A busy screen (a turn in flight) is not a parked paste either.
t=$(new_env)
SID="herdr-park-7"; NONCE="aa77bb88cc99dd00"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
{ printf '\xe2\x9d\xaf\xc2\xa0[CALL_ID: %s]\n' "$NONCE"
  printf '  [Pasted text #1 +2 lines]\n✢ Elucidating… (3s · thinking)\n  esc to interrupt\n'; } > "$t/busy.txt"
# Empty box before the submit, the busy screen after it, so only the busy check
# can be what holds the Enter back.
printf '\xe2\x9d\xaf\xc2\xa0\n' > "$t/screen.txt"
mv "$t/bin/herdr" "$t/bin/herdr-real"
cat > "$t/bin/herdr" <<STUBW
#!/usr/bin/env bash
[[ "\$1 \${2:-}" == "agent prompt" ]] && cp "$t/busy.txt" "$t/screen.txt"
exec bash "$t/bin/herdr-real" "\$@"
STUBW
chmod +x "$t/bin/herdr"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SCREEN="$t/screen.txt" \
      bash "$HERDR_PROMPT" --agent hotline-p-7 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "a busy screen (esc to interrupt) → no Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# Box text that was there BEFORE the submit is not ours; an Enter would submit it.
t=$(new_env)
SID="herdr-park-8"; NONCE="bb88cc99dd00ee11"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
printf '\xe2\x9d\xaf\xc2\xa0[Pasted text #4 +9 lines]\n' > "$t/stale.txt"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SCREEN="$t/stale.txt" \
      bash "$HERDR_PROMPT" --agent hotline-p-8 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "box text unchanged from before the submit is not ours → no Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The Enter goes out only on an EXPLICIT idle/done read. An `agent get` that fails
# (a dropped ssh hop on --remote) reads as an empty status, which is not idle.
t=$(new_env)
SID="herdr-park-9"; NONCE="cc99dd00ee11ff22"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_GONE_AFTER=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-9 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" ]] \
  && ! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "parked box but the status probe FAILS → no Enter, undelivered as before" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

t=$(new_env)
SID="herdr-park-10"; NONCE="dd00ee11ff22aa33"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_STATUS=unknown \
      bash "$HERDR_PROMPT" --agent hotline-p-10 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "parked box but herdr reads the agent 'unknown' → no Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# A split delivery whose BODY never arrived: the invocation line alone sits in the
# box with the nonce on it. An Enter would submit bare ringing with no work order.
t=$(new_env)
SID="herdr-park-11"; NONCE="ee11ff22aa33bb44"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s] [MODE: work_order]\n' "$NONCE"
  printf 'line one\nline two\nthe last line of the order\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_DROPS=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-11 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" ]] \
  && ! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "split delivery with the invocation line alone in the box (body lost) → no Enter, undelivered" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# …while a body drawn INLINE (short enough not to collapse) is evidence too: its
# last line is in the box.
t=$(new_env)
SID="herdr-park-12"; NONCE="ff22aa33bb44cc55"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s] [MODE: work_order]\n' "$NONCE"
  printf 'line one\nline two\nthe last line of the order\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_BOX_INLINE=1 \
      bash "$HERDR_PROMPT" --agent hotline-p-12 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.retried_enter' <<<"$out" 2>/dev/null)" == "true" ]]
check "split delivery parked with its body drawn inline → one Enter, delivered" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# A scrolled-back viewport is not the live box.
t=$(new_env)
SID="herdr-park-13"; NONCE="aa33bb44cc55dd66"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_PROMPT_PARKS=1 HERDR_STUB_SCREEN_EXTRA="Jump to bottom" \
      bash "$HERDR_PROMPT" --agent hotline-p-13 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
! grep -q 'send-keys' "$t/herdr.log" 2>/dev/null
check "a scrolled viewport (Jump to bottom) → no Enter" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# --- How often the box is looked at (remote cost) -----------------------------
# A paste that submits normally lands inside the grace period, so the box is never
# read after the submit: a parked-looking screen at tick 20 (6s) is left alone.
t=$(new_env)
SID="herdr-grace-1"; NONCE="bb44cc55dd66ee77"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
stub_late_landing "$t" "$TRANS" "$NONCE" 20
printf '[CALL_ID: %s]\nwork\nmore\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_HERDR_FIRST_CONFIRM_TRIES= \
      HERDR_STUB_PROMPT_PARKS=1 \
      bash "$HERDR_PROMPT" --agent hotline-g-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
log=$(tr -d '\\' < "$t/herdr.log")
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" \
   && "$(grep -c 'agent read hotline-g-1 --source visible' <<<"$log")" == "1" ]] \
  && ! grep -q 'send-keys' <<<"$log"
check "a nonce landing at 6s (inside the 8s grace) → no box read after the submit, no Enter" $? \
  "out=$out ticks=$(cat "$t/ticks.count" 2>/dev/null) herdr calls: $log"

# The full 300-poll budget with nothing parked looks at the box at most 3 times.
t=$(new_env)
SID="herdr-grace-2"; NONCE="cc55dd66ee77ff88"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
stub_late_landing "$t" "$TRANS" "$NONCE" 0
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_HERDR_FIRST_CONFIRM_TRIES= \
      bash "$HERDR_PROMPT" --agent hotline-g-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
log=$(tr -d '\\' < "$t/herdr.log")
reads=$(grep -c 'agent read hotline-g-2 --source visible' <<<"$log")
[[ "$reads" == "4" ]]
check "a full first-contact budget reads the box 3 times after the submit (plus the baseline)" $? \
  "visible reads=$reads herdr calls: $log"

# --- A slash command with a body is delivered in TWO writes (claude-plugins-fvhx) --
# One atomic `agent prompt` collapses the multi-line paste, the invocation stops being
# the literal start of the input, and the callee reads the work order as plain text:
# no ringing protocol, no STATUS, no call_id, and transcript-extract.sh exits 10
# forever. The nonce below lives in the INVOCATION LINE only, so a confirmed delivery
# proves both writes reached the same input box.

t=$(new_env)
SID="herdr-split-1"
NONCE="ee55ff66aa77bb88"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s] [MODE: work_order]\n' "$NONCE"
  printf 'line one of the work order\nline two\nline three\nline four\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_AGENT_PANE="w1:p7" \
      bash "$HERDR_PROMPT" --agent hotline-s-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "a slash-command payload with a body is delivered and confirmed" $? "out=$out"
log=$(tr -d '\\' < "$t/herdr.log")
grep -q 'pane send-text w1:p7 /hotline:hotline-ringing' <<<"$log"
check "…the INVOCATION LINE goes out alone via pane send-text (no Enter, no submit)" $? \
  "herdr calls: $log"
# Both line numbers are required to EXIST: bash reads an empty string as 0 in an
# arithmetic comparison, so "no send-text call at all" would otherwise satisfy
# "send-text came first" — the exact failure this case exists to catch.
SENDTEXT_LINE=$(grep -n 'pane send-text' <<<"$log" | head -1 | cut -d: -f1)
PROMPT_LINE=$(grep -n 'agent prompt' <<<"$log" | head -1 | cut -d: -f1)
[[ -n "$SENDTEXT_LINE" && -n "$PROMPT_LINE" && "$SENDTEXT_LINE" -lt "$PROMPT_LINE" ]]
check "…before the body's submit, never after" $? \
  "send-text=$SENDTEXT_LINE prompt=$PROMPT_LINE herdr calls: $log"
! grep 'agent prompt' <<<"$log" | grep -q '/hotline:hotline-ringing'
check "…and the submitted half carries the BODY only (the head is already in the box)" $? \
  "herdr calls: $log"
grep -q "$NONCE" "$TRANS" 2>/dev/null && grep -q 'line four' "$TRANS" 2>/dev/null
check "…so the callee's turn holds head AND body, byte-for-byte one payload" $? \
  "transcript: $(cat "$TRANS" 2>/dev/null)"

# A ONE-LINE slash command needs no split: nothing collapses, and a second write
# would only add a round trip.
t=$(new_env)
SID="herdr-split-2"
NONCE="ff66aa77bb88cc99"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '/hotline:hotline-ringing [CALL_ID: %s] status?' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-s-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]] \
  && ! grep -q 'pane send-text' "$t/herdr.log" 2>/dev/null
check "a single-line slash command takes the one-write path unchanged" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# A MULTI-LINE payload that is not a slash command needs no split either: there is no
# invocation for a placeholder to swallow.
t=$(new_env)
SID="herdr-split-3"
NONCE="aa77bb88cc99dd00"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nfollow-up question\nsecond line\nthird line\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-s-3 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]] \
  && ! grep -q 'pane send-text' "$t/herdr.log" 2>/dev/null
check "a multi-line payload with no slash command takes the one-write path" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The PREDICATE decides, not the --first-contact flag: a follow-up that happens to be
# a slash command with a body would lose its invocation exactly the same way.
t=$(new_env)
SID="herdr-split-4"
NONCE="bb88cc99dd00ee11"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s]\n' "$NONCE"; printf 'body\nmore body\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-s-4 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]] \
  && grep -q 'pane send-text' <(tr -d '\\' < "$t/herdr.log")
check "a FOLLOW-UP slash command with a body splits too (the predicate decides)" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The first write failing is pre-submit: nothing is in the box, nothing was submitted.
t=$(new_env)
{ printf '/hotline:hotline-ringing [CALL_ID: n]\n'; printf 'body\nmore\n'; } > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SENDTEXT_FAIL=1 \
      bash "$HERDR_PROMPT" --agent hotline-s-5 --payload-file "$t/payload.md" \
        --call-id n --cwd "$t/target" --session s-s5 --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" ]]
check "a failed invocation-line write → delivered:false sent:FALSE (re-dial is safe)" $? "out=$out"
! grep -q 'agent prompt' "$t/herdr.log" 2>/dev/null
check "…and the body is never submitted on its own" $? \
  "herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# No pane to write the invocation line into → REFUSE. Delivering unsplit instead would
# be a false success: the nonce would reach the transcript, delivery would report
# confirmed, and the caller would wait forever for a protocol that never engaged.
t=$(new_env)
SID="herdr-split-6"
NONCE="cc99dd00ee11ff22"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
{ printf '/hotline:hotline-ringing [CALL_ID: %s]\n' "$NONCE"; printf 'body\nmore\n'; } > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_NO_PANE_ID=1 \
      bash "$HERDR_PROMPT" --agent hotline-s-6 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"no pane_id"* ]]
check "an agent with no pane_id → refused sent:false rather than delivered unsplit" $? "out=$out"
! grep -qE 'agent prompt|pane send-text' "$t/herdr.log" 2>/dev/null
check "…with nothing written into the callee at all" $? \
  "herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# --- First contact is gated harder than a follow-up (claude-plugins-7wze.12) --
# The opening payload is the one delivery that can lose the whole work order, and it
# did, live, under load. Everything below is PRE-SUBMIT: the gate refuses with
# sent:false, so a caller may re-dial without risking a double-run.

# The readiness RACE, which is the whole reason the gate exists: `agent start`
# claimed the REPL was ready, the first re-probe disagrees, the next one agrees.
t=$(new_env)
SID="herdr-first-1"
NONCE="cc11dd22ee33ff44"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nthe work order\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_READY_AFTER=1 \
      bash "$HERDR_PROMPT" --agent hotline-f-1 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "first contact waits out an interactive_ready:false blink and then delivers" $? "out=$out"
log=$(tr -d '\\' < "$t/herdr.log")
[[ "$(grep -c 'agent get hotline-f-1' <<<"$log")" -ge 2 ]] \
  && [[ "$(grep -n 'agent prompt' <<<"$log" | head -1 | cut -d: -f1)" -gt \
        "$(grep -n 'agent get' <<<"$log" | tail -1 | cut -d: -f1)" ]]
check "…re-probing until it agrees, and submitting only AFTER the last probe" $? \
  "herdr calls: $log"

# Never ready → refused, and refused sent:false. `agent start`'s claim is not a
# submit-time fact, and a payload into whatever IS there would be lost silently.
t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_GET_READY=false \
      bash "$HERDR_PROMPT" --agent hotline-f-2 --payload-file "$t/payload.md" \
        --call-id nonce-f2 --cwd "$t/target" --session s-f2 --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"never reported interactive_ready"* ]]
check "an agent that never becomes interactive-ready → refused, sent:FALSE (re-dial is safe)" $? \
  "out=$out"
! grep -q 'agent prompt' "$t/herdr.log" 2>/dev/null
check "…with nothing submitted at all" $? "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# BLOCKED before first contact: the likelier half of the live failure. A startup
# trust prompt IS interactive — the dialog takes keystrokes — so submitting there
# answers the gate and the work order never becomes a turn.
t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=blocked \
      bash "$HERDR_PROMPT" --agent hotline-f-3 --payload-file "$t/payload.md" \
        --call-id nonce-f3 --cwd "$t/target" --session s-f3 --first-contact 2>/dev/null)
[[ "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"blocked"* ]]
check "a callee BLOCKED before first contact → refused sent:false, not fed into the gate" $? \
  "out=$out"
[[ "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"herdr agent attach hotline-f-3"* ]]
check "…naming the attach command that shows what it is asking" $? "out=$out"
! grep -q 'agent prompt' "$t/herdr.log" 2>/dev/null
check "…and submitting nothing" $? "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# THE STARTUP TRUST DIALOG (claude-plugins-59ry). herdr reports a callee sitting on it
# as interactive_ready:true and NOT blocked — the dialog really does take keystrokes —
# so the readiness gate above passes it and the payload answers the dialog's default
# option, `No, exit`. Live-confirmed on CC 2.1.251 / herdr 0.8.0 in a fresh `git init`
# directory. Only a screen read catches this.

t=$(new_env)
trust_dialog_screen "$t/screen.txt" "$t/target"
printf '/hotline:hotline-ringing [CALL_ID: n-t1]\nthe work order\nmore of it\n' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SCREEN="$t/screen.txt" \
      bash "$HERDR_PROMPT" --agent hotline-t-1 --payload-file "$t/payload.md" \
        --call-id n-t1 --cwd "$t/target" --session s-t1 --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" ]]
check "a callee on the startup TRUST DIALOG → refused sent:FALSE, though herdr calls it ready" $? \
  "out=$out"
reason=$(jq -r '.reason' <<<"$out" 2>/dev/null)
[[ "$reason" == *"TRUST DIALOG"* && "$reason" == *"$t/target"* ]]
check "…naming the dialog and the cwd Claude Code has not trusted" $? "reason=$reason"
[[ "$reason" == *"No, exit"* && "$reason" == *"herdr agent attach hotline-t-1"* \
   && "$reason" == *"HOTLINE_DANGEROUSLY_SKIP_PERMISSIONS does not cover"* ]]
check "…what a submit would have answered, how to look, and that the skip flag is no fix" $? \
  "reason=$reason"
# REMEDY BEFORE DIAGNOSIS, as a convention: dial.sh no longer cuts a detail string
# (claude-plugins-e3xr, and a dial-level test below holds that), but the reader of a
# failed dial scans the front of it, and the first wording of this reason put the
# diagnosis there and buried every instruction (live-caught, claude-plugins-59ry).
[[ "${reason:0:300}" == *"$t/target"* && "${reason:0:300}" == *"trust that directory"* \
   && "${reason:0:300}" == *"re-dial"* ]]
check "…with the cwd and the remedy in the reason's first 300 characters, ahead of the diagnosis" $? \
  "first 300: ${reason:0:300}"
! grep -qE 'agent prompt|pane send-text' "$t/herdr.log" 2>/dev/null
check "…and writing nothing into the dialog" $? "herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The read is PRE-SUBMIT, which is the only place it can help.
t=$(new_env)
SID="herdr-trust-2"
NONCE="dd00ee11ff22aa33"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      bash "$HERDR_PROMPT" --agent hotline-t-2 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "an ordinary REPL screen is no obstacle: first contact still delivers" $? "out=$out"
log=$(tr -d '\\' < "$t/herdr.log")
READ_LINE=$(grep -n 'agent read' <<<"$log" | head -1 | cut -d: -f1)
SUBMIT_LINE=$(grep -n 'agent prompt' <<<"$log" | head -1 | cut -d: -f1)
[[ -n "$READ_LINE" && -n "$SUBMIT_LINE" && "$READ_LINE" -lt "$SUBMIT_LINE" ]]
check "…having read the screen BEFORE submitting anything" $? \
  "read=$READ_LINE submit=$SUBMIT_LINE herdr calls: $log"

# An unreadable screen is permission to proceed, not a refusal — the probe can prove a
# dialog is there, never that one is not, and a herdr whose `agent read` changes shape
# must not make delivery impossible.
t=$(new_env)
SID="herdr-trust-3"
NONCE="ee11ff22aa33bb44"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_READ_FAIL=1 \
      bash "$HERDR_PROMPT" --agent hotline-t-3 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "a screen that cannot be read proceeds (unproven, not impossible)" $? "out=$out"

# FIRST CONTACT ONLY, like the readiness gate beside it: a follow-up's agent has
# already taken a prompt and answered one, which no startup dialog survives.
t=$(new_env)
trust_dialog_screen "$t/screen.txt" "$t/target"
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SCREEN="$t/screen.txt" \
      bash "$HERDR_PROMPT" --agent hotline-t-4 --payload-file "$t/payload.md" \
        --call-id n-t4 --cwd "$t/target" --session s-t4 2>/dev/null)
[[ "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" ]] \
  && [[ "$(jq -r '.reason' <<<"$out" 2>/dev/null)" != *"TRUST DIALOG"* ]]
check "without --first-contact the trust-dialog gate does not refuse (the gate is the opening one)" $? \
  "out=$out herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# THE NARROW PANE, end to end. Same dialog, reflowed by a ~16-column pane, and it must
# refuse exactly the same way — this is the live-caught case the predicate's whitespace
# normalization exists for.
t=$(new_env)
trust_dialog_screen_wrapped "$t/screen.txt" "$t/target"
printf '/hotline:hotline-ringing [CALL_ID: n-t5]\nthe work order\nmore of it\n' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_SCREEN="$t/screen.txt" \
      bash "$HERDR_PROMPT" --agent hotline-t-5 --payload-file "$t/payload.md" \
        --call-id n-t5 --cwd "$t/target" --session s-t5 --first-contact 2>/dev/null)
[[ "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "false" \
   && "$(jq -r '.reason' <<<"$out" 2>/dev/null)" == *"TRUST DIALOG"* ]]
check "a NARROW pane's wrapped trust dialog is refused too (no raw substring survives it)" $? \
  "out=$out"
! grep -qE 'agent prompt|pane send-text' "$t/herdr.log" 2>/dev/null
check "…writing nothing into it either" $? "herdr calls: $(tr -d '\\' < "$t/herdr.log")"
# The fixture has to be genuinely wrapped, or the case above proves nothing.
! grep -qF 'I trust this folder' "$t/screen.txt" && ! grep -qF 'Quick safety check' "$t/screen.txt"
check "…and the fixture really does break every wording across lines" $? \
  "screen: $(cat "$t/screen.txt")"
# `--source recent`, not `visible`: a narrow pane's VIEWPORT clips the top of a wrapped
# dialog, so the wording can be off-screen entirely (measured live at ~16 columns).
grep -q 'agent read hotline-t-5 --source recent' <(tr -d '\\' < "$t/herdr.log")
check "…read from --source recent, which carries the whole dialog at any width" $? \
  "herdr calls: $(tr -d '\\' < "$t/herdr.log")"

# The predicate itself: the older wording of the same dialog must still fire, because a
# false negative kills the callee while a false positive only costs a refusal.
source "$HOTLINE_DIR/scripts/repl-state.sh"
# Its own full-width fixture: $t/screen.txt belongs to the case above, and reading that
# one here would quietly test the WRAPPED text under the unwrapped label.
trust_dialog_screen "$t/fullwidth.txt" /private/tmp/x
repl_trust_dialog_present "$(cat "$t/fullwidth.txt")" \
  && pass "trust dialog: the shipped CC 2.1.251 wording" \
  || fail "trust dialog: the shipped CC 2.1.251 wording"
repl_trust_dialog_present ' Do you trust the files in this folder?
 ❯ 1. Yes, proceed
   2. No, exit' \
  && pass "trust dialog: the older 'Do you trust the files in this folder?' wording" \
  || fail "trust dialog: the older 'Do you trust the files in this folder?' wording"
! repl_trust_dialog_present "$(printf '\xe2\x9d\xaf\xc2\xa0\n  what would you like me to do?\n')" \
  && pass "trust dialog: an ordinary idle REPL is not one" \
  || fail "trust dialog: an ordinary idle REPL is not one"
! repl_trust_dialog_present "" \
  && pass "trust dialog: an empty capture is not one" \
  || fail "trust dialog: an empty capture is not one"
trust_dialog_screen_wrapped "$t/wrapped.txt" /private/tmp/x
repl_trust_dialog_present "$(cat "$t/wrapped.txt")" \
  && pass "trust dialog: the wording reflowed across lines by a narrow pane" \
  || fail "trust dialog: the wording reflowed across lines by a narrow pane"

# An ABSENT interactive_ready must not make delivery impossible — only unproven. A
# herdr that stops reporting the field would otherwise block every first contact.
t=$(new_env)
SID="herdr-first-4"
NONCE="dd44ee55ff66aa77"
TRANS="$t/home/.claude/projects/$(encode_cwd "$t/target")/$SID.jsonl"
printf '[CALL_ID: %s]\nwork\n' "$NONCE" > "$t/payload.md"
printf '%s' "$SID" > "$t/state/session_id"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_TRANSCRIPT="$TRANS" \
      HERDR_STUB_GET_READY=omit \
      bash "$HERDR_PROMPT" --agent hotline-f-4 --payload-file "$t/payload.md" \
        --call-id "$NONCE" --cwd "$t/target" --session "$SID" --first-contact 2>/dev/null)
[[ "$(jq -r '.delivered' <<<"$out" 2>/dev/null)" == "true" ]]
check "an absent interactive_ready is permission to proceed, not a refusal" $? "out=$out"

# The gate is FIRST CONTACT ONLY. A follow-up's agent has already taken a prompt and
# answered one, which outranks any probe — and its refusals belong to the reuse
# script, where the caller can still fall back.
t=$(new_env)
printf 'x' > "$t/payload.md"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_GET_READY=false \
      bash "$HERDR_PROMPT" --agent hotline-f-5 --payload-file "$t/payload.md" \
        --call-id nonce-f5 --cwd "$t/target" --session s-f5 2>/dev/null)
[[ "$(jq -r '.sent' <<<"$out" 2>/dev/null)" == "true" ]]
check "without --first-contact the readiness gate is skipped (a follow-up is already proven)" $? \
  "out=$out"

# ===========================================================================
echo ""
echo "4. The waiters' herdr branch:"
# ===========================================================================

# --- wait-for-session ------------------------------------------------------
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-w-1 "herdr-sess" "n0001" "$t/target"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" \
      bash "$WAIT_SESSION" "$cd_path" --timeout 5 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 && "$out" == "herdr-sess" ]]
check "wait-for-session (herdr) returns the id the launcher already wrote" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"
[[ ! -s "$t/cmux.log" ]]
check "…without a single cmux call" $? "cmux calls: $(cat "$t/cmux.log" 2>/dev/null)"
# session-cache.sh keys its connections by the REALPATH of the target.
REG="$t/home/.agents-hotline/sessions/caller-77.json"
[[ -s "$REG" ]] \
  && [[ "$(jq -r --arg t "$(cd "$t/target" && pwd -P)" '.connections[$t].surface_ref' \
            "$REG" 2>/dev/null)" == "hotline-w-1" ]]
check "…and registers the call with the AGENT NAME as the opaque host handle" $? \
  "registry: $(cat "$t/home/.agents-hotline/sessions/caller-77.json" 2>/dev/null)"

# The launcher-bug verdict: no agent name AND no error either. Nothing here says
# what went wrong, so the missing handle IS the diagnosis. The case below stages
# the same missing handle WITH the launcher's error beside it, and the two must
# reach opposite verdicts — that is the whole point of the ordering they pin.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-w-2 "s" "n" "$t/target"
rm -f "$cd_path/herdr_agent.txt"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" bash "$WAIT_SESSION" "$cd_path" --timeout 3 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'launcher bug' "$t/err.txt"
check "a herdr call dir with no agent name and no error fails loudly as a launcher bug" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

# Staged the way fail_async ACTUALLY leaves the dir: herdr-call-async.sh writes
# herdr_agent.txt only after `agent start` succeeds, so a start that failed leaves
# error.txt + done and NO agent name. A fixture that kept the agent name modelled a
# state the launcher never produces, and so could not see the missing-handle guard
# firing ahead of the early-fail check and reporting herdr's own diagnostic — an
# agent_pane_busy among them — as a hotline launcher bug. (claude-plugins-r465.8: a
# fixture has to model the state the bug destroys.)
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-w-3 "s" "n" "$t/target"
rm -f "$cd_path/session_id.txt" "$cd_path/herdr_agent.txt"
echo '{"error":"herdr agent start failed in pane w1:p9 after 4 attempt(s): agent_pane_busy"}' > "$cd_path/error.txt"
touch "$cd_path/done"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" bash "$WAIT_SESSION" "$cd_path" --timeout 3 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'agent_pane_busy' "$t/err.txt"
check "a launcher failure keeps ITS diagnostic, not the missing-handle guard's" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
! grep -q 'launcher bug' "$t/err.txt"
check "…so the caller is never told 'launcher bug' about herdr's own refusal" $? \
  "stderr=$(cat "$t/err.txt")"

# The earliest failure of all: the pane split itself was refused, so the dir has
# neither an agent name nor a pane. Same verdict, and it is the shape the
# recovery advice in the guard's message would be most wrong about.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-w-4 "s" "n" "$t/target"
rm -f "$cd_path/session_id.txt" "$cd_path/herdr_agent.txt" "$cd_path/herdr_pane.txt"
echo '{"error":"herdr pane split from w1:p1 failed: pane_not_found"}' > "$cd_path/error.txt"
touch "$cd_path/done"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" bash "$WAIT_SESSION" "$cd_path" --timeout 3 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'pane_not_found' "$t/err.txt" && ! grep -q 'launcher bug' "$t/err.txt"
check "a refused pane split is reported as herdr said it, not as a missing handle" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

# --- wait-for-response ----------------------------------------------------
t=$(new_env)
NONCE="ff00aa11bb22cc33"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-1 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" WORK_COMPLETE "the answer is 42"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" HERDR_STUB_AGENT_ANY=1 \
      HOTLINE_POLL_SLEEP=0 bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 && "$(jq -r '.response' <<<"$out" 2>/dev/null)" == *"the answer is 42"* ]]
check "wait-for-response (herdr) extracts the answer via transcript-extract.sh" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"
[[ "$(jq -r '.session_id' <<<"$out" 2>/dev/null)" == "herdr-sess" ]]
check "…reporting the callee's CLAUDE session id, not a herdr handle" $? "out=$out"
[[ ! -s "$t/cmux.log" ]]
check "…with no cmux call anywhere in it" $? "cmux calls: $(cat "$t/cmux.log" 2>/dev/null)"
! grep -q 'pane close' "$t/herdr.log" 2>/dev/null
check "…and nothing is closed: the agent outlives the call (that is why herdr exists)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# --- superseded by the caller's own follow-up → exit 8, agent untouched ------
# The herdr twin of wait-for-response_test.sh's supersede cases: dial.sh's marker
# plus the follow-up's prompt reaching the callee ends the wait, naming the
# follow-up's call dir, while the agent sits `working` on the follow-up's turn.
# The marker alone (follow-up still queued) does not: the old turn may still answer.
t=$(new_env)
NONCE="ff00aa11bb22cc44"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-8q "herdr-sess" "$NONCE" "$t/target"
HTP="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$HTP" "$NONCE" "" "working on it"
jq -n --arg d "$t/next-call" '{call_dir:$d, call_id:"nextnonce0000001"}' > "$cd_path/superseded_by.json"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" HERDR_STUB_AGENT_ANY=1 \
      HERDR_STUB_STATUS=working HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 8 2>"$t/err.txt"); rc=$?
[[ $rc -ne 8 ]] && ! grep -q Superseded "$t/err.txt"
check "wait-for-response (herdr) does not exit 8 while the follow-up is only queued" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-8 "herdr-sess" "$NONCE" "$t/target"
HTP="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$HTP" "$NONCE" "" "working on it"
printf '%s\n' '{"type":"user","isSidechain":false,"sessionId":"herdr-sess","message":{"content":"/hotline:hotline-ringing [CALL_ID: nextnonce0000001] [FOLLOW_UP] one more thing"}}' >> "$HTP"
jq -n --arg d "$t/next-call" '{call_dir:$d, call_id:"nextnonce0000001"}' > "$cd_path/superseded_by.json"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" HERDR_STUB_AGENT_ANY=1 \
      HERDR_STUB_STATUS=working HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 8 ]] && grep -q "$t/next-call" "$t/err.txt" && grep -q nextnonce0000001 "$t/err.txt"
check "wait-for-response (herdr) exits 8 on a supersede marker, naming the follow-up" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
! grep -q 'pane close' "$t/herdr.log" 2>/dev/null
check "…and closes nothing: the follow-up is running in that agent" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# --- a herdr call dir NEVER file-watches to timeout (claude-plugins-r6jj) ----
# transport.sh accepts 'herdr' and this branch handles it, but the two are separate
# decisions, and the gap between them fails silently: a herdr dir that fell through
# to the host-handle inference has no handle to find, so it would take the headless
# file-watch path and poll a `done` nobody writes for the whole 1800s budget.
#
# Told apart by the failure they produce. The herdr branch names the agent and gives
# up inside FILE_GRACE; the file-watch path can only ever say "Timed out waiting for
# response", and only after the budget is gone. The generous --timeout is the point:
# the file-watch path would still be sleeping.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r6jj-a "herdr-sess" "n0r6jj" "$t/target"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" HERDR_STUB_AGENT_ANY=1 \
      HOTLINE_POLL_SLEEP=0 bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 \
      2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'hotline-r6jj-a' "$t/err.txt"
check "a herdr call dir with no host handle fails as herdr, naming the agent" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"
! grep -q 'Timed out waiting for response' "$t/err.txt"
check "…never as the headless file-watch, which would sit on \`done\` for the budget" $? \
  "stderr=$(cat "$t/err.txt")"
[[ ! -s "$t/cmux.log" ]]
check "…and asks cmux nothing on the way out" $? \
  "cmux calls: $(cat "$t/cmux.log" 2>/dev/null)"

# The other half of the same gap: WITH a handle present the inference reads cmux, so
# a stale one must not be able to pull a herdr call onto the cmux path.
#
# Both paths read the transcript first, so a finished call cannot tell them apart.
# An UNFINISHED one can: the gate is what differs. herdr blocks on `herdr agent
# wait`; the cmux path asks cmux about the callee's screen and input box. So the
# transcript below carries the nonce with no terminal STATUS, and the evidence is
# which CLI got asked.
t=$(new_env)
NONCE="d00dd00dd00dd00d"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r6jj-b "herdr-sess" "$NONCE" "$t/target"
echo "workspace:99" > "$cd_path/workspace_ref.txt"
echo "/tmp/hotline-launch-FAKE-$$" > "$cd_path/launch_script.txt"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "still working"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" CMUX_LOG="$t/cmux.log" HERDR_STUB_AGENT_ANY=1 \
      HERDR_STUB_STATUS=working HOTLINE_POLL_SLEEP=0 \
      HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 6 2>"$t/err.txt"); rc=$?
grep -q 'agent wait hotline-r6jj-b' <(tr -d '\\' < "$t/herdr.log")
check "a stale cmux handle never diverts a herdr call off the \`agent wait\` gate" $? \
  "rc=$rc herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"
[[ ! -s "$t/cmux.log" ]]
check "…and cmux is asked nothing about a herdr callee's screen" $? \
  "cmux calls: $(cat "$t/cmux.log" 2>/dev/null)"

# The answer was already on disk, so the gate must not have been the thing that
# decided anything — but when it IS reached it must ask for the settled SET.
# `--until idle` alone would hang forever on a hotline callee: herdr reports an
# unfocused finished agent as `done`, not `idle`.
# --- the live-caught blocker: cwd.txt in one spelling, transcript in the other ---
# Delivery has always tried BOTH spellings of the callee's cwd; the wait derived only
# the literal one. Live consequence on a real callee under /tmp/herdr-live-smoke:
# `herdr-prompt.sh` confirmed the nonce, then the wait exited 1 with "the prompt never
# reached the agent" while STATUS: WORK_COMPLETE sat in the realpath-encoded
# transcript. Every fixture above uses an already-canonical path, which is exactly why
# none of them could see it.
t=$(new_env)
NONCE="cafe1234beef5678"
LINKED_CWD="$t/symlinked-target"
ln -s "$t/target" "$LINKED_CWD"
cd_path="$t/call"
# cwd.txt holds the SYMLINKED path — what an older call dir, or a hand-staged one,
# carries. The callee wrote its transcript under the REALPATH encoding, as Claude Code
# always does.
stage_herdr_dir "$cd_path" hotline-r-link "herdr-sess" "$NONCE" "$LINKED_CWD"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$(cd "$t/target" && pwd -P)")/herdr-sess.jsonl" \
  "$NONCE" WORK_COMPLETE "the symlinked answer"
[[ ! -f "$t/home/.claude/projects/$(encode_cwd "$LINKED_CWD")/herdr-sess.jsonl" ]]
check "the fixture really has NO transcript under the literal cwd spelling (guards the guard)" $? \
  "literal-spelling path exists, so this case would pass without the fix"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 && "$(jq -r '.response' <<<"$out" 2>/dev/null)" == *"the symlinked answer"* ]]
check "a symlinked cwd.txt still finds the REALPATH-encoded transcript (live-caught blocker)" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"

# And the launcher's half of the same fix: cwd.txt is canonicalized at write time, so
# the two spellings normally coincide by construction rather than by search.
t=$(new_env)
ln -s "$t/target" "$t/linked"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_PANE_ID="w1:p1" \
      bash "$HERDR_ASYNC" --cwd "$t/linked" --prompt "hi" 2>"$t/err.txt")
cd_path=$(jq -r '.call_dir // empty' <<<"$out" 2>/dev/null)
[[ "$(cat "$cd_path/cwd.txt" 2>/dev/null)" == "$(cd "$t/target" && pwd -P)" ]]
check "the launcher canonicalizes cwd.txt, so every consumer derives the encoding the callee uses" $? \
  "cwd.txt='$(cat "$cd_path/cwd.txt" 2>/dev/null)' want='$(cd "$t/target" && pwd -P)'"
grep -q -- "--cwd $(cd "$t/target" && pwd -P) " <(tr -d '\\' < "$t/herdr.log")
check "…and splits the pane in that same canonical cwd, so the callee resolves there" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

t=$(new_env)
NONCE="1122334455667788"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-2 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "still working"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=working \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 6 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "WORK_IN_PROGRESS keeps waiting, then times out (never a false completion)" $? \
  "rc=$rc out=$out error=$(cat "$cd_path/error.txt" 2>/dev/null)"
grep -q 'agent wait hotline-r-2 --until idle --until done --until blocked' \
  <(tr -d '\\' < "$t/herdr.log")
check "…gating on the settled SET (idle+done+blocked), never on idle alone" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"
[[ -s "$cd_path/waiter_timeout.txt" ]]
check "…and marks the budget resumable, so re-running gets a fresh one" $? \
  "call_dir: $(ls "$cd_path" | tr '\n' ' ')"

t=$(new_env)
NONCE="aaaabbbbccccdddd"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-3 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" AWAITING_REVIEW "step 1 of 3 done"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 4 && "$(jq -r '.awaiting_review' <<<"$out" 2>/dev/null)" == "true" ]]
check "AWAITING_REVIEW → exit 4 with the same additive marker as cmux" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"

# BLOCKED is the shape that sat out HOTLINE_STALL_SECONDS: the callee settles idle
# with its question in the transcript. The stall window is left at its 600s default,
# so only recognizing the STATUS can make this return inside the 10s budget.
t=$(new_env)
NONCE="b10cb10cb10cb10c"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-3b "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" BLOCKED "which schema should it target?"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 7 && "$(jq -r '.blocked' <<<"$out" 2>/dev/null)" == "true" \
   && "$(jq -r '.response' <<<"$out" 2>/dev/null)" == "which schema should it target?" ]]
check "BLOCKED → exit 7 with the question and blocked:true, not a stall" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"
[[ -f "$cd_path/done" && "$(jq -r '.blocked' "$cd_path/response.json" 2>/dev/null)" == "true" ]]
check "…and writes response.json + done like any resolved wait" $? \
  "call_dir: $(ls "$cd_path" | tr '\n' ' ')"

t=$(new_env)
NONCE="9999888877776666"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-4 "herdr-sess" "$NONCE" "$t/target"
TR="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$TR" "$NONCE" "" "on it"
printf '{"type":"user","sessionId":"herdr-sess","message":{"content":"actually do the migration instead"}}\n' >> "$TR"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 3 ]] && grep -q 'reassigned mid-call' "$t/err.txt"
check "a preempted callee → exit 3, naming the preempting prompt" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
# herdr used to exit 3 on FIRST sight of the interjection, so one note typed into a
# remote callee ended the wait on a live work order. It must open the same grace
# window cmux does — the 10s budget above expired inside the 180s default window.
grep -q 'waiting 180s for a STATUS naming' "$t/err.txt"
check "…after opening the preempt grace window, not on first sight" $? \
  "stderr=$(cat "$t/err.txt")"

# Exit 3 is resumable: the interjection was the caller's own side note, the callee
# finishes the original order, and a re-run on the same call_dir reads the answer.
printf '{"type":"assistant","isSidechain":false,"sessionId":"herdr-sess","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"noted.\\nall done\\nSTATUS: WORK_COMPLETE call_id=%s"}]}}\n' "$NONCE" >> "$TR"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 ]] && jq -e '.response | contains("all done")' <<<"$out" >/dev/null 2>&1
check "a re-run after exit 3 resumes the wait and reads the late answer" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"


# A call dir with no agent name is still a launcher bug — but the ANSWER may already
# be on disk, and refusing to look because the GATE is missing throws away a finished
# work order. So the transcript is read first, and the loud refusal happens only at
# the point of actually needing the gate.
t=$(new_env)
NONCE="d0d0d0d0e1e1e1e1"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-noagent "herdr-sess" "$NONCE" "$t/target"
rm -f "$cd_path/herdr_agent.txt"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" WORK_COMPLETE "answered before the handle went missing"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 10 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 && "$(jq -r '.response' <<<"$out" 2>/dev/null)" == *"answered before the handle went missing"* ]]
check "no agent name but an answer on disk → the answer, not a launcher-bug error" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"

# …and with nothing on disk to salvage, it still fails loudly rather than degrading
# into a bare file poll that would sit out the whole budget.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-noagent2 "herdr-sess" "n-na2" "$t/target"
rm -f "$cd_path/herdr_agent.txt"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "n-na2" "" "still working"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'no herdr_agent.txt' "$t/err.txt" && grep -q 'launcher bug' "$t/err.txt"
check "…and with no answer on disk it still fails loudly as a launcher bug" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-5 "herdr-sess" "n5" "$t/target"
rm -f "$cd_path/cwd.txt"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 5 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'no screen fallback' "$t/err.txt" \
  && grep -q 'cwd.txt=MISSING' "$t/err.txt"
check "no derivable transcript → a hard stop that names the MISSING input" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
[[ ! -s "$t/herdr.log" ]]
check "…decided before any herdr call (there is no weaker tier to try)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

t=$(new_env)
NONCE="5555444433332222"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-6 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "started, then died"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_GONE=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -ne 0 ]] && grep -q 'exited before answering' "$t/err.txt"
check "an agent that vanished mid-call fails FAST instead of sitting out the budget" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-r-7 "herdr-sess" "n7" "$t/target"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HOTLINE_POLL_SLEEP=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 30 2>"$t/err.txt"); rc=$?
# The message names EVERY derived candidate, not one path: naming a single path is
# how it once asserted "the prompt never reached the agent" about a callee whose
# finished answer was in the other spelling.
[[ $rc -ne 0 ]] && grep -q 'No transcript after' "$t/err.txt" \
  && grep -q 'at any derived path' "$t/err.txt"
check "a transcript that never appears is reported as 'the prompt never landed', naming every candidate" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

# ===========================================================================
echo ""
echo "7. Blocked-state reporting — a human is needed, not more time:"
# ===========================================================================
# herdr reports `blocked` natively: the callee is waiting on INPUT (a permission
# gate, or a genuine question). Spending the full 30-minute budget on that and then
# calling it a timeout sends a reader hunting a slow work order instead of a dialog
# box. It is NOT a new terminal STATUS — the protocol is untouched; the LIFECYCLE
# is saying why no STATUS is coming.

t=$(new_env)
NONCE="b10cked0000aaaa1"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-blk-1 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "reading the repo"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=blocked \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 5 ]]
check "a blocked settle with no terminal STATUS → exit 5, its own outcome" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
grep -q 'waiting on INPUT' "$t/err.txt" && grep -q 'agent attach hotline-blk-1' "$t/err.txt"
check "…saying it is waiting on input and how to look at it" $? "stderr=$(cat "$t/err.txt")"
! grep -qi 'timed out' "$t/err.txt"
check "…and never calling it a timeout" $? "stderr=$(cat "$t/err.txt")"
[[ -s "$cd_path/waiter_timeout.txt" ]] && grep -q 'settle=blocked' "$cd_path/waiter_timeout.txt"
check "…marked RESUMABLE, so re-running after a human unblocks it reads the answer" $? \
  "marker=$(cat "$cd_path/waiter_timeout.txt" 2>/dev/null)"
! grep -q 'pane close' "$t/herdr.log" 2>/dev/null
check "…leaving the agent live (it is mid-question; closing it would end the call)" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# The answer outranks the lifecycle. A callee that emits its terminal STATUS and
# then blocks on the NEXT thing it wants to do has answered us.
t=$(new_env)
NONCE="b10cked0000aaaa2"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-blk-2 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" WORK_COMPLETE "done, and now asking about something else"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=blocked \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 30 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 && "$(jq -r '.response' <<<"$out" 2>/dev/null)" == *"done, and now asking"* ]]
check "a blocked agent that ALREADY answered still exits 0 with the answer" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"

# A blocked callee with no transcript at all is still blocked, and that is the more
# useful thing to say than "the prompt never reached the agent" — a gate raised
# before the callee could record anything looks identical to a lost delivery.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-blk-3 "herdr-sess" "n-blk3" "$t/target"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=blocked \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 5 ]] && grep -q 'waiting on INPUT' "$t/err.txt"
check "blocked with no transcript reports the block, not a phantom delivery failure" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"

# …but that path confirms too, like every other one that ends a call on `blocked`.
# It used to act on a SINGLE read — the one exception, and the reason the documented
# "always re-probed" promise was not actually true (claude-plugins-7wze.13). A blink
# refuted here now reports what the confirming probe found instead.
t=$(new_env)
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-blk-5 "herdr-sess" "n-blk5" "$t/target"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_BLOCKED_ONCE=1 \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'No transcript after' "$t/err.txt" \
  && ! grep -q 'waiting on INPUT' "$t/err.txt"
check "a blocked BLINK with no transcript is NOT reported as blocked (the probe refuted it)" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
[[ "$(grep -c 'agent get hotline-blk-5' <(tr -d '\\' < "$t/herdr.log"))" -ge 2 ]]
check "…because the no-transcript path re-probes now, like every other blocked exit" $? \
  "herdr calls: $(cat "$t/herdr.log" 2>/dev/null)"

# A blocked BLINK is not a verdict: the state is re-probed before the call ends, so
# a gate that cleared itself leaves the wait running.
t=$(new_env)
NONCE="b10cked0000aaaa4"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-blk-4 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "still working"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=working \
      HERDR_STUB_WAIT_STATUS=blocked \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 6 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "a blocked settle the confirming probe does not reproduce keeps waiting" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# ===========================================================================
echo ""
echo "8. Stalled turns — idle, no STATUS, and nothing coming (claude-plugins-vw0f):"
# ===========================================================================
# A callee whose turn dies on an API error settles `idle` with no STATUS. The
# waiter used to spend its whole budget on that and call it "slower than the
# budget". The transcript says the turn ended; exit 6 says so and names the resume.

API_ERR_ROW='{"type":"assistant","isSidechain":false,"isApiErrorMessage":true,"error":"server_error","message":{"model":"<synthetic>","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error: Connection lost mid-response. The response above may be incomplete."}]}}'

t=$(new_env)
NONCE="5ta11ed00000aaa1"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-1 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "committed the spec"
printf '%s\n' "$API_ERR_ROW" >> "$tf"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 14400 2>"$t/err.txt"); rc=$?
[[ $rc -eq 6 ]] && grep -q 'two settled reads' "$cd_path/error.txt" 
check "idle after an API-error row on two settled reads, no STATUS → exit 6 at once, not the 14400s budget" $? \
  "rc=$rc stderr=$(cat "$t/err.txt")"
grep -q 'API error' "$cd_path/error.txt" && grep -q 'follow-up dial' "$cd_path/error.txt" \
  && grep -q "$t/target" "$cd_path/error.txt" && grep -q 'hotline-stl-1' "$cd_path/error.txt"
check "…error.txt names the condition and the resume move (follow-up dial, same target, same agent)" $? \
  "error=$(cat "$cd_path/error.txt" 2>/dev/null)"
! grep -qi 'timed out\|slower than the budget' "$cd_path/error.txt"
check "…and never calls it a timeout" $? "error=$(cat "$cd_path/error.txt" 2>/dev/null)"
grep -q 'settle=stalled' "$cd_path/waiter_timeout.txt" 2>/dev/null
check "…marked RESUMABLE (re-running reads a later answer instead of replaying this)" $? \
  "marker=$(cat "$cd_path/waiter_timeout.txt" 2>/dev/null)"

# An API error from a PREVIOUS turn is not this turn's verdict: the row must come
# after our nonce. Quiet window off, so only the budget can end this wait.
t=$(new_env)
NONCE="5ta11ed00000aaa2"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-2 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$t/pre.jsonl" "$NONCE" "" "working on it"
mkdir -p "$(dirname "$tf")"
{ printf '%s\n' "$API_ERR_ROW"; cat "$t/pre.jsonl"; } > "$tf"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 8 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "an API-error row BEFORE our nonce does not stall this call" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# The quiet window: settled idle, transcript unchanged, no API error row.
t=$(new_env)
NONCE="5ta11ed00000aaa3"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-3 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "ended the turn without a STATUS"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=6 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 6 ]] && grep -q 'unchanged transcript' "$cd_path/error.txt" \
  && grep -q 'HOTLINE_STALL_SECONDS=6' "$cd_path/error.txt"
check "idle with an unchanged transcript past HOTLINE_STALL_SECONDS → exit 6 naming the window" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# HOTLINE_STALL_SECONDS=0 disables the quiet window: the old timeout path is intact.
t=$(new_env)
NONCE="5ta11ed00000aaa4"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-4 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "still going"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 8 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "HOTLINE_STALL_SECONDS=0 turns the quiet window off (exit 1 timeout, as before)" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# A WORKING callee is never quiet-stalled, however long its transcript sits still
# (one long tool call writes nothing until it returns).
t=$(new_env)
NONCE="5ta11ed00000aaa5"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-5 "herdr-sess" "$NONCE" "$t/target"
transcript_with "$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl" \
  "$NONCE" "" "running a long build"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=working \
      HERDR_STUB_WAIT_STATUS=working \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=6 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 12 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "a 'working' callee with a still transcript is not stalled (only settled states count)" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# Exit 6 is resumable: a STATUS written after it is read by a re-run on the same
# call_dir, not replayed as the stall.
t=$(new_env)
NONCE="5ta11ed00000aaa6"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-6 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "committed the spec"
printf '%s\n' "$API_ERR_ROW" >> "$tf"
stall_env=(PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log"
           HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle
           HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0)
env "${stall_env[@]}" bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 >/dev/null 2>&1; rc1=$?
printf '{"type":"assistant","isSidechain":false,"sessionId":"herdr-sess","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id=%s\\nfinished after the nudge\\nSTATUS: WORK_COMPLETE call_id=%s"}]}}\n' \
  "$NONCE" "$NONCE" >> "$tf"
out=$(env "${stall_env[@]}" bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc1 -eq 6 && $rc -eq 0 ]] && grep -q 'finished after the nudge' <<<"$out"
check "re-run on the same call_dir after exit 6 reads a later STATUS → exit 0" $? \
  "rc1=$rc1 rc=$rc out=$out stderr=$(cat "$t/err.txt")"

# One API-error read is not a verdict: Claude Code can auto-continue seconds after
# the error row. Here the callee writes its answer between the two settled reads
# (the stub's first `agent get` after an `agent wait` is the confirming read).
t=$(new_env)
NONCE="5ta11ed00000aaa7"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-7 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "committed the spec"
printf '%s\n' "$API_ERR_ROW" >> "$tf"
printf '{"type":"assistant","isSidechain":false,"sessionId":"herdr-sess","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"STATUS: WORK_IN_PROGRESS call_id=%s\\nauto-continued past the error\\nSTATUS: WORK_COMPLETE call_id=%s"}]}}\n' \
  "$NONCE" "$NONCE" > "$t/continued.jsonl"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HERDR_STUB_WAIT_HOOK='touch "$HERDR_STATE/waited"' \
      HERDR_STUB_GET_HOOK="[[ -f \"\$HERDR_STATE/waited\" && ! -f \"\$HERDR_STATE/grew\" ]] && { touch \"\$HERDR_STATE/grew\"; cat '$t/continued.jsonl' >> '$tf'; }; true" \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 600 2>"$t/err.txt"); rc=$?
[[ $rc -eq 0 ]] && grep -q 'auto-continued past the error' <<<"$out" && [[ -f "$t/state/grew" ]]
check "an API-error row the turn continues past before the second settled read does not exit 6" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt") error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# Idle, but the transcript grows between reads: not quiet, so only the budget ends it.
t=$(new_env)
NONCE="5ta11ed00000aaa8"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-8 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "working through it"
printf '{"type":"attachment","isSidechain":false}\n' > "$t/row.jsonl"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HERDR_STUB_WAIT_HOOK="cat '$t/row.jsonl' >> '$tf'" \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=6 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 12 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "idle with a GROWING transcript is not quiet-stalled (growth resets the window)" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# Idle, main transcript flat, but its Agent subagents' transcripts growing: the
# callee ended its turn to wait on them, and that is activity.
t=$(new_env)
NONCE="5ta11ed00000aaa9"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-9 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "waiting on my subagents"
mkdir -p "${tf%.jsonl}/subagents"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=idle \
      HERDR_STUB_WAIT_HOOK="echo '{}' >> '${tf%.jsonl}/subagents/agent-a1.jsonl'" \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_STALL_SECONDS=6 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 12 2>"$t/err.txt"); rc=$?
[[ $rc -eq 1 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "idle with growing subagent transcripts is not quiet-stalled" $? \
  "rc=$rc error=$(cat "$cd_path/error.txt" 2>/dev/null)"

# A flapping callee: the gate settles `idle` on an API-error row every tick, but the
# confirming read finds it `working`, so every settle is refuted. The settle is
# charged to the budget: at 2s tick + 1 charged settle tick, a 12s budget is 4
# gate waits; uncharged, it would be 6.
t=$(new_env)
NONCE="5ta11ed0000aaa10"
cd_path="$t/call"
stage_herdr_dir "$cd_path" hotline-stl-10 "herdr-sess" "$NONCE" "$t/target"
tf="$t/home/.claude/projects/$(encode_cwd "$t/target")/herdr-sess.jsonl"
transcript_with "$tf" "$NONCE" "" "committed the spec"
printf '%s\n' "$API_ERR_ROW" >> "$tf"
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HERDR_LOG="$t/herdr.log" \
      HERDR_STATE="$t/state" HERDR_STUB_AGENT_ANY=1 HERDR_STUB_STATUS=working \
      HERDR_STUB_WAIT_STATUS=idle \
      HOTLINE_POLL_SLEEP=0 HOTLINE_HERDR_WAIT_SLICE_MS=50 HOTLINE_HERDR_STALL_SETTLE=0.1 \
      HOTLINE_STALL_SECONDS=0 \
      bash "$WAIT_RESPONSE" "$cd_path" --timeout 12 2>"$t/err.txt"); rc=$?
waits=$(grep -c '^agent wait ' "$t/herdr.log")
[[ $rc -eq 1 && $waits -le 4 ]] && grep -q 'Timed out' "$cd_path/error.txt"
check "refuted API-error settles are charged to the budget (flapping callee still times out on time)" $? \
  "rc=$rc waits=$waits error=$(cat "$cd_path/error.txt" 2>/dev/null)"

herdr_suite_finish
