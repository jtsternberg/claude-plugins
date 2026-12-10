#!/usr/bin/env bash
# =============================================================================
# you-should-know.sh for a remote (--remote) callee: the mod's store lives on the
# other box, so the relay fetches it over the same ssh hop herdr-remote.sh makes.
#
# The "remote box" is the harness's ssh stub with SSH_STUB_HOME pointed at a
# scratch dir that is NOT the local scratch HOME, and the local HOME holds a store
# with a DIFFERENT note for the same session: a relay that read this machine's
# store instead of the box's would relay the wrong line, not just no line.
# =============================================================================
set -u
# shellcheck source=lib/herdr-transport-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/herdr-transport-harness.sh"
READER="$HOTLINE_DIR/scripts/you-should-know.sh"
SID="11111111-2222-4333-8444-555555555555"
NOW_MS=$(( $(date +%s) * 1000 ))

offer() { # <session> <shownAt> <line> → a store document holding one offer
  jq -nc --arg s "$1" --argjson at "$2" --arg l "$3" \
    '{known:[], seen:[], looksToSkip:0, typedPastInARow:0,
      sessions:[{id:$s, tag:"Heads up", view:{kind:"offer", line:$l, explanation:"why", shownAt:$at}}]}'
}
store() { # <home> <json>
  mkdir -p "$1/.claude/plugins/store"
  printf '%s\n' "$2" > "$1/.claude/plugins/store/cc-plugin-you-should-know_builtin-abc123.json"
}
ysk_env() { # → scratch with an ssh stub, a local home and a separate remote home
  local t; t=$(mktemp -d "$ROOT/ysk-XXXXXX")
  mkdir -p "$t/bin" "$t/home" "$t/rhome" "$t/calls"
  make_ssh_stub "$t/bin"
  store "$t/home" "$(offer "$SID" $((NOW_MS + 10)) "from THIS machine's store")"
  printf '%s' "$t"
}
mk_call() { # <scratch> [remote-target] → a finished call dir
  local d; d=$(mktemp -d "$1/calls/call-XXXXXX")
  jq -nc --arg s "$SID" '{session_id:$s, response:"the answer"}' > "$d/response.json"
  touch "$d/done"; echo claude > "$d/agent_kind.txt"; echo /remote/cwd > "$d/cwd.txt"
  [[ -n "${2:-}" ]] && printf '%s\n' "$2" > "$d/remote_target.txt"
  printf '%s\n' "$NOW_MS" > "$d/you_should_know_since.txt"
  printf '%s' "$d"
}
# The waiter learns the target from remote_target.txt alone (HOTLINE_HERDR_REMOTE
# is emptied), as it does in production.
wait_on() { # <scratch> <call-dir> [env...]
  local t="$1" d="$2"; shift 2
  OUT=$(env PATH="$t/bin:$PATH" HOME="$t/home" SSH_LOG="$t/ssh.log" SSH_STUB_HOME="$t/rhome" \
    HOTLINE_HERDR_REMOTE= HOTLINE_POLL_SLEEP=0.1 "$@" bash "$WAIT_RESPONSE" "$d" --timeout 10 2>"$t/err.txt"); RC=$?
}
late_on() { # <scratch> <call-dir> [env...] → LATE
  local t="$1" d="$2"; shift 2
  LATE=$(env PATH="$t/bin:$PATH" HOME="$t/home" SSH_LOG="$t/ssh.log" SSH_STUB_HOME="$t/rhome" "$@" \
    bash -c 'source "$1"; ysk_late "$2" "$3"' _ "$READER" "$d" "$SID" 2>/dev/null)
}

echo ""
echo "you-should-know relay, remote callee:"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "from the box's store")"
wait_on "$t" "$CD"
[[ $RC -eq 0 && "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["from the box'"'"'s store"]' \
   && "$(jq -r '.response' <<<"$OUT")" == "the answer" ]] && ! jq -e 'has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "an unread note in the box's store is relayed, not this machine's" $? "rc=$RC out=$OUT err=$(cat "$t/err.txt")"
[[ "$(jq -r '.you_should_know[0].line' "$CD/response.json")" == "from the box's store" \
   && "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 \
   && "$(jq -r .line "$CD/you_should_know_shown.jsonl" 2>/dev/null)" == "from the box's store" ]]
check "…written to response.json, collected once, marked shown" $? \
  "file=$(cat "$CD/response.json") collected=$(cat "$CD/you_should_know.jsonl" 2>/dev/null)"
[[ "$(grep -c 'you-should-know' "$t/ssh.log")" == 1 ]] && grep -q '^tester@no-such-box.invalid :: ' "$t/ssh.log"
check "…in ONE ssh hop to the recorded target" $? "ssh=$(cat "$t/ssh.log" 2>/dev/null)"
grep -F -- '-o BatchMode=yes' "$t/ssh.log.argv" | grep -F -- '-o ControlPath=' | grep -qE -- '(^| )-n '
check "…which carries the shared option set and -n" $? "argv=$(cat "$t/ssh.log.argv" 2>/dev/null)"
! ls -d "$CD"/ysk_remote.* >/dev/null 2>&1 \
  && [[ "$(jq -r '.sessions[0].view.line' "$t/home/.claude/plugins/store/cc-plugin-you-should-know_builtin-abc123.json")" == "from THIS machine's store" ]]
check "…leaving no fetched copy behind and this machine's store untouched" $? "$(ls "$CD")"

late_on "$t" "$CD"
[[ -z "$LATE" ]]
check "a second relay (follow-up dial / call-status) does not repeat it" $? "late=$LATE"
wait_on "$t" "$CD"
[[ "$(wc -l < "$CD/you_should_know.jsonl" | tr -d ' ')" == 1 ]]
check "…and a second waiter run does not collect it twice" $? "collected=$(cat "$CD/you_should_know.jsonl")"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "unreachable")"
wait_on "$t" "$CD" SSH_STUB_FAIL=1
[[ $RC -eq 0 && "$(jq -r '.you_should_know_broken' <<<"$OUT")" == "maybe the you-should-know relay is broken"*"Could not resolve hostname"* \
   && "$(jq -r '.response' <<<"$OUT")" == "the answer" ]] && ! jq -e 'has("you_should_know")' <<<"$OUT" >/dev/null
check "an ssh failure → you_should_know_broken naming the reason, exit 0" $? "rc=$RC out=$OUT"
[[ ! -e "$CD/you_should_know_shown.jsonl" ]]
check "…nothing marked shown" $?
wait_on "$t" "$CD"
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == unreachable ]] && ! jq -e 'has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "…and once the box answers, the note is relayed and the _broken field cleared" $? "out=$OUT"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "slow")"
S0=$(date +%s)
wait_on "$t" "$CD" SSH_STUB_SLEEP=20 HOTLINE_YSK_READ_TIMEOUT=1
EL=$(( $(date +%s) - S0 ))
[[ $RC -eq 0 && $EL -le 6 && "$(jq -r '.you_should_know_broken' <<<"$OUT")" == *"timed out"* ]]
check "a hung ssh is cut at HOTLINE_YSK_READ_TIMEOUT → _broken, the waiter not stalled" $? "rc=$RC elapsed=${EL}s out=$OUT"

# One budget for the whole read: a hop within its share, then a slow unpack, still
# ends at the deadline: neither the hop nor the reader gets a budget of its own.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "slow unpack")"
printf '#!/usr/bin/env bash\n[[ "$1" == xf ]] && sleep 4\nexec command -p tar "$@"\n' > "$t/bin/tar"; chmod +x "$t/bin/tar"
S0=$EPOCHREALTIME
late_on "$t" "$CD" SSH_STUB_SLEEP=1 HOTLINE_YSK_READ_TIMEOUT=2
EL=$(awk -v a="$S0" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.1f", b - a }')
awk -v e="$EL" 'BEGIN { exit !(e < 3.0) }' && ! ls -d "$CD"/ysk_remote.* >/dev/null 2>&1
check "a 1s hop then a 4s unpack ends at HOTLINE_YSK_READ_TIMEOUT=2 (hop + read, one budget)" $? "elapsed=${EL}s late=$LATE"
rm -f "$t/bin/tar"

# Interrupted mid-read (the waiter's process group sent TERM, as Ctrl-C or
# timeout(1) do): the scratch dir goes with it, and nothing recreates it after.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "interrupted")"
set -m
env PATH="$t/bin:$PATH" HOME="$t/home" SSH_LOG="$t/ssh.log" SSH_STUB_HOME="$t/rhome" HOTLINE_HERDR_REMOTE= \
  HOTLINE_POLL_SLEEP=0.1 SSH_STUB_SLEEP=2 HOTLINE_YSK_READ_TIMEOUT=6 bash "$WAIT_RESPONSE" "$CD" --timeout 10 >/dev/null 2>&1 &
WPID=$!
set +m
for _ in $(seq 1 50); do ls -d "$CD"/ysk_remote.* >/dev/null 2>&1 && break; sleep 0.1; done
SEEN=$(ls -d "$CD"/ysk_remote.* 2>/dev/null)
kill -TERM -- "-$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null
sleep 0.5; GONE_NOW=$(ls -d "$CD"/ysk_remote.* 2>/dev/null)
sleep 2.5; GONE_LATER=$(ls -d "$CD"/ysk_remote.* 2>/dev/null)
[[ -n "$SEEN" && -z "$GONE_NOW" && -z "$GONE_LATER" ]]
check "SIGTERM to the waiter mid-read removes its ysk_remote.* scratch dir, for good" $? \
  "seen=$SEEN now=$GONE_NOW later=$GONE_LATER"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
wait_on "$t" "$CD"
[[ $RC -eq 0 && "$OUT" == "$(jq -c . "$CD/response.json")" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "no store on the box and no transcript → quiet, response byte-identical" $? "out=$OUT"

# The canary reads the waiter's transcript mirror: no second hop.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer other-session 5000 "someone else")"
{ printf '{"type":"user","message":{"content":"go"}}\n'
  for i in 1 2 3 4 5 6 7 8; do printf '{"type":"assistant","message":{"id":"m%s"}}\n' "$i"; done; } > "$CD/remote_transcript.jsonl"
wait_on "$t" "$CD"
[[ "$(jq -r '.you_should_know_broken' <<<"$OUT")" == *"$SID"*"check opportunities"* && "$(grep -c . "$t/ssh.log")" == 1 ]]
check "canary: an 8-step turn in the mirror, no entry in the box's store → _broken, one hop" $? \
  "out=$OUT ssh=$(cat "$t/ssh.log" 2>/dev/null)"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "muted")"
printf '{"enabledPlugins":{"cc-plugin-you-should-know@builtin":false}}\n' > "$t/rhome/.claude/settings.json"
wait_on "$t" "$CD"
[[ "$OUT" == "$(jq -c . "$CD/response.json")" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "the mod disabled in the BOX's settings.json → quiet" $? "out=$OUT"

# The key read as enabledPlugins' own, not matched anywhere in the file: a false
# under another key leaves the mod on.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "still on")"
printf '{"enabledPlugins":{"cc-plugin-you-should-know@builtin":true},\n "notes":{"cc-plugin-you-should-know@builtin": false}}\n' > "$t/rhome/.claude/settings.json"
wait_on "$t" "$CD"
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "still on" ]] && ! jq -e 'has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "…read from enabledPlugins on the box, not grepped from anywhere in the file" $? "out=$OUT"

# The box's login shell is not the command's shell.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
mkdir -p "$t/rhome/.claude/plugins/store"
wait_on "$t" "$CD" SSH_STUB_FAILGLOB=1
[[ $RC -eq 0 && "$OUT" == "$(jq -c . "$CD/response.json")" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "a login shell that aborts on an unmatched glob (zsh), no store → quiet, not _broken" $? "out=$OUT"
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "under zsh")"
wait_on "$t" "$CD" SSH_STUB_FAILGLOB=1
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "under zsh" ]]
check "…and with a store, its note is relayed" $? "out=$OUT"

t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "muted")"
printf '{"enabledPlugins":{"cc-plugin-you-should-know@builtin":false}}\n' > "$t/rhome/.claude/settings.json"
wait_on "$t" "$CD" SSH_STUB_BANNER="Welcome to the box"
[[ "$OUT" == "$(jq -c . "$CD/response.json")" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "a shell banner before the output, mod off on the box → still quiet" $? "out=$OUT"
rm "$t/rhome/.claude/settings.json"
wait_on "$t" "$CD" SSH_STUB_BANNER="Welcome to the box"
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == muted ]] && ! jq -e 'has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "…and with the mod on, the note behind the banner is relayed" $? "out=$OUT"

# The box's clock an hour ahead: the seed is this machine's, shownAt the box's.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
mkdir -p "$t/rbin"
printf '#!/usr/bin/env bash\nif [[ "$1" == +%%s ]]; then echo $(( $(command -p date +%%s) + 3600 )); else exec command -p date "$@"; fi\n' > "$t/rbin/date"
chmod +x "$t/rbin/date"
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 3600000 - 60000)) "shown on the box a minute BEFORE the dial")"
wait_on "$t" "$CD" SSH_STUB_PATH="$t/rbin"
[[ $RC -eq 0 ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$OUT" >/dev/null
check "a box clock 1h ahead: a note shown before the dial (box time) is not relayed" $? "out=$OUT"
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 3600000 + 60000)) "after the dial, box time")"
wait_on "$t" "$CD" SSH_STUB_PATH="$t/rbin"
[[ "$(jq -c '[.you_should_know[].line]' <<<"$OUT")" == '["after the dial, box time"]' ]]
check "…and one shown after it is" $? "out=$OUT"

# Output no healthy box sends: each must read as broken, never as "no store".
box_says() { # <scratch> <file> <framed body lines...> → the box's whole stdout
  local t="$1" f="$2"; shift 2
  { echo "@@hotline-ysk-begin@@"; echo "now $(date +%s)"; printf '%s\n' "$@"; echo "@@hotline-ysk-end@@"; } > "$f"
}
expect_broken() { # <label> <scratch> <unused> <pattern> <box-output-file> — a fresh call dir each
  CD=$(mk_call "$2" "tester@no-such-box.invalid")
  wait_on "$2" "$CD" SSH_STUB_OUTPUT_FILE="$5"
  [[ $RC -eq 0 && "$(jq -r '.you_should_know_broken' <<<"$OUT")" == "maybe the you-should-know relay is broken"*$4* ]] \
    && ! jq -e 'has("you_should_know")' <<<"$OUT" >/dev/null && ! ls -d "$CD"/ysk_remote.* >/dev/null 2>&1
  check "$1" $? "out=$OUT"
}
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
box_says "$t" "$t/out" '!!!notb64'
expect_broken "corrupt base64 from the box → _broken, not quiet" "$t" "$CD" "base64" "$t/out"
box_says "$t" "$t/out" "$(printf 'not a tar' | base64)"
expect_broken "base64 that is not a tar archive → _broken" "$t" "$CD" "tar" "$t/out"
box_says "$t" "$t/out"
expect_broken "a frame with neither a store nor ysk-none → _broken" "$t" "$CD" "neither" "$t/out"
printf '@@hotline-ysk-begin@@\nnow %s\n%s\n' "$(date +%s)" "$(printf 'cut' | base64)" > "$t/out"
expect_broken "output cut off before the end marker → _broken" "$t" "$CD" "cut off" "$t/out"

# Only regular store files at the archive root are unpacked. A symlink named like
# a store file would make the reader read a file on THIS machine.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
mkdir -p "$t/evil"
ln -s "$t/home/.claude/plugins/store/cc-plugin-you-should-know_builtin-abc123.json" "$t/evil/cc-plugin-you-should-know_builtin-zzz.json"
box_says "$t" "$t/out" "$(cd "$t/evil" && COPYFILE_DISABLE=1 tar cf - cc-plugin-you-should-know_builtin-zzz.json | base64)"
expect_broken "a symlink member named like a store file → refused, _broken, nothing relayed" "$t" "$CD" "refused" "$t/out"
rm -rf "$t/evil"; mkdir -p "$t/evil/sub"
offer "$SID" $((NOW_MS + 10)) "smuggled" > "$t/evil/sub/cc-plugin-you-should-know_builtin-a.json"
box_says "$t" "$t/out" "$(cd "$t/evil" && COPYFILE_DISABLE=1 tar cf - sub | base64)"
expect_broken "a directory member (store files below the root) → refused" "$t" "$CD" "refused" "$t/out"
rm -rf "$t/evil"; mkdir -p "$t/evil"
offer "$SID" $((NOW_MS + 10)) "extra" > "$t/evil/cc-plugin-you-should-know_builtin-a.json"; echo hi > "$t/evil/run.sh"
box_says "$t" "$t/out" "$(cd "$t/evil" && COPYFILE_DISABLE=1 tar cf - cc-plugin-you-should-know_builtin-a.json run.sh | base64)"
expect_broken "a member not named like a store file → refused" "$t" "$CD" "refused" "$t/out"

echo ""
echo "call-status, remote callee:"
CALL_STATUS="$HOTLINE_DIR/skills/call-status/scripts/call-status.sh"
cs_reg() { # <scratch> <last-contact-epoch-s> <call-dir>... → a registry naming each dir
  local t="$1" lc="$2" reg="$1/sessions" i=0 conns='{}' d; shift 2
  mkdir -p "$reg"
  for d in "$@"; do
    i=$((i + 1))
    conns=$(jq -c --arg k "/remote/cwd$i" --arg cd "$d" --arg s "$SID" --argjson lc "$lc" \
      '.[$k] = {session_id:$s, mode:"work_order", started:1, last_contact:$lc, exchange_count:1, last_call_dir:$cd}' <<<"$conns")
  done
  jq -n --argjson c "$conns" '{caller_session_id:"caller-r", caller:"/tmp/caller", connections:$c}' > "$reg/caller-r.json"
}
cs_run() { # <scratch> [env...] → CS (one JSON line per record)
  local t="$1"; shift
  CS=$(env PATH="$t/bin:$PATH" HOME="$t/home" SSH_LOG="$t/ssh.log" SSH_STUB_HOME="$t/rhome" \
    HOTLINE_SESSIONS_DIR="$t/sessions" "$@" bash "$CALL_STATUS" 2>/dev/null)
}
cs_on() { # <scratch> <call-dir> [env...] → CS
  local t="$1" d="$2"; shift 2
  cs_reg "$t" "$(date +%s)" "$d"; cs_run "$t" "$@"
}
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "late on the box")"
cs_on "$t" "$CD"; cs_on "$t" "$CD"
[[ "$(jq -c '.you_should_know | map(.line)' <<<"$CS")" == '["late on the box"]' && "$(grep -c . "$t/ssh.log")" == 1 \
   && ! -e "$CD/you_should_know_shown.jsonl" ]]
check "a late note on the box rides the record; a second poll reuses the cached answer (one hop)" $? \
  "cs=$CS ssh=$(cat "$t/ssh.log" 2>/dev/null)"
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
cs_on "$t" "$CD" SSH_STUB_FAIL=1; cs_on "$t" "$CD" SSH_STUB_FAIL=1
[[ "$(jq -r '.you_should_know_broken' <<<"$CS")" == *"Could not resolve hostname"* && "$(grep -c . "$t/ssh.log")" == 1 ]]
check "an unreachable box → _broken on the record, cached for the bucket (one hop for two polls)" $? \
  "cs=$CS ssh=$(cat "$t/ssh.log" 2>/dev/null)"

# One fetch per box per bucket, shared by every call dir on it, cached outside them.
t=$(ysk_env); CD1=$(mk_call "$t" "tester@no-such-box.invalid"); CD2=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "one box")"
cs_reg "$t" "$(date +%s)" "$CD1" "$CD2"; cs_run "$t"
[[ "$(jq -sc 'map(.you_should_know | map(.line))' <<<"$CS")" == '[["one box"],["one box"]]' && "$(grep -c . "$t/ssh.log")" == 1 \
   && -n "$(ls "$t/home/.agents-hotline/you-should-know/remote/" 2>/dev/null)" ]] \
   && ! ls "$CD1" "$CD2" | grep -q -e ysk_remote -e payload
check "two call dirs on one box → one hop, both records carry the note, the fetch cached outside the dirs" $? \
  "cs=$CS ssh=$(cat "$t/ssh.log" 2>/dev/null)"
t=$(ysk_env); CD1=$(mk_call "$t" "tester@no-such-box.invalid"); CD2=$(mk_call "$t" "tester@no-such-box.invalid")
# The poll's own cost, measured on the same two dirs with the box answering, is
# the baseline: the stubbed hop alone takes ~0.4s here.
store "$t/rhome" "$(offer other-session 5000 "x")"
cs_reg "$t" "$(date +%s)" "$CD1" "$CD2"
S0=$EPOCHREALTIME; cs_run "$t"; BASE=$(awk -v a="$S0" -v b="$EPOCHREALTIME" 'BEGIN { print b - a }')
rm -rf "$t/home/.agents-hotline" "$t/ssh.log" "$CD1/you_should_know_status.cache" "$CD2/you_should_know_status.cache"
S0=$EPOCHREALTIME
cs_run "$t" SSH_STUB_SLEEP=10 HOTLINE_YSK_READ_TIMEOUT=2
EL=$(awk -v a="$S0" -v b="$EPOCHREALTIME" -v c="$BASE" 'BEGIN { printf "%.1f", b - a - c }')
# One hop's share of the deadline is 1.6s; one per dir would add 3.2s.
[[ "$(jq -sc 'map(.you_should_know_broken != null)' <<<"$CS")" == '[true,true]' && "$(grep -c . "$t/ssh.log")" == 1 ]] \
  && awk -v e="$EL" 'BEGIN { exit !(e < 2.4) }'
check "an unreachable box, two call dirs → one timeout for the poll, not one per dir" $? \
  "over baseline=${EL}s cs=$CS ssh=$(cat "$t/ssh.log" 2>/dev/null)"

# Remote dirs idle past HOTLINE_YSK_REMOTE_MAX_AGE_HOURS (default 24, the
# switchboard's stale line) are not fetched: last contact or the mirror's mtime.
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "old call")"
cs_reg "$t" $(( $(date +%s) - 25 * 3600 )) "$CD"; cs_run "$t"
[[ ! -e "$t/ssh.log" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' <<<"$CS" >/dev/null
check "a remote call dir last contacted 25h ago → skipped, no hop, record unchanged" $? "cs=$CS ssh=$(cat "$t/ssh.log" 2>/dev/null)"
cs_run "$t" HOTLINE_YSK_REMOTE_MAX_AGE_HOURS=48
[[ "$(jq -c '.you_should_know | map(.line)' <<<"$CS")" == '["old call"]' && "$(grep -c . "$t/ssh.log")" == 1 ]]
check "…read again under HOTLINE_YSK_REMOTE_MAX_AGE_HOURS=48" $? "cs=$CS"
t=$(ysk_env); CD=$(mk_call "$t" "tester@no-such-box.invalid")
store "$t/rhome" "$(offer "$SID" $((NOW_MS + 10)) "mirror moved")"
printf '{"type":"user","message":{"content":"go"}}\n' > "$CD/remote_transcript.jsonl"
cs_reg "$t" $(( $(date +%s) - 25 * 3600 )) "$CD"; cs_run "$t"
[[ "$(jq -c '.you_should_know | map(.line)' <<<"$CS")" == '["mirror moved"]' ]]
check "…but one whose transcript mirror moved recently is read" $? "cs=$CS"

echo ""
echo "you-should-know relay, local callee (unchanged):"
t=$(ysk_env); CD=$(mk_call "$t")
wait_on "$t" "$CD"
[[ "$(jq -r '.you_should_know[0].line' <<<"$OUT")" == "from THIS machine's store" && ! -e "$t/ssh.log" ]]
check "a local call reads this machine's store and makes no ssh hop" $? "out=$OUT ssh=$(cat "$t/ssh.log" 2>/dev/null)"

herdr_suite_finish
