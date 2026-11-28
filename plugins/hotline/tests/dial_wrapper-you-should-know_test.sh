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
[[ "$(cat "$prev/you_should_know_relayed.txt" 2>/dev/null)" == 1 ]]
check "the previous exchange records the note as shown" $? "relayed=$(cat "$prev/you_should_know_relayed.txt" 2>/dev/null)"
seed=$(cat "$call_dir/you_should_know_since.txt" 2>/dev/null)
[[ "$seed" =~ ^[0-9]+$ ]] && (( seed < DIAL_START_MS ))
check "the new exchange's seed predates the dial's read, so a note in between is not dropped" $? \
  "seed=$seed dial_start=$DIAL_START_MS"

# --- a note the previous waiter already printed -------------------------------
t=$(new_env); note_leak "$t"; make_cmux "$t/bin"
prev=$(prev_exchange "$t")
offer "$t" "$(( ($(date +%s) - 30) * 1000 ))" "already relayed"
jq -nc --argjson at "$(( ($(date +%s) - 30) * 1000 ))" '{tag:"Heads up", line:"already relayed", explanation:"why", shownAt:$at}' \
  > "$prev/you_should_know.jsonl"
echo 1 > "$prev/you_should_know_relayed.txt"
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
  && [[ ! -e "$prev/you_should_know_relayed.txt" && ! -e "$prev/you_should_know.jsonl" ]]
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
