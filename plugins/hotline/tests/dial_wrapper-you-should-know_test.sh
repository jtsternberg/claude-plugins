#!/usr/bin/env bash
# =============================================================================
# dial.sh wrapper regression tests — a follow-up dial relays the previous
# exchange's late "You should know" note (scripts/you-should-know.sh, ysk_late).
#
# One shard of the dial_wrapper suite; the stubs and scratch-env helpers live in
# lib/dial-wrapper-harness.sh. Every case runs a cmux surface-reuse follow-up
# (section 5 of the follow-up shard) against a scratch HOME and a fixture store.
# =============================================================================
set -u
FAKE_CLAUDE_PID=990007
# shellcheck source=lib/dial-wrapper-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dial-wrapper-harness.sh"

echo "dial.sh follow-up: late You-should-know notes:"

SID=55555555-5555-4555-8555-555555555555
STORE_NAME=cc-plugin-you-should-know_builtin-a.json

# A copy of the plugin whose cmux-paste.sh first records whether the previous
# exchange's note was already collected, then replaces the store's note the way a
# delivered prompt can (a newer note, or the second prompt's wipe), then delivers.
make_wiping_paste() {  # make_wiping_paste <scratch> <prev-call-dir> → dial.sh path
  local root="$1/plugin" d
  mkdir -p "$root"
  cp -R "$HOTLINE_DIR/scripts" "$HOTLINE_DIR/skills" "$root/"
  d="$root/skills/dial/scripts"
  mv "$d/cmux-paste.sh" "$d/cmux-paste.real.sh"
  cat > "$d/cmux-paste.sh" <<EOF
#!/usr/bin/env bash
if [[ -s "$2/you_should_know.jsonl" ]]; then echo yes; else echo no; fi >> "$1/collected_at_paste"
printf '%s\n' '{"sessions":[{"id":"$SID","view":{"kind":"explained"}}]}' > "$1/home/.claude/plugins/store/$STORE_NAME"
exec bash "$d/cmux-paste.real.sh" "\$@"
EOF
  chmod +x "$d/cmux-paste.sh"
  echo "$d/dial.sh"
}

# A finished previous exchange: its waiter returned, its seed a minute back.
prev_exchange() {  # prev_exchange <scratch> → call dir
  local d="$1/prev-call"
  mkdir -p "$d"
  printf '%s\n' "$(( ($(date +%s) - 60) * 1000 ))" > "$d/you_should_know_since.txt"
  echo "$SID" > "$d/session_id.txt"
  jq -nc --arg s "$SID" '{session_id:$s, response:"done"}' > "$d/response.json"
  touch "$d/done"
  echo "$d"
}

offer() {  # offer <scratch> <shownAt-ms> <line>
  mkdir -p "$1/home/.claude/plugins/store"
  jq -nc --arg s "$SID" --argjson at "$2" --arg l "$3" '{looksToSkip:0, typedPastInARow:0,
    sessions:[{id:$s, tag:"Heads up", view:{kind:"offer", line:$l, explanation:"why", shownAt:$at}}]}' \
    > "$1/home/.claude/plugins/store/$STORE_NAME"
}

follow_up() {  # follow_up <scratch> <dial.sh> <prev-call-dir> → $out, $rc, $call_dir
  local t="$1"
  printf 'some earlier output\n\xe2\x9d\xaf\xc2\xa0\n' > "$t/screen.txt"
  HOME="$t/home" bash "$HOTLINE_DIR/skills/dial/scripts/session-cache.sh" set "$t/target" \
    --caller-session caller-ysk --session "$SID" --mode work_order --surface SURFACE-UUID-777 \
    --call-dir "$3" >/dev/null
  DIAL_START_MS=$(( $(date +%s) * 1000 ))
  out=$(PATH="$t/bin:$PATH" HOME="$t/home" CMUX_FAKE_STATE="$t" \
    HOTLINE_CALLER_SESSION_ID=caller-ysk HOTLINE_PENDING_DIR="$t/pending" HOTLINE_CALL_HOME="$t" \
    bash "$2" --target "$t/target" --mode work_order --label probe \
      --prompt "one more thing" --boot-timeout 5 2>"$t/err.txt")
  rc=$?
  call_dir=$(jq -r '.call_dir // empty' <<<"$out" 2>/dev/null)
  [[ -n "$call_dir" ]] && note_leak "$call_dir"
}

# --- a late note shown after the waiter returned ------------------------------
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t")
offer "$t" "$(( ($(date +%s) - 30) * 1000 ))" "the migration order check will fail"
dial=$(make_wiping_paste "$t" "$prev")
follow_up "$t" "$dial" "$prev"
[[ "$rc" -eq 0 && "$(jq -r .status <<<"$out")" == connected \
   && "$(jq -c '[.you_should_know[].line]' <<<"$out")" == '["the migration order check will fail"]' ]] \
   && ! jq -e 'has("you_should_know_broken")' <<<"$out" >/dev/null
check "a late note surfaces as an additive you_should_know on the follow-up dial" $? \
  "rc=$rc out=$out stderr=$(cat "$t/err.txt")"
[[ "$(head -1 "$t/collected_at_paste" 2>/dev/null)" == yes ]]
check "the note was collected before the follow-up prompt was pasted (the paste then wiped it)" $? \
  "collected_at_paste=$(cat "$t/collected_at_paste" 2>/dev/null)"
[[ "$(jq -r .line "$prev/you_should_know_shown.jsonl" 2>/dev/null)" == "the migration order check will fail" ]]
check "the previous exchange records the note as shown" $? "relayed=$(cat "$prev/you_should_know_shown.jsonl" 2>/dev/null)"
seed=$(cat "$call_dir/you_should_know_since.txt" 2>/dev/null)
[[ "$seed" =~ ^[0-9]+$ ]] && (( seed < DIAL_START_MS ))
check "the new exchange's seed predates the dial's read, so a note in between is not dropped" $? \
  "seed=$seed dial_start=$DIAL_START_MS"
[[ "$(jq -r '.line' "$call_dir/you_should_know.jsonl" 2>/dev/null)" == "the migration order check will fail" \
   && "$(jq -r .line "$call_dir/you_should_know_shown.jsonl" 2>/dev/null)" == "the migration order check will fail" ]]
check "the note is also the new call's first collected note, marked shown once the dial printed it" $? \
  "notes=$(cat "$call_dir/you_should_know.jsonl" 2>/dev/null) relayed=$(cat "$call_dir/you_should_know_shown.jsonl" 2>/dev/null)"

# --- the dial dies after delivering, before it prints -------------------------
# The delivered prompt wiped the store, and the previous exchange's notes are not
# where the next waiter looks. Right after the real paste, this copies the new call
# dir as it stands on disk: the state a dial killed at that moment leaves behind.
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t")
offer "$t" "$(( ($(date +%s) - 30) * 1000 ))" "survives a killed dial"
dial=$(make_wiping_paste "$t" "$prev")
real_paste="$(dirname "$dial")/cmux-paste.real.sh"
mv "$real_paste" "$real_paste.inner"
cat > "$real_paste" <<EOF
#!/usr/bin/env bash
bash "$real_paste.inner" "\$@"; rc=\$?
for d in "$t"/hotline-call-*; do [[ -d "\$d" && ! -e "$t/killed" ]] && cp -R "\$d" "$t/killed"; done
exit \$rc
EOF
follow_up "$t" "$dial" "$prev"
[[ -d "$t/killed" ]]
check "a snapshot of the new call dir was taken right after delivery" $? "rc=$rc out=$out"
# The next waiter, on that call's notes and seed once its callee answered.
mkdir -p "$t/next"
cp "$t/killed/you_should_know.jsonl" "$t/killed/you_should_know_since.txt" "$t/next/" 2>/dev/null
jq -nc --arg s "$SID" '{session_id:$s, response:"next answer"}' > "$t/next/response.json"; touch "$t/next/done"
wout=$(env HOME="$t/home" HOTLINE_POLL_SLEEP=0.1 bash "$HOTLINE_DIR/skills/dial/scripts/wait-for-response.sh" "$t/next" --timeout 10 2>/dev/null)
[[ "$(jq -c '[.you_should_know[].line]' <<<"$wout")" == '["survives a killed dial"]' ]]
check "a dial killed after delivery → the next waiter on the new call still shows the note" $? "wout=$wout"


# --- a prelude read that overruns its bound -----------------------------------
# A copy of the plugin whose relay read resolves the transcript through a script
# that stalls in a child holding stdout, as the reader on a huge transcript would
# (the dial's own transcript-path.sh uses stay real). The dial must deliver on
# time, and the new call must start from the previous seed so its waiter relays
# the skipped note.
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t"); echo "$t/target" > "$prev/cwd.txt"
offer "$t" "$(( ($(date +%s) - 30) * 1000 ))" "read skipped"
mkdir -p "$t/plugin"; cp -R "$HOTLINE_DIR/scripts" "$HOTLINE_DIR/skills" "$t/plugin/"
printf '#!/usr/bin/env bash\nsleep 30 & echo $! > "%s/child.pid"; wait\n' "$t" > "$t/plugin/scripts/ysk-stall.sh"
sed -i.bak 's|/transcript-path.sh" --cwd|/ysk-stall.sh" --cwd|' "$t/plugin/scripts/you-should-know.sh"
grep -q ysk-stall.sh "$t/plugin/scripts/you-should-know.sh" || echo "  (setup: the stall was not wired into the relay read)"
S0=$(date +%s)
HOTLINE_YSK_READ_TIMEOUT=0.3 follow_up "$t" "$t/plugin/skills/dial/scripts/dial.sh" "$prev"
EL=$(( $(date +%s) - S0 ))
seed=$(cat "$call_dir/you_should_know_since.txt" 2>/dev/null)
[[ "$rc" -eq 0 && "$(jq -r .status <<<"$out")" == connected && $EL -le 8 \
   && "$seed" == "$(cat "$prev/you_should_know_since.txt")" && ! -e "$prev/you_should_know_shown.jsonl" ]] \
  && ! jq -e 'has("you_should_know")' <<<"$out" >/dev/null && ! kill -0 "$(cat "$t/child.pid")" 2>/dev/null
check "a prelude read past HOTLINE_YSK_READ_TIMEOUT → delivered on time, new seed = previous seed" $? \
  "rc=$rc elapsed=${EL}s seed=$seed prev=$(cat "$prev/you_should_know_since.txt") out=$out stderr=$(cat "$t/err.txt")"

# --- an error after the prelude still carries the notes -----------------------
# A follow-up paste that cannot be confirmed is stage `deliver` (delivery shard).
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"; make_side_opener "$t/side.sh"
prev=$(prev_exchange "$t")
offer "$t" "$(( ($(date +%s) - 30) * 1000 ))" "rides the error"
HOME="$t/home" bash "$HOTLINE_DIR/skills/dial/scripts/session-cache.sh" set "$t/target" \
  --caller-session caller-ysk --session "$SID" --mode work_order --surface SURFACE-UUID-777 \
  --call-dir "$prev" >/dev/null
printf 'some earlier output\n\xe2\x9d\xaf\xc2\xa0\n[Pasted text +40 lines]\nClaude Code v2.1.221\n' > "$t/screen.txt"
printf 'body line one\nsecond line\n' > "$t/msg.txt"
out=$(PATH="$t/bin:$PATH" HOME="$t/home" CMUX_FAKE_STATE="$t" \
  CMUX_SOCKET_PATH="$NOECHO_SOCK" SOCK_ECHO_FILE="" \
  HOTLINE_CALLER_SESSION_ID=caller-ysk HOTLINE_PENDING_DIR="$t/pending" HOTLINE_CALL_HOME="$t" \
  HOTLINE_OPEN_SIDE_SURFACE="$t/side.sh" \
  bash "$HOTLINE_DIR/skills/dial/scripts/dial.sh" --target "$t/target" --mode work_order --label probe \
    --prompt-file "$t/msg.txt" --boot-timeout 5 2>"$t/err.txt")
rc=$?
err_dir=$(jq -r '.call_dir // empty' <<<"$out" 2>/dev/null); [[ -n "$err_dir" ]] && note_leak "$err_dir"
[[ "$rc" -ne 0 && "$(jq -r .status <<<"$out")" == error \
   && "$(jq -c '[.you_should_know[].line]' <<<"$out")" == '["rides the error"]' ]]
check "an error after the prelude carries the late note in its JSON" $? "rc=$rc out=$out"

# --- a dial's hand-offs are its own -------------------------------------------
# A callee that dials out inherits nothing: with no seeded previous exchange there
# is no prelude, so an inherited seed or carry file must not reach the launcher.
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t"); rm "$prev/you_should_know_since.txt"
printf '%s\n' '{"tag":"Heads up","line":"not mine","explanation":"","shownAt":7}' > "$t/foreign.jsonl"
HOTLINE_YSK_SEED_MS=4242 HOTLINE_YSK_CARRY="$t/foreign.jsonl" follow_up "$t" "$HOTLINE_DIR/skills/dial/scripts/dial.sh" "$prev"
seed=$(cat "$call_dir/you_should_know_since.txt" 2>/dev/null)
[[ "$rc" -eq 0 && "$seed" =~ ^[0-9]+$ ]] && (( seed >= DIAL_START_MS )) && [[ ! -e "$call_dir/you_should_know.jsonl" ]]
check "an inherited HOTLINE_YSK_SEED_MS / HOTLINE_YSK_CARRY is ignored" $? \
  "rc=$rc seed=$seed start=$DIAL_START_MS notes=$(cat "$call_dir/you_should_know.jsonl" 2>/dev/null)"

# --- a note the previous waiter already printed -------------------------------
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t")
at=$(( ($(date +%s) - 30) * 1000 )); offer "$t" "$at" "already relayed"
jq -nc --argjson at "$at" '{tag:"Heads up", line:"already relayed", explanation:"why", shownAt:$at}' \
  > "$prev/you_should_know.jsonl"
jq -nc --argjson at "$at" '{shownAt:$at, line:"already relayed"}' > "$prev/you_should_know_shown.jsonl"
follow_up "$t" "$HOTLINE_DIR/skills/dial/scripts/dial.sh" "$prev"
[[ "$rc" -eq 0 ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$out" >/dev/null
check "a note the previous waiter already printed is not repeated" $? "rc=$rc out=$out"

# --- nothing to report --------------------------------------------------------
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t")
offer "$t" "$(( ($(date +%s) - 120) * 1000 ))" "shown before the previous dial"
follow_up "$t" "$HOTLINE_DIR/skills/dial/scripts/dial.sh" "$prev"
with_seed="$out"
[[ "$rc" -eq 0 ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$out" >/dev/null \
  && [[ ! -e "$prev/you_should_know_shown.jsonl" && ! -e "$prev/you_should_know.jsonl" ]]
check "no late note → no added fields, nothing written to the previous exchange" $? "rc=$rc out=$out"
# The same follow-up with no seeded previous exchange (no relay at all): the JSON
# matches field-for-field once the per-call values are set aside.
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t"); rm "$prev/you_should_know_since.txt"
follow_up "$t" "$HOTLINE_DIR/skills/dial/scripts/dial.sh" "$prev"
norm='del(.call_dir, .call_id, .workspace) | .fallbacks |= map(gsub("/[^ ,;)]*hotline-dial-test-[^ ,;)]*"; "<t>"))'
[[ "$rc" -eq 0 && "$(jq -c "$norm" <<<"$with_seed")" == "$(jq -c "$norm" <<<"$out")" ]]
check "nothing to report → dial JSON identical to a dial with no relay" $? \
  "with_seed=$with_seed without=$out"

dial_wrapper_finish
