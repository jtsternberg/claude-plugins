#!/usr/bin/env bash
# =============================================================================
# you-should-know.sh — relaying the callee's "You should know" mod notes.
#
# Fixture store files under a scratch HOME only; the real ~/.claude store is
# never read. Covers the reader's quiet/broken rules, the call-dir seed (written
# once at dial), the collected-notes file, and the waiter's additive output.
# =============================================================================
set -u
unset CLAUDE_CONFIG_DIR HOTLINE_CLAUDE_CONFIG_DIR HOTLINE_CLAUDE_CONFIG_DIRS
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
READER="$ROOT/scripts/you-should-know.sh"
DIAL_SCRIPTS="$ROOT/skills/dial/scripts"
WAIT="$DIAL_SCRIPTS/wait-for-response.sh"
PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL+1)); echo "  ✗ $1"; [[ -n "${2:-}" ]] && echo "    $2"; return 0; }
check() { if [[ "$2" -eq 0 ]]; then pass "$1"; else fail "$1" "${3:-}"; fi; }

TMP_ROOT="${TMPDIR:-/tmp}"; TMP_ROOT=${TMP_ROOT%/}
T=$(mktemp -d "$TMP_ROOT"/hotline-ysk-test-XXXXXX); trap 'rm -rf "$T"' EXIT
SID="11111111-2222-4333-8444-555555555555"
NOW_MS=$(( $(date +%s) * 1000 ))

new_home() { # → fresh scratch HOME
  local h; h=$(mktemp -d "$T/home-XXXXXX"); mkdir -p "$h/.claude/plugins/store"; echo "$h"
}
store() { # <home> <name-suffix> <json>
  printf '%s\n' "$3" > "$1/.claude/plugins/store/cc-plugin-you-should-know_builtin-$2.json"
}
offer() { # <session> <shownAt> [line] → a store document holding one offer
  jq -nc --arg s "$1" --argjson at "$2" --arg l "${3:-the migration order check will fail}" \
    '{known:[], seen:[], looksToSkip:0, typedPastInARow:0,
      sessions:[{id:$s, tag:"Heads up", view:{kind:"offer", line:$l, explanation:"why", shownAt:$at}}]}'
}
transcript() { # <path> <turns> <main-agent steps per turn> [sidechain steps per turn]
  mkdir -p "$(dirname "$1")"; : > "$1"
  local t i
  for ((t = 0; t < $2; t++)); do
    printf '{"type":"user","message":{"content":"prompt %s"}}\n' "$t" >> "$1"
    for ((i = 0; i < $3; i++)); do
      printf '{"type":"assistant","message":{"id":"msg_%s_%s"}}\n' "$t" "$i" >> "$1"
      printf '{"type":"assistant","message":{"id":"msg_%s_%s"}}\n' "$t" "$i" >> "$1"   # same message, 2nd block
      # A tool result continues the turn; it is not a new prompt.
      printf '{"type":"user","message":{"content":[{"type":"tool_result","content":"ok"}]}}\n' >> "$1"
    done
    for ((i = 0; i < ${4:-0}; i++)); do
      printf '{"type":"assistant","isSidechain":true,"message":{"id":"side_%s_%s"}}\n' "$t" "$i" >> "$1"
      printf '{"type":"user","isSidechain":true,"message":{"content":"subagent prompt"}}\n' >> "$1"
    done
  done
}
read_ysk() { # <home> [args] → OUT
  local h="$1"; shift
  OUT=$(HOME="$h" bash "$READER" --session "$SID" "$@" 2>/dev/null)
}
quiet() { [[ "$OUT" == '{"notes":[],"broken":null}' ]]; }
broken() { jq -e '.broken | type == "string" and startswith("maybe the you-should-know relay is broken")' <<<"$OUT" >/dev/null 2>&1; }

echo "you-should-know.sh reader:"

h=$(new_home); store "$h" a "$(offer "$SID" 5000)"
read_ysk "$h" --since 1000
[[ "$(jq -r '.notes[0].line' <<<"$OUT")" == "the migration order check will fail" && "$(jq -r '.notes[0].tag' <<<"$OUT")" == "Heads up" \
   && "$(jq -r '.broken' <<<"$OUT")" == null ]]
check "an offer newer than --since is returned with its tag" $? "$OUT"
read_ysk "$h" --since 5000; quiet; check "an offer at or before --since is quiet" $? "$OUT"

h=$(new_home); store "$h" a "$(offer "$SID" 5000)"
printf '{"enabledPlugins":{"cc-plugin-you-should-know@builtin":false}}\n' > "$h/.claude/settings.json"
read_ysk "$h"; quiet; check "mod disabled in settings.json → quiet" $? "$OUT"

ok=0
for k in asked making ready explaining explained off failed; do
  h=$(new_home)
  store "$h" a "$(jq -nc --arg s "$SID" --arg k "$k" '{sessions:[{id:$s, view:{kind:$k}}]}')"
  read_ysk "$h"; quiet || { ok=1; fail "known non-offer kind '$k' → quiet" "$OUT"; }
done
[[ $ok -eq 0 ]] && pass "every known non-offer kind is quiet"
h=$(new_home); store "$h" a "$(jq -nc --arg s "$SID" '{sessions:[{id:$s, askedTurn:"t"}]}')"
read_ysk "$h"; quiet; check "an entry with no view → quiet" $? "$OUT"

h=$(new_home); store "$h" a "$(jq -nc --arg s "$SID" '{sessions:[{id:$s, view:{kind:"glowing"}}]}')"
read_ysk "$h"; broken && [[ "$OUT" == *glowing* ]]; check "an unknown view kind → BROKEN naming it" $? "$OUT"

h=$(new_home); store "$h" old "$(offer "$SID" 5000 "from the old release")"; touch -t 202001010000 "$h/.claude/plugins/store/cc-plugin-you-should-know_builtin-old.json"
store "$h" new "$(offer "$SID" 6000 "from the new release")"
read_ysk "$h"; [[ "$(jq -r '.notes[0].line' <<<"$OUT")" == "from the new release" ]]
check "two store files → the newest by mtime is read, not BROKEN" $? "$OUT"
printf '{not json\n' > "$h/.claude/plugins/store/cc-plugin-you-should-know_builtin-new.json"
read_ysk "$h"; [[ "$(jq -r '.notes[0].line' <<<"$OUT")" == "from the old release" ]]
check "newest unparseable → falls back to the next that parses" $? "$OUT"
printf '{not json\n' > "$h/.claude/plugins/store/cc-plugin-you-should-know_builtin-old.json"
read_ysk "$h"; broken; check "no store file parses → BROKEN" $? "$OUT"

h=$(new_home); store "$h" a '{"sessions":{"x":1}}'
read_ysk "$h"; broken; check "sessions not an array → BROKEN" $? "$OUT"
h=$(new_home); store "$h" a "$(jq -nc --arg s "$SID" '{sessions:[{id:$s, view:{kind:"offer", line:"x"}}]}')"
read_ysk "$h"; broken; check "an offer missing shownAt → BROKEN" $? "$OUT"

# Missing store file and the canary: interactive vs headless.
h=$(new_home); transcript "$T/tx-many.jsonl" 1 8
read_ysk "$h" --transcript "$T/tx-many.jsonl"; broken; check "interactive, no store file, an 8-step turn → BROKEN" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-many.jsonl" --headless; quiet; check "headless, no store file → quiet" $? "$OUT"
transcript "$T/tx-few.jsonl" 1 6 4
read_ysk "$h" --transcript "$T/tx-few.jsonl"; quiet
check "interactive, no store file, a 6-step turn (+ sidechain, + repeated ids) → quiet" $? "$OUT"
transcript "$T/tx-short.jsonl" 20 3
read_ysk "$h" --transcript "$T/tx-short.jsonl"; quiet
check "interactive, no store file, many 3-step turns (60 steps in all) → quiet" $? "$OUT"

h=$(new_home); store "$h" a "$(offer other-session 5000)"
read_ysk "$h" --transcript "$T/tx-many.jsonl"; broken && [[ "$OUT" == *"$SID"* ]]
check "canary: interactive, one 8-step turn, no entry for the session → BROKEN" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-few.jsonl"; quiet; check "canary: a 6-step turn, no entry → quiet" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-short.jsonl"; quiet; check "canary: many 3-step turns, no entry → quiet" $? "$OUT"
# The mod backs off on ignored notes, skipping up to 16 check opportunities.
h=$(new_home); store "$h" a "$(offer other-session 5000 | jq -c '.typedPastInARow = 7 | .looksToSkip = 16')"
read_ysk "$h" --transcript "$T/tx-many.jsonl"; quiet
check "canary: back-off in the store, 1 check opportunity → quiet" $? "$OUT"
transcript "$T/tx-16.jsonl" 16 7
read_ysk "$h" --transcript "$T/tx-16.jsonl"; quiet
check "canary: back-off, 16 opportunities (the most it can skip) → quiet" $? "$OUT"
transcript "$T/tx-17.jsonl" 17 7
read_ysk "$h" --transcript "$T/tx-17.jsonl"; broken && [[ "$OUT" == *"17 check opportunities"* ]]
check "canary: back-off, 17 opportunities → BROKEN" $? "$OUT"
transcript "$T/tx-2x13.jsonl" 1 13
# A full store (32 sessions) evicts entries, so a missing one is no evidence there;
# only a store the mod has not written since the callee's first check opportunity is.
full_store() { # <home> → 32 other sessions, no back-off
  store "$1" a "$(jq -nc '{typedPastInARow:0, looksToSkip:0, sessions:[range(32) | {id:"other-\(.)", askedTurn:"t"}]}')"
}
ts_transcript() { # <path> <epoch seconds every row carries>
  local iso; iso=$(jq -rn --argjson e "$2" '$e | todate | sub("Z$"; ".123Z")')
  transcript "$1" 1 8
  jq -c --arg ts "$iso" '. + {timestamp: $ts}' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
store_mtime() { # <home> <epoch seconds>
  TZ=UTC touch -t "$(jq -rn --argjson e "$2" '$e | strftime("%Y%m%d%H%M.%S")')" \
    "$1/.claude/plugins/store/cc-plugin-you-should-know_builtin-a.json"
}
NOW_S=$(date +%s)
h=$(new_home); full_store "$h"; ts_transcript "$T/tx-ts-old.jsonl" $((NOW_S - 600))
read_ysk "$h" --transcript "$T/tx-ts-old.jsonl"; quiet
check "full store, missing entry, store written after the first opportunity → quiet" $? "$OUT"
ts_transcript "$T/tx-ts-now.jsonl" "$NOW_S"
store_mtime "$h" $((NOW_S - 60))
read_ysk "$h" --transcript "$T/tx-ts-now.jsonl"; quiet
check "full store, store written 60s before the first opportunity (inside the grace) → quiet" $? "$OUT"
store_mtime "$h" $((NOW_S - 600))
read_ysk "$h" --transcript "$T/tx-ts-now.jsonl"; broken && [[ "$OUT" == *"full"* ]]
check "full store, store last written 600s before the first opportunity → BROKEN" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-ts-now.jsonl" --headless; quiet
check "full store, stale mtime, headless → quiet" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-few.jsonl"; quiet
check "full store, stale mtime, no check opportunity yet → quiet" $? "$OUT"
h=$(new_home); store "$h" a "$(jq -nc '{typedPastInARow:0, looksToSkip:0, sessions:[range(31) | {id:"other-\(.)", askedTurn:"t"}]}')"
read_ysk "$h" --transcript "$T/tx-ts-old.jsonl"; broken
check "31 sessions (not full), no back-off, 1 opportunity → BROKEN as before" $? "$OUT"

h=$(new_home); store "$h" a "$(offer other-session 5000 | jq -c '.typedPastInARow = 2')"
read_ysk "$h" --transcript "$T/tx-2x13.jsonl"; quiet
check "canary: typedPastInARow nonzero counts as back-off" $? "$OUT"
read_ysk "$h" --transcript "$T/tx-many.jsonl" --headless; quiet; check "canary: headless → quiet" $? "$OUT"

# Store location: the callee's config dir first, then ~/.claude.
h=$(new_home); mkdir -p "$T/alt/plugins/store"
printf '%s\n' "$(offer "$SID" 5000 "from the alt account")" > "$T/alt/plugins/store/cc-plugin-you-should-know_builtin-z.json"
store "$h" a "$(offer "$SID" 5000 "from the default account")"
read_ysk "$h" --config-dir "$T/alt"; [[ "$(jq -r '.notes[0].line' <<<"$OUT")" == "from the alt account" ]]
check "a recorded config dir's store wins over ~/.claude's" $? "$OUT"
rm -rf "$T/alt/plugins"
read_ysk "$h" --config-dir "$T/alt"; [[ "$(jq -r '.notes[0].line' <<<"$OUT")" == "from the default account" ]]
check "no store under the config dir → falls back to ~/.claude/plugins/store" $? "$OUT"

echo "mark seeded at dial:"
h=$(new_home); mkdir -p "$T/bin" "$T/calls" "$T/target"
cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
jq -nc '{type:"result",session_id:"sess-h",result:"done\n\nSTATUS: WORK_COMPLETE"}'
STUB
chmod +x "$T/bin/claude"
before=$(( $(date +%s) * 1000 ))
launch=$(env PATH="$T/bin:$PATH" HOME="$h" HOTLINE_CALL_HOME="$T/calls" \
  bash "$DIAL_SCRIPTS/headless-call-async.sh" --cwd "$T/target" --prompt "do it" 2>/dev/null)
CD=$(jq -r '.call_dir' <<<"$launch" 2>/dev/null)
mark=$(cat "$CD/you_should_know_since.txt" 2>/dev/null)
[[ "$mark" =~ ^[0-9]+$ ]] && (( mark >= before && mark <= $(date +%s) * 1000 ))
check "a dial seeds the call dir's mark with the current epoch ms" $? "mark=$mark before=$before"
store "$h" a "$(offer sess-h $((mark - 1)) "shown before the dial")"
OUT=$(env HOME="$h" HOTLINE_POLL_SLEEP=0.1 bash "$WAIT" "$CD" --timeout 20 2>/dev/null); RC=$?
[[ $RC -eq 0 ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "a note shown before the dial (a resumed session's) is not relayed" $? "rc=$RC out=$OUT"

# The launcher honors a dial's hand-offs, but a claude -p callee must not inherit
# them: its own dials would otherwise get this call's backdated seed.
cat > "$T/bin/claude" <<STUB
#!/usr/bin/env bash
cat >/dev/null
env > "$T/callee-env"
jq -nc '{type:"result",session_id:"sess-h",result:"done\n\nSTATUS: WORK_COMPLETE"}'
STUB
printf '%s\n' '{"tag":"Heads up","line":"carried","explanation":"","shownAt":7}' > "$T/carry.jsonl"
launch=$(env PATH="$T/bin:$PATH" HOME="$h" HOTLINE_CALL_HOME="$T/calls" HOTLINE_YSK_SEED_MS=4242 HOTLINE_YSK_CARRY="$T/carry.jsonl" \
  bash "$DIAL_SCRIPTS/headless-call-async.sh" --cwd "$T/target" --prompt "do it" 2>/dev/null)
CD=$(jq -r '.call_dir' <<<"$launch" 2>/dev/null)
for _ in $(seq 1 100); do [[ -s "$T/callee-env" ]] && break; sleep 0.05; done
[[ "$(cat "$CD/you_should_know_since.txt")" == 4242 && "$(jq -r '.line' "$CD/you_should_know.jsonl")" == carried ]] \
  && [[ -s "$T/callee-env" ]] && ! grep -q '^HOTLINE_YSK_' "$T/callee-env"
check "the launcher takes the dial's seed and carried notes; the callee's env has neither" $? \
  "seed=$(cat "$CD/you_should_know_since.txt") env=$(grep HOTLINE_YSK_ "$T/callee-env" 2>/dev/null)"

echo "waiter:"
# A finished call dir with no transport.txt: the waiter takes its file-watch path,
# and the relay treats the callee as interactive.
mk_call() { # <home> → call dir with a delivered response
  local d; d=$(mktemp -d "$T/calls/call-XXXXXX")
  jq -nc --arg s "$SID" '{session_id:$s, response:"the answer"}' > "$d/response.json"
  touch "$d/done"; echo "$T/target" > "$d/cwd.txt"
  printf '%s\n' "$NOW_MS" > "$d/you_should_know_since.txt"
  echo "$d"
}
wait_on() { OUT=$(env HOME="$1" HOTLINE_POLL_SLEEP=0.1 bash "$WAIT" "$2" --timeout 10 2>/dev/null); RC=$?; }

h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS - 10)))"
cp "$CD/response.json" "$T/response.before"
wait_on "$h" "$CD"
[[ $RC -eq 0 && "$OUT" == "$(jq -c . "$CD/response.json")" ]]
check "no new note → output byte-identical to response.json" $? "rc=$RC out=$OUT"
cmp -s "$T/response.before" "$CD/response.json" && [[ ! -e "$CD/you_should_know_shown.jsonl" ]]
check "no new note → response.json byte-identical on disk, nothing marked relayed" $?
rm "$CD/you_should_know_since.txt"; store "$h" a "$(offer "$SID" $((NOW_MS + 10)))"
wait_on "$h" "$CD"
[[ $RC -eq 0 && "$OUT" == "$(jq -c . "$CD/response.json")" ]]
check "a call dir with no mark (dialed before marks) → byte-identical" $? "rc=$RC out=$OUT"

h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)))"
wait_on "$h" "$CD"
[[ $RC -eq 0 && "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "the migration order check will fail" \
   && "$(jq -r '.response' <<<"$OUT")" == "the answer" ]] && ! jq -e 'has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "a new note is delivered as an additive you_should_know array" $? "rc=$RC out=$OUT"
[[ "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 && "$(cat "$CD/you_should_know_since.txt")" == "$NOW_MS" ]]
check "the note is collected in you_should_know.jsonl; the seed is untouched" $? \
  "notes=$(cat "$CD/you_should_know.jsonl" 2>/dev/null) seed=$(cat "$CD/you_should_know_since.txt")"
# A caller's wrapper that runs the waiter and then reads only the file.
[[ "$(cat "$CD/response.json")" == "$OUT" && "$(jq -r '.you_should_know[0].line' "$CD/response.json")" == "the migration order check will fail" \
   && "$(jq -r '.response' "$CD/response.json")" == "the answer" && "$(jq -r .line "$CD/you_should_know_shown.jsonl" 2>/dev/null)" == "the migration order check will fail" ]] \
  && ! ls "$CD"/response.json.ysk.* >/dev/null 2>&1
check "response.json carries the same note for a consumer that reads only the file; marked shown" $? \
  "file=$(cat "$CD/response.json") relayed=$(cat "$CD/you_should_know_shown.jsonl" 2>/dev/null)"
wait_on "$h" "$CD"
[[ "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["the migration order check will fail"]' \
   && "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 ]]
check "a re-run shows the collected note again, without collecting it twice" $? "out=$OUT"
store "$h" a "$(offer "$SID" $((NOW_MS + 20)) "a later note")"
wait_on "$h" "$CD"
[[ "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["the migration order check will fail","a later note"]' \
   && "$(jq -c '[.you_should_know[].line]' "$CD/response.json")" == '["the migration order check will fail","a later note"]' ]]
check "a later note on a re-run is shown with every earlier one, in stdout and response.json" $? "out=$OUT"

# A waiter killed after reading but before printing: the store has since moved on
# to a newer note (it keeps only the latest), yet the first one is not lost.
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "first")"
source "$READER"; HOME="$h" ysk_relay "$CD" "$SID" >/dev/null
store "$h" a "$(offer "$SID" $((NOW_MS + 20)) "second")"
wait_on "$h" "$CD"
[[ "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["first","second"]' ]]
check "a note collected by an interrupted run is still shown later" $? "out=$OUT"

h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 20)) "new")"
{ jq -nc --argjson at $((NOW_MS + 5)) '{tag:"Heads up", line:"kept", explanation:"", shownAt:$at}'
  printf '{"tag":"Heads up","line":"cut of'; } > "$CD/you_should_know.jsonl"
wait_on "$h" "$CD"
[[ "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["kept","new"]' ]] \
  && jq -e . "$CD/you_should_know.jsonl" >/dev/null 2>&1 && [[ "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 2 ]]
check "a truncated trailing line → earlier notes still shown, the new one collected, the file healed" $? \
  "out=$OUT file=$(cat "$CD/you_should_know.jsonl")"
ls "$CD"/you_should_know.jsonl.tmp.* >/dev/null 2>&1; [[ $? -ne 0 ]]
check "no tmp file is left behind" $?

# Marking notes shown is an acknowledgement, so it happens only once response.json
# really holds the notes: a rename that fails leaves them unshown.
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "persist first")"
mkdir -p "$T/failmv"
printf '#!/bin/sh\nfor a; do last=$a; done\ncase "$last" in *response.json) exit 1;; esac\nexec /bin/mv "$@"\n' > "$T/failmv/mv"
chmod +x "$T/failmv/mv"
cp "$CD/response.json" "$T/response.before"
OUT=$(env PATH="$T/failmv:$PATH" HOME="$h" HOTLINE_POLL_SLEEP=0.1 bash "$WAIT" "$CD" --timeout 10 2>/dev/null); RC=$?
[[ $RC -eq 0 && "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "persist first" ]] \
  && cmp -s "$T/response.before" "$CD/response.json" && [[ ! -e "$CD/you_should_know_shown.jsonl" ]] \
  && ! ls "$CD"/response.json.ysk.* >/dev/null 2>&1
check "a failed response.json rewrite → stdout still has the note, nothing marked relayed, no tmp left" $? \
  "rc=$RC out=$OUT relayed=$(cat "$CD/you_should_know_shown.jsonl" 2>/dev/null) file=$(cat "$CD/response.json")"
wait_on "$h" "$CD"
[[ "$(jq -r '.you_should_know[0].line' "$CD/response.json")" == "persist first" && "$(jq -r .line "$CD/you_should_know_shown.jsonl" 2>/dev/null)" == "persist first" ]]
check "…and the next run persists it, then marks it relayed" $? "file=$(cat "$CD/response.json")"

# A consumer that waits for `done` and then reads response.json (a caller's own
# wrapper) must find the notes already there: the waiter itself writes both here.
h=$(new_home)
CD=$(mktemp -d "$T/calls/tcall-XXXXXX")
TCWD="/fake/callee/ysk"; TENC=$(printf '%s' "$TCWD" | sed 's|[^a-zA-Z0-9]|-|g')
mkdir -p "$h/.claude/projects/$TENC" "$T/cmuxbin"
TN=yskordering0001
printf '%s\n' '{"type":"user","isSidechain":false,"sessionId":"'"$SID"'","message":{"content":"[CALL_ID: '"$TN"'] hi"}}' \
  '{"type":"assistant","isSidechain":false,"sessionId":"'"$SID"'","message":{"stop_reason":"end_turn","content":[{"type":"text","text":"the answer\nSTATUS: DONE call_id='"$TN"'"}]}}' \
  > "$h/.claude/projects/$TENC/$SID.jsonl"
echo "$TCWD" > "$CD/cwd.txt"; echo "$SID" > "$CD/session_id.txt"; echo "$TN" > "$CD/call_id.txt"
echo "w1:s1" > "$CD/surface_ref.txt"; echo true > "$CD/keep_workspace.txt"
printf '%s\n' "$NOW_MS" > "$CD/you_should_know_since.txt"
printf '#!/bin/sh\nexit 0\n' > "$T/cmuxbin/cmux"; chmod +x "$T/cmuxbin/cmux"
store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "there before done")"
( while [[ ! -e "$CD/done" ]]; do sleep 0.01; done; cp "$CD/response.json" "$T/seen-at-done.json" ) & POLLER=$!
OUT=$(env -u CLAUDE_CONFIG_DIR -u HOTLINE_CLAUDE_CONFIG_DIR -u AGENT_CLAUDE_CONFIG_DIRS -u HOTLINE_CLAUDE_CONFIG_DIRS \
  PATH="$T/cmuxbin:$PATH" HOME="$h" bash "$WAIT" "$CD" --timeout 20 --submit-deadline 6 2>/dev/null); RC=$?
wait "$POLLER" 2>/dev/null
[[ $RC -eq 0 && "$(jq -r '.you_should_know[0].line' "$T/seen-at-done.json" 2>/dev/null)" == "there before done" \
   && "$(jq -r '.response' "$T/seen-at-done.json")" == *"the answer"* ]]
check "a consumer that waits for done, then reads response.json, sees the notes" $? \
  "rc=$RC out=$OUT seen=$(cat "$T/seen-at-done.json" 2>/dev/null)"

echo "bounded read:"
# A copy of the plugin whose transcript-path.sh stalls for `$1` seconds in a child
# that holds stdout, the way the reader's jq on a huge transcript would.
slow_plugin() { # <seconds> → plugin root
  local p; p=$(mktemp -d "$T/plug-XXXXXX")
  cp -R "$ROOT/scripts" "$ROOT/skills" "$p/"
  printf '#!/usr/bin/env bash\nsleep %s & echo $! > "%s/child.pid"; wait\necho /nonexistent.jsonl\n' "$1" "$p" > "$p/scripts/transcript-path.sh"
  echo "$p"
}
P=$(slow_plugin 30)
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "skipped read")"
printf '%s\n' "$(jq -nc --argjson at $((NOW_MS + 5)) '{tag:"Heads up", line:"earlier", explanation:"", shownAt:$at}')" > "$CD/you_should_know.jsonl"
S0=$(date +%s)
OUT=$(export HOTLINE_YSK_READ_TIMEOUT=0.3; source "$P/scripts/you-should-know.sh"; HOME="$h" ysk_relay "$CD" "$SID"); RC=$?
EL=$(( $(date +%s) - S0 ))
[[ $RC -eq 124 && $EL -le 3 && "$(jq -c '[.notes[].line]' <<<"$OUT")" == '["earlier"]' \
   && "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 ]] && ! kill -0 "$(cat "$P/child.pid")" 2>/dev/null
check "a read past HOTLINE_YSK_READ_TIMEOUT is killed with its children: rc 124, collected notes only" $? \
  "rc=$RC elapsed=${EL}s out=$OUT child=$(cat "$P/child.pid" 2>/dev/null)"
LATE=$(HOME="$h" ysk_late "$CD" "$SID")
[[ "$(jq -c '[.notes[].line]' <<<"$LATE")" == '["earlier","skipped read"]' ]]
check "…the skipped note is still there for the next contact" $? "late=$LATE"

h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "past done")"
cp "$CD/response.json" "$T/response.before"
S0=$(date +%s)
OUT=$(env HOME="$h" HOTLINE_POLL_SLEEP=0.1 HOTLINE_YSK_READ_TIMEOUT=0.3 bash "$P/skills/dial/scripts/wait-for-response.sh" "$CD" --timeout 10 2>/dev/null); RC=$?
EL=$(( $(date +%s) - S0 ))
[[ $RC -eq 0 && $EL -le 3 && "$OUT" == "$(jq -c . "$T/response.before")" ]] && cmp -s "$T/response.before" "$CD/response.json" \
  && [[ -e "$CD/done" && ! -e "$CD/you_should_know_shown.jsonl" ]]
check "a waiter whose read overruns returns on time with response.json untouched, nothing marked shown" $? \
  "rc=$RC elapsed=${EL}s out=$OUT"
wait_on "$h" "$CD"
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "past done" ]]
check "…and the next waiter run relays that note" $? "out=$OUT"

# HOTLINE_YSK_READ_TIMEOUT unset: the shipped default outlasts a half-second read.
P=$(slow_plugin 0.5)
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "slow but in time")"
OUT=$(source "$P/scripts/you-should-know.sh"; unset HOTLINE_YSK_READ_TIMEOUT; HOME="$h" ysk_relay "$CD" "$SID"); RC=$?
[[ $RC -eq 0 && "$(jq -r '.notes[0].line' <<<"$OUT")" == "slow but in time" ]]
check "the default deadline lets a 0.5s read finish" $? "rc=$RC out=$OUT"

# A timeout that would kill every read falls back to the default, said once.
ok=0
for bad in 0 0.0 -1 abc; do
  h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "read anyway")"
  OUT=$(export HOTLINE_YSK_READ_TIMEOUT="$bad"; source "$READER" 2>"$T/timeout.err"
        HOME="$h" ysk_relay "$CD" "$SID" 2>>"$T/timeout.err"; HOME="$h" ysk_relay "$CD" "$SID" 2>>"$T/timeout.err"); RC=$?
  [[ $RC -eq 0 && "$(jq -sc '[.[].notes[0].line]' <<<"$OUT")" == '["read anyway","read anyway"]' \
     && "$(grep -c "HOTLINE_YSK_READ_TIMEOUT='$bad' is not a positive number of seconds; using 5" "$T/timeout.err")" == 1 ]] \
    || { ok=1; fail "HOTLINE_YSK_READ_TIMEOUT=$bad → default 5s, one stderr line" "rc=$RC out=$OUT err=$(cat "$T/timeout.err")"; }
done
[[ $ok -eq 0 ]] && pass "a 0, negative or non-numeric HOTLINE_YSK_READ_TIMEOUT falls back to 5s and says so once"

echo "concurrency:"
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 10)) "only one")"
pids=()
for i in 1 2 3 4 5 6; do (HOME="$h" ysk_relay "$CD" "$SID" > "$T/conc-$i.out") & pids+=($!); done
wait "${pids[@]}"
[[ "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 && "$(jq -r '.line' "$CD/you_should_know.jsonl")" == "only one" ]]
check "six concurrent collectors → the note collected exactly once" $? "notes=$(cat "$CD/you_should_know.jsonl")"
[[ ! -e "$CD/you_should_know.lock" ]]; check "the lock is released" $?
h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(offer "$SID" $((NOW_MS + 30)) "late")"
printf '%s\n' "$(jq -nc --argjson at $((NOW_MS + 5)) '{tag:"Heads up", line:"earlier", explanation:"", shownAt:$at}')" > "$CD/you_should_know.jsonl"
mkdir "$CD/you_should_know.lock"
OUT=$(HOME="$h" HOTLINE_YSK_LOCK_TRIES=2 ysk_relay "$CD" "$SID")
[[ "$(jq -c '[.notes[].line]' <<<"$OUT")" == '["earlier","late"]' && "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 ]]
check "a held lock → collection skipped this run, the note read is still shown after the collected ones" $? "out=$OUT"
rmdir "$CD/you_should_know.lock"
# That uncollected note was printed, so the caller marks it shown — by key. The
# store then replaces it and a DIFFERENT note is collected: it was never shown, so
# the next read must still show it (a positional count would have hidden it).
ysk_mark_shown "$CD" "$(jq -c '.notes' <<<"$OUT")"
store "$h" a "$(offer "$SID" $((NOW_MS + 40)) "different")"
HOME="$h" ysk_relay "$CD" "$SID" >/dev/null
LATE=$(HOME="$h" ysk_late "$CD" "$SID")
[[ "$(jq -c '[.notes[].line]' <<<"$LATE")" == '["different"]' && "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 2 ]]
check "a printed-but-uncollected note marks only itself shown; the next collected note is still shown" $? \
  "late=$LATE collected=$(cat "$CD/you_should_know.jsonl") shown=$(cat "$CD/you_should_know_shown.jsonl" 2>/dev/null)"

h=$(new_home); CD=$(mk_call "$h"); store "$h" a "$(jq -nc --arg s "$SID" '{sessions:[{id:$s, view:{kind:"glowing"}}]}')"
wait_on "$h" "$CD"
[[ $RC -eq 0 && "$(jq -r '.you_should_know_broken' <<<"$OUT")" == "maybe the you-should-know relay is broken"* ]] \
  && ! jq -e 'has("you_should_know")' <<<"$OUT" >/dev/null
check "a broken store → you_should_know_broken, exit code unchanged" $? "rc=$RC out=$OUT"
[[ "$(jq -r '.you_should_know_broken' "$CD/response.json")" == "maybe the you-should-know relay is broken"* ]]
check "the broken string reaches response.json too" $? "file=$(cat "$CD/response.json")"
store "$h" a "$(offer "$SID" $((NOW_MS - 10)))"
wait_on "$h" "$CD"
[[ "$OUT" == '{"session_id":"'"$SID"'","response":"the answer"}' && "$(cat "$CD/response.json")" == "$OUT" ]]
check "a store that reads again → the stale _broken field leaves response.json" $? "out=$OUT file=$(cat "$CD/response.json")"

h=$(new_home); CD=$(mk_call "$h"); echo codex > "$CD/agent_kind.txt"; store "$h" a "$(offer "$SID" $((NOW_MS + 10)))"
wait_on "$h" "$CD"; [[ "$OUT" == "$(jq -c . "$CD/response.json")" ]]
check "a Codex callee is never read" $? "out=$OUT"
h=$(new_home); CD=$(mk_call "$h"); echo box > "$CD/remote_target.txt"; store "$h" a "$(offer "$SID" $((NOW_MS + 10)))"
wait_on "$h" "$CD"; [[ "$OUT" == "$(jq -c . "$CD/response.json")" ]]
check "a remote callee is never read (its store is on another machine)" $? "out=$OUT"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
