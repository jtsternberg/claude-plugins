#!/usr/bin/env bash
# =============================================================================
# You Should Know: read the notes Claude Code's built-in "You should know" mod
# (cc-plugin-you-should-know@builtin) showed above a callee's prompt.
#
# A hotline callee's terminal has no human watching it, so a note the mod shows
# there is never read unless something relays it. The waiter does
# (wait-for-response.sh → ysk_relay below), collecting them in
# call_dir/you_should_know.jsonl; this file is the one reader.
#
# Run as a CLI — prints ONE JSON line, always exits 0 once arguments parse:
#   you-should-know.sh --session <id> [--config-dir <dir>] [--since <epoch-ms>]
#                      [--transcript <jsonl>] [--headless]
#   → {"notes":[{"tag","line","explanation","shownAt"}],"broken":null|"<reason>"}
#
# Source it for the call-dir glue: ysk_mark_seed (launchers), ysk_relay (waiter),
# ysk_late (a follow-up dial, call-status) and ysk_mark_shown (waiter, dial).
#
# What the mod keeps, in <plugins dir>/store/cc-plugin-you-should-know_builtin-<hash>.json
# (the hash changes across Claude Code releases, hence the glob):
#   {known, seen, looksToSkip, typedPastInARow,
#    sessions:[{id, askedTurn?, offeredTurn?, tag?, view?}]}
# Only the LATEST view per session survives; `view.kind == "offer"` is an unread
# note ({line, explanation, shownAt}). The other known kinds are UI states after a
# human interacted with the note — nothing to relay, but not drift either.
#
# The canary: a session the mod should have checked by now but has no entry for
# means the reader no longer understands the store. The mod gets a check
# opportunity at each main-agent turn's step index 6, 12, … (0-based; the index
# resets each turn), and stamps askedTurn on the session's entry when it checks.
# But it backs off on ignored notes — unwatched callees ignore every one — via the
# account-global typedPastInARow / looksToSkip keys, skipping up to 16
# opportunities BEFORE stamping. So the canary fires at 17 opportunities, or at 1
# when the store shows no back-off (both keys 0). With no store file there is no
# back-off to read, and 1 opportunity is the threshold.
#
# The store also holds at most 32 sessions: each write evicts the oldest entries
# past 32, preferring ones without a recently shown offer. With many callees an
# askedTurn-only entry is routinely evicted, so in a full store a missing entry is
# no evidence at all. There the canary fires only when the store file has not been
# written since the callee's first check opportunity (plus HOTLINE_YSK_CANARY_GRACE,
# default 120s): the mod wrote nothing anywhere after it should have checked.
#
# The mod only runs when a surface is attached, so a headless (`claude -p`)
# callee legitimately has no entry and no store file, and every canary is skipped
# for it.
#
# The plugins dir is probed at <config-dir>/plugins/store, then
# ~/.claude/plugins/store: whether Claude Code puts plugins under
# CLAUDE_CONFIG_DIR was not settled from the bundle.
# =============================================================================

YSK_KNOWN_KINDS='["offer","asked","making","ready","explaining","explained","off","failed"]'
YSK_MARK_FILE=you_should_know_since.txt
# The mod's session cap (Co=32 in the bundle).
STORE_SESSION_CAP=32

# A call dir's seed: notes shown at or before it are not relayed. Written once at
# dial time and never moved, so a resumed or adopted session's older notes never
# reach this caller. Two hand-offs from a follow-up dial to its launcher, both set
# by dial.sh only (it unsets them on entry, and the headless launcher scrubs them
# from the callee, so a callee's own dials never inherit them):
#   HOTLINE_YSK_SEED_MS — taken before the dial read the previous exchange's late
#     notes: a note shown between that read and this seed would otherwise belong
#     to neither exchange.
#   HOTLINE_YSK_CARRY — a file of the previous exchange's still-unshown notes. They
#     become this call's first collected notes, written before the follow-up is
#     delivered, so a dial killed after delivery (the prompt wipes the store) still
#     leaves them for this call's waiter.
ysk_mark_seed() { # <call-dir>
  [[ -d "${1:-}" && ! -e "$1/$YSK_MARK_FILE" ]] || return 0
  local at="${HOTLINE_YSK_SEED_MS:-}" carry="${HOTLINE_YSK_CARRY:-}"
  [[ "$at" =~ ^[0-9]+$ ]] || at="$(date +%s)000"
  if [[ -n "$carry" && -s "$carry" && ! -e "$1/$YSK_NOTES_FILE" ]]; then
    { cp "$carry" "$1/$YSK_NOTES_FILE.tmp.$$" && mv -f "$1/$YSK_NOTES_FILE.tmp.$$" "$1/$YSK_NOTES_FILE"; } 2>/dev/null || true
    rm -f "$1/$YSK_NOTES_FILE.tmp.$$" 2>/dev/null || true
  fi
  printf '%s\n' "$at" > "$1/$YSK_MARK_FILE" 2>/dev/null || true
}

# Collect-then-show. New notes are appended to call_dir/you_should_know.jsonl
# BEFORE anything is printed, and every run prints the whole collected list: a
# waiter killed between reading and emitting loses nothing, at the price of a
# re-run showing a note again. The append is read-dedupe-write, so it runs under a
# per-call mkdir lock; a run that cannot get it within HOTLINE_YSK_LOCK_TRIES
# tenths of a second skips collecting rather than holding up its caller, and
# still prints what it read.
YSK_NOTES_FILE=you_should_know.jsonl

_ysk_lock() { # <lock-dir> → 0 when held
  local l="$1" i m tries="${HOTLINE_YSK_LOCK_TRIES:-50}"
  for ((i = 0; i < tries; i++)); do
    mkdir "$l" 2>/dev/null && return 0
    # A holder that died leaves the dir behind; past 60s it is not a live holder.
    m=$(stat -c %Y "$l" 2>/dev/null || stat -f %m "$l" 2>/dev/null)
    [[ "$m" =~ ^[0-9]+$ ]] && (( $(date +%s) - m > 60 )) && rmdir "$l" 2>/dev/null && continue
    sleep 0.1
  done
  return 1
}

# The read (transcript path + reader) runs under a deadline, HOTLINE_YSK_READ_TIMEOUT
# seconds (default 5, send.py's bound too): its callers hold up a waiter's `done`
# or a follow-up's delivery. Past it the read's whole process group is killed —
# the reader's jq children would otherwise keep the output pipe open — and the
# run counts as having read nothing. Nothing is collected or marked shown, so the
# note stays in the store for the next contact. A read that failed any other way
# (the reader exited non-zero or printed no {notes,broken} object) is just as
# blind and returns YSK_READ_FAILED, so no caller mistakes it for "nothing new".
YSK_TIMED_OUT=124
YSK_READ_FAILED=125
# Checked once, when this file is sourced: a 0, negative or non-numeric value would
# time out every read and relay nothing, so it falls back to the default instead.
YSK_READ_TIMEOUT="${HOTLINE_YSK_READ_TIMEOUT:-5}"
if ! [[ "$YSK_READ_TIMEOUT" =~ ^[0-9]*\.?[0-9]+$ && "$YSK_READ_TIMEOUT" =~ [1-9] ]]; then
  echo "you-should-know: HOTLINE_YSK_READ_TIMEOUT='$YSK_READ_TIMEOUT' is not a positive number of seconds; using 5" >&2
  YSK_READ_TIMEOUT=5
fi
_ysk_read() { # <cwd> <reader args...>
  local cwd="$1" tp
  shift
  if [[ -n "$cwd" ]]; then
    tp=$(bash "$(dirname "${BASH_SOURCE[0]}")/transcript-path.sh" --cwd "$cwd" --session "$2" 2>/dev/null) \
      && set -- "$@" --transcript "$tp"
  fi
  bash "${BASH_SOURCE[0]}" "$@" 2>/dev/null
}
_ysk_bounded() { # <cmd...> → its stdout; exits YSK_TIMED_OUT when killed at the deadline
  local secs="$YSK_READ_TIMEOUT"
  # set -m, in this subshell only, puts each background job in its own process
  # group, so one kill reaches every child.
  # Interrupted itself (a waiter's process group sent TERM), it takes both groups
  # down with it: they are not in that group, and an orphaned read would go on
  # writing into a scratch dir its caller has already removed.
  (
    set -m
    pid="" dog=""
    trap 'kill -9 -- ${pid:+"-$pid"} ${dog:+"-$dog"} 2>/dev/null; exit 143' TERM INT HUP
    "$@" </dev/null & pid=$!
    { sleep "$secs"; kill -9 -- "-$pid"; } </dev/null >/dev/null 2>&1 & dog=$!
    rc=0; wait "$pid" || rc=$?
    kill -9 -- "-$dog" 2>/dev/null || true
    if (( rc == 137 )); then rc=$YSK_TIMED_OUT; fi
    exit "$rc"
  ) 2>/dev/null
}

# A remote (--remote) callee's store is on its box, under that box's default
# config dir (remote dials refuse HOTLINE_CLAUDE_CONFIG_DIR). One hop through
# herdr-remote.sh fetches the store files as a base64 tar — text, because
# hotline_remote_run captures stdout in a variable, and a tar, because the reader
# picks the newest store by mtime and the full-store canary compares it. Of the
# box's settings.json only a `ysk-off` line comes back (the mod explicitly off in
# enabledPlugins, parsed on the box with python3 or jq, else grepped): the file
# can carry secrets in its env block, and that key is all the reader uses.
# The command runs under `sh -c`, never the box's login shell as such (zsh aborts
# on a glob with no match), and its output is framed by YSK_REMOTE_BEGIN/END, so
# a startup banner before it is skipped and a cut-off read is caught. base64 never
# emits '@' or '-', so neither the frame nor a marker line can be read as data.
# COPYFILE_DISABLE keeps a macOS box's tar from adding ._ xattr members.
# They are unpacked into a per-run scratch HOME in the call dir, never this
# machine's store dir, and the unchanged reader runs against it. The hop, the
# unpack and the reader share ONE read deadline (_ysk_bounded around all three),
# so `done` or a follow-up waits at most HOTLINE_YSK_READ_TIMEOUT, not ssh's 60s.
# The hop gets 80% of it, so a slow box fails with the hop's own diagnostic
# (a Tailscale check URL, say) rather than the outer kill's.
# The canary reads the waiter's transcript mirror (remote_transcript.jsonl), so it
# needs no second hop; with no mirror yet it has no opportunities to count.
#
# Clocks: the seed is this machine's time, shownAt the box's. The same hop reads
# the box's clock, and a box more than 2s outside the hop's window gets the seed
# translated to its time; within that, skew is below the seed's own resolution.
YSK_REMOTE_BEGIN=@@hotline-ysk-begin@@
YSK_REMOTE_END=@@hotline-ysk-end@@
# One line on purpose: csh-family login shells reject a newline inside quotes.
YSK_REMOTE_SH='echo '"$YSK_REMOTE_BEGIN"'; echo "now $(date +%s)"; '\
'if cd "$HOME/.claude" 2>/dev/null; then '\
'off=; if [ -f settings.json ]; then '\
'if command -v python3 >/dev/null 2>&1; then off=$(python3 -c "import json,sys; d=json.load(open(sys.argv[1])); e=d.get(\"enabledPlugins\") if isinstance(d, dict) else None; print(\"off\" if isinstance(e, dict) and e.get(\"cc-plugin-you-should-know@builtin\") is False else \"on\")" settings.json 2>/dev/null); '\
'elif command -v jq >/dev/null 2>&1; then off=$(jq -r "if (.enabledPlugins | type) == \"object\" and .enabledPlugins[\"cc-plugin-you-should-know@builtin\"] == false then \"off\" else \"on\" end" settings.json 2>/dev/null); '\
'else grep -q "\"cc-plugin-you-should-know@builtin\"[[:space:]]*:[[:space:]]*false" settings.json 2>/dev/null && off=off; fi; fi; '\
'[ "$off" = off ] && echo ysk-off; '\
'set --; if cd plugins/store 2>/dev/null; then for f in cc-plugin-you-should-know_builtin-*.json; do [ -f "$f" ] && set -- "$@" "$f"; done; fi; '\
'if [ $# -gt 0 ]; then COPYFILE_DISABLE=1 tar cf - "$@" | base64; else echo ysk-none; fi; '\
'else echo ysk-none; fi; echo '"$YSK_REMOTE_END"
# → "ok <box clock skew, s>" then the framed lines (ysk-off?, then ysk-none or
# base64), or "err <reason>". Always exits 0: the reason is the answer.
_ysk_fetch_remote() { # <ssh-target>
  (
    declare -F hotline_remote_run >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/herdr-remote.sh"
    HOTLINE_HERDR_REMOTE="$1"
    HOTLINE_REMOTE_HOP_BUDGET=$(awk -v t="$YSK_READ_TIMEOUT" 'BEGIN { printf "%.2f", t * 0.8 }')
    local t0 t1 body now skew=0
    t0=$(date +%s)
    hotline_remote_run "sh -c $(hotline_remote_shquote "$YSK_REMOTE_SH")" \
      || { printf 'err %s\n' "$HOTLINE_REMOTE_ERR"; exit 0; }
    t1=$(date +%s)
    body=$(printf '%s\n' "$HOTLINE_REMOTE_OUT" | awk -v b="$YSK_REMOTE_BEGIN" -v e="$YSK_REMOTE_END" '
      { sub(/\r$/, "") } in_ && $0 == e { done_ = 1; exit } in_ { print } $0 == b { in_ = 1 }
      END { if (!done_) exit 3 }') \
      || { printf 'err the output from %s was cut off or not framed by %s … %s\n' "$1" "$YSK_REMOTE_BEGIN" "$YSK_REMOTE_END"; exit 0; }
    now=${body%%$'\n'*}; now=${now#now }
    if [[ "$now" =~ ^[0-9]+$ ]] && (( now < t0 - 2 || now > t1 + 2 )); then
      skew=$(( now - (t0 + t1) / 2 ))
    fi
    printf 'ok %s\n' "$skew"
    [[ "$body" == *$'\n'* ]] && printf '%s\n' "${body#*$'\n'}"
    exit 0
  )
}
# call-status's fetch: one per box per HOTLINE_YSK_REMOTE_TTL bucket, shared by
# every call dir on that box, in hotline's state dir rather than any one call dir
# (HOTLINE_YSK_REMOTE_CACHE_DIR overrides it). A failed fetch is cached too, so an
# unreachable box costs one read deadline a bucket, not one per dir. Set
# YSK_REMOTE_SHARED=true to use it; a waiter or a dial always fetches fresh.
_ysk_remote_payload() { # <ssh-target> → _ysk_fetch_remote's answer
  local target="$1" ttl dir key file f answer
  if [[ "${YSK_REMOTE_SHARED:-}" != true ]]; then _ysk_fetch_remote "$target"; return 0; fi
  ttl="${HOTLINE_YSK_REMOTE_TTL:-60}"; [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || ttl=60
  dir="${HOTLINE_YSK_REMOTE_CACHE_DIR:-$HOME/.agents-hotline/you-should-know/remote}"
  key="$(printf '%s' "$target" | tr -c 'A-Za-z0-9_-' '-' | cut -c1-40)-$(printf '%s' "$target" | cksum | awk '{print $1}')"
  file="$dir/$key.$(( $(date +%s) / ttl ))"
  [[ -s "$file" ]] && cat "$file" 2>/dev/null && return 0
  answer=$(_ysk_fetch_remote "$target")
  printf '%s\n' "$answer"
  # Best effort: a cache that cannot be written only costs the next dir a fetch.
  {
    (umask 077; mkdir -p "$dir") && printf '%s\n' "$answer" > "$file.$$" && mv -f "$file.$$" "$file"
    rm -f "$file.$$"
    for f in "$dir/$key".*; do
      [[ "$f" != "$file" && "${f##*.}" =~ ^[0-9]+$ && "${f%.*}" == "$dir/$key" ]] && rm -f "$f"
    done
  } 2>/dev/null
  return 0
}
# Unpacks _ysk_fetch_remote's answer into <scratch-home>/.claude. Output no
# healthy box sends is broken, never "no store": the box says ysk-none for that.
# Each step is checked on its own, because a pipeline's status is its last
# command's and bsdtar exits 0 on empty input. Only regular files named like a
# store file, at the archive root, are unpacked: a symlink member so named would
# have the reader read a file on THIS machine.
# → 0, or 1 with the reason on stdout.
YSK_STORE_MEMBER_RE='^cc-plugin-you-should-know_builtin-[A-Za-z0-9._-]+\.json$'
_ysk_unpack_remote() { # <payload-file> <scratch-home> <ssh-target>
  local p="$1" h="$2" body tarf="$2/store.tar" names types n l s="$2/.claude/plugins/store"
  mkdir -p "$s" || { printf 'could not create %s' "$s"; return 1; }
  body=$(tail -n +2 "$p")
  if [[ "${body%%$'\n'*}" == ysk-off ]]; then
    printf '{"enabledPlugins":{"cc-plugin-you-should-know@builtin":false}}\n' > "$h/.claude/settings.json"
    body=${body#ysk-off}; body=${body#$'\n'}
  fi
  [[ "$body" == ysk-none ]] && return 0
  [[ -n "$body" ]] || { printf '%s sent neither a store nor ysk-none' "$3"; return 1; }
  printf '%s\n' "$body" | base64 -d > "$tarf" 2>/dev/null \
    || { printf 'the store from %s is not valid base64' "$3"; return 1; }
  [[ -s "$tarf" ]] || { printf 'the store from %s decodes to nothing (not valid base64?)' "$3"; return 1; }
  names=$(tar tf "$tarf" 2>/dev/null) && types=$(tar tvf "$tarf" 2>/dev/null) && [[ -n "$names" ]] \
    || { printf 'the store from %s is not a readable tar archive' "$3"; return 1; }
  [[ "$(wc -l <<<"$names")" == "$(wc -l <<<"$types")" ]] \
    || { printf 'refused the store from %s: its member listing does not line up' "$3"; return 1; }
  while IFS= read -r n; do
    [[ "$n" =~ $YSK_STORE_MEMBER_RE ]] || { printf 'refused the store from %s: unexpected member %q' "$3" "$n"; return 1; }
  done <<<"$names"
  while IFS= read -r l; do
    [[ "$l" == -* && "$l" != *" link to "* && "$l" != *" -> "* ]] \
      || { printf 'refused the store from %s: not a regular file: %s' "$3" "$l"; return 1; }
  done <<<"$types"
  tar xf "$tarf" -C "$s" 2>/dev/null || { printf 'could not unpack the store fetched from %s' "$3"; return 1; }
  rm -f "$tarf"
  for n in "$s"/* "$s"/.[!.]*; do
    [[ -e "$n" || -L "$n" ]] || continue
    [[ -f "$n" && ! -L "$n" && "${n##*/}" =~ $YSK_STORE_MEMBER_RE ]] \
      || { rm -rf "$s"; printf 'refused the store from %s: unpacked %q' "$3" "${n##*/}"; return 1; }
  done
}
# The remote read: fetch, unpack, then the unchanged reader against the scratch
# HOME. Prints the reader's JSON; on a failed fetch or unpack, the reason in
# <scratch-home>/reason and exit 3 (the reader itself never exits 3).
_ysk_remote_read() { # <call-dir> <ssh-target> <scratch-home> <callee-session-id> <seed-ms>
  local d="$1" target="$2" h="$3" status skew reason args=()
  _ysk_remote_payload "$target" > "$h/payload"
  : > "$h/fetched"
  read -r status skew < "$h/payload"
  if [[ "$status" != ok ]]; then printf '%s' "${skew:-no answer from the fetch}" > "$h/reason"; return 3; fi
  [[ "$skew" =~ ^-?[0-9]+$ ]] || skew=0
  reason=$(_ysk_unpack_remote "$h/payload" "$h" "$target") || { printf '%s' "$reason" > "$h/reason"; return 3; }
  args=(--session "$4" --since "$(( $5 + skew * 1000 ))")
  [[ -s "$d/remote_transcript.jsonl" ]] && args+=(--transcript "$d/remote_transcript.jsonl")
  HOME="$h" bash "${BASH_SOURCE[0]}" "${args[@]}"
}

# The remote branch of ysk_relay, in a subshell of its own so its traps cannot
# touch its caller's: the scratch dir is removed however the read ends, an
# interrupted waiter or call-status included. → {notes,broken} JSON; exits 0,
# YSK_TIMED_OUT, or YSK_READ_FAILED with the reason as `broken`.
_ysk_remote_relay() ( # <call-dir> <ssh-target> <callee-session-id> <seed-ms>
  d="$1" target="$2" rh="" out="" rc=0 reason=""
  trap '[[ -n "$rh" ]] && rm -rf "$rh"' EXIT
  trap 'exit 143' TERM INT HUP
  rh=$(mktemp -d "$d/ysk_remote.XXXXXX") || rh=""
  if [[ -z "$rh" ]]; then
    reason="could not create a scratch dir in $d for the store fetched from $target"
  else
    out=$(_ysk_bounded _ysk_remote_read "$d" "$target" "$rh" "$3" "$4") || rc=$?
    if (( rc == 3 )); then
      reason=$(cat "$rh/reason" 2>/dev/null); reason=${reason:-the fetch failed without a reason}
    elif (( rc == YSK_TIMED_OUT )) && [[ ! -e "$rh/fetched" ]]; then
      reason="ssh to $target timed out (the hop and the read share HOTLINE_YSK_READ_TIMEOUT=${YSK_READ_TIMEOUT}s)"
    fi
  fi
  if [[ -n "$reason" ]]; then
    jq -nc --arg r "maybe the you-should-know relay is broken: reading the store on $target: $reason" '{notes:[], broken:$r}'
    exit "$YSK_READ_FAILED"
  fi
  printf '%s' "$out"
  exit "$rc"
)

# Prints {"notes":[every note collected for this call],"broken":…}; prints
# nothing for a call this does not apply to (Codex, or a call dir dialed before
# seeds existed). Never fails its caller, except that a read that overran or
# failed prints the collected notes alone and returns YSK_TIMED_OUT or
# YSK_READ_FAILED. A remote fetch that failed prints them with the reason as
# `broken` and returns YSK_READ_FAILED: the store was not looked at.
ysk_relay() { # <call-dir> <callee-session-id>
  local d="$1" sid="$2" since kind cwd out args=() f lock broken rc=0 target
  [[ -n "$sid" && -s "$d/$YSK_MARK_FILE" ]] || return 0
  kind=$(tr -d "[:space:]" 2>/dev/null < "$d/agent_kind.txt")
  [[ "${kind:-claude}" == claude ]] || return 0
  since=$(tr -dc '0-9' < "$d/$YSK_MARK_FILE")
  [[ -n "$since" ]] || return 0
  args=(--session "$sid" --since "$since")
  target=$(tr -d '[:space:]' 2>/dev/null < "$d/remote_target.txt")
  if [[ -n "$target" ]]; then
    out=$(_ysk_remote_relay "$d" "$target" "$sid" "$since") || rc=$?
  else
    [[ -s "$d/claude_config_dir.txt" ]] && args+=(--config-dir "$(cat "$d/claude_config_dir.txt")")
    [[ "$(tr -d "[:space:]" 2>/dev/null < "$d/transport.txt")" == headless ]] && args+=(--headless)
    cwd=$(cat "$d/cwd.txt" 2>/dev/null)
    out=$(_ysk_bounded _ysk_read "$cwd" "${args[@]}") || { rc=$?; out=""; }
  fi
  (( rc == 0 || rc == YSK_TIMED_OUT )) || rc=$YSK_READ_FAILED
  if ! jq -e 'type == "object" and (.notes | type == "array") and has("broken")' <<<"$out" >/dev/null 2>&1; then
    out='{"notes":[],"broken":null}'
    (( rc == YSK_TIMED_OUT )) || rc=$YSK_READ_FAILED
  fi
  f="$d/$YSK_NOTES_FILE" lock="$d/you_should_know.lock"
  if jq -e '.notes | length > 0' <<<"$out" >/dev/null && _ysk_lock "$lock"; then
    # Rewritten whole through a rename, never appended: a run killed mid-append
    # would leave a partial last line. Unparsable lines are dropped on the way.
    if { _ysk_collected "$f"; jq -c '.notes[]' <<<"$out"; } \
         | jq -sc 'reduce .[] as $n ({seen: {}, out: []};
             "\($n.shownAt)\u0000\($n.line)" as $k
             | if .seen[$k] then . else .seen[$k] = true | .out += [$n] end) | .out[]' \
         > "$f.tmp.$$" 2>/dev/null; then
      mv -f "$f.tmp.$$" "$f" 2>/dev/null
    fi
    rm -f "$f.tmp.$$" 2>/dev/null
    rmdir "$lock" 2>/dev/null
  fi
  broken=$(jq -c '.broken' <<<"$out")
  # A run that skipped collecting still shows what it read, after the collected
  # ones: the store may not hold it by the next run.
  { _ysk_collected "$f"; jq -c '.notes[]' <<<"$out"; } \
    | jq -sc --argjson b "$broken" 'reduce .[] as $n ({seen: {}, out: []};
        "\($n.shownAt)\u0000\($n.line)" as $k
        | if .seen[$k] then . else .seen[$k] = true | .out += [$n] end) | {notes: .out, broken: $b}'
  return "$rc"
}

# Which notes a caller has been shown, by key (shownAt + line), one {shownAt, line}
# per line of you_should_know_shown.jsonl. By key, not by position: a note a run
# printed without collecting it (a held lock) is not in the collected file, so a
# count would mark whichever note is collected next. Written after the output is
# printed and under the collection lock, with a short try: a run killed first, or
# one that cannot get the lock, leaves them to be shown again, never dropped.
YSK_SHOWN_FILE=you_should_know_shown.jsonl

ysk_mark_shown() { # <call-dir> <notes-json-array>
  local d="${1:-}" f lock
  [[ -d "$d" ]] || return 0
  jq -e 'type == "array" and length > 0' <<<"${2:-}" >/dev/null 2>&1 || return 0
  f="$d/$YSK_SHOWN_FILE" lock="$d/you_should_know.lock"
  HOTLINE_YSK_LOCK_TRIES=3 _ysk_lock "$lock" || return 0
  if { _ysk_collected "$f"; jq -c '.[] | {shownAt, line}' <<<"$2"; } \
       | jq -sc 'unique_by([.shownAt, .line])[]' > "$f.tmp.$$" 2>/dev/null; then
    mv -f "$f.tmp.$$" "$f" 2>/dev/null || true
  fi
  rm -f "$f.tmp.$$" 2>/dev/null || true
  rmdir "$lock" 2>/dev/null || true
  return 0
}

# A follow-up dial's (and call-status's) read: the mod's check runs in the
# background, so a note can land after the callee's final STATUS, once that
# exchange's waiter has returned; and the follow-up prompt counts toward the two
# that wipe a note, so the dial reads before it delivers. Prints
# {"notes":[read or collected, never shown],"broken":…}, or nothing when there is
# nothing to show; hand `.notes` to ysk_mark_shown once printed. Returns
# YSK_TIMED_OUT, after printing, when ysk_relay's read overran.
ysk_late() { # <call-dir> <callee-session-id>
  local out shown rc=0
  out=$(ysk_relay "$1" "$2") || rc=$?
  [[ -n "$out" ]] || return "$rc"
  shown=$(_ysk_collected "$1/$YSK_SHOWN_FILE" | jq -sc '.') || shown=""
  jq -c --argjson s "${shown:-[]}" '
    (reduce $s[] as $n ({}; .["\($n.shownAt)\u0000\($n.line)"] = true)) as $m
    | {notes: [.notes[] | select($m["\(.shownAt)\u0000\(.line)"] | not)], broken}
    | select((.notes | length) > 0 or .broken != null)' <<<"$out" 2>/dev/null
  return "$rc"
}

# ysk_late's answer for a call dir is a function of ysk_key_world + ysk_key_dir,
# so a poller (call-status) can reuse its last answer while both hold. Both use
# builtins where they can: they run for every seeded dir on every poll.
#
# The world: the seed, the callee's OWN store entry — not the store file's mtime,
# which every session on the account moves — and, only when the store has no
# entry for the callee (the canary's case), the transcript's mtime and size plus
# what the canary reads of the store (below). Exits non-zero when a store file
# does not parse.
#
# A remote callee's store cannot be looked at without the hop the read itself
# makes, so its world is the seed and a time bucket of HOTLINE_YSK_REMOTE_TTL
# seconds (default 60): a poller reads each remote dir at most once a bucket,
# and the fetch under it is one per box per bucket (_ysk_remote_payload), so an
# unreachable box costs one read deadline a bucket, not one per dir or poll.
ysk_key_world() { # <call-dir> <callee-session-id>
  local d="$1" sid="$2" cfg="" seed="" cwd="" dir f files=() key entry="" tp tm sm grace target="" ttl
  { read -r cfg < "$d/claude_config_dir.txt"; } 2>/dev/null
  { read -r seed < "$d/$YSK_MARK_FILE"; } 2>/dev/null
  { read -r target < "$d/remote_target.txt"; } 2>/dev/null
  if [[ -n "$target" ]]; then
    ttl="${HOTLINE_YSK_REMOTE_TTL:-60}"; [[ "$ttl" =~ ^[1-9][0-9]*$ ]] || ttl=60
    printf 'seed=%s remote=%s bucket=%s\n' "$seed" "$target" $(( $(date +%s) / ttl ))
    return 0
  fi
  for dir in ${cfg:+"$cfg/plugins/store"} "$HOME/.claude/plugins/store"; do
    for f in "$dir"/cc-plugin-you-should-know_builtin-*.json; do
      [[ -f "$f" ]] && files+=("$f")
    done
    (( ${#files[@]} )) && break
  done
  # The reader takes the newest parseable file, so with several, their order counts.
  if (( ${#files[@]} > 1 )); then
    files=()
    while IFS= read -r f; do files+=("$f"); done < <(ls -t "$dir"/cc-plugin-you-should-know_builtin-*.json 2>/dev/null)
  fi
  key="seed=$seed files=${#files[@]}"
  # With no entry, what the canary reads instead: a store under the cap gives its
  # size and back-off; a full one, only whether it is full.
  if (( ${#files[@]} )); then
    entry=$(jq -c --arg s "$sid" --argjson cap "$STORE_SESSION_CAP" '
      ([.sessions[]? | select(type == "object" and .id == $s)] | last) as $e
      | [input_filename, $e] + if $e != null then []
        elif (.sessions | length?) >= $cap then ["full"]
        else [(.sessions | length?), .typedPastInARow, .looksToSkip] end' "${files[@]}" 2>/dev/null) || return 1
    key+=" ${entry//$'\n'/ }"
  fi
  if (( ${#files[@]} == 0 )) || [[ "${entry%%$'\n'*}" == *'",null'* ]]; then
    { read -r cwd < "$d/cwd.txt"; } 2>/dev/null
    tp=$(bash "${BASH_SOURCE[0]%/*}/transcript-path.sh" --cwd "$cwd" --session "$sid" 2>/dev/null) || tp=""
    tm=$(stat -c '%Y %s' "$tp" 2>/dev/null || stat -f '%m %z' "$tp" 2>/dev/null)
    key+=" transcript=$tm"
    # A full store is the canary's only when it was last written more than the
    # grace before the callee's first check opportunity — which is no later than
    # the transcript's mtime. A store written since then reads quiet for good, so
    # its later writes (any session's) need not re-read this dir; nor do they with
    # no transcript, which has no opportunity at all.
    if [[ -n "$tm" && "${entry%%$'\n'*}" == *'",null,"full"]' ]]; then
      sm=$(stat -c '%Y' "${files[0]}" 2>/dev/null || stat -f '%m' "${files[0]}" 2>/dev/null)
      grace="${HOTLINE_YSK_CANARY_GRACE:-120}"; [[ "$grace" =~ ^[0-9]+$ ]] || grace=120
      if [[ "$sm" =~ ^[0-9]+$ && "${tm%% *}" =~ ^[0-9]+$ ]] && (( sm + grace >= ${tm%% *} )); then
        key+=" store=fresh"
      else
        key+=" store=$sm grace=$grace"
      fi
    fi
  fi
  printf '%s\n' "$key"
}
# The call dir's side: its collected and shown files and the settings toggle, by
# content.
ysk_key_dir() { # <call-dir>
  local d="$1" cfg="" sums
  { read -r cfg < "$d/claude_config_dir.txt"; } 2>/dev/null
  sums=$(cksum "${cfg:-$HOME/.claude}/settings.json" "$d/$YSK_NOTES_FILE" "$d/$YSK_SHOWN_FILE" 2>/dev/null)
  printf 'dir: %s\n' "${sums//$'\n'/ }"
}

# The collected notes, one per line, skipping any line that does not parse.
_ysk_collected() { # <notes-file>
  [[ -s "$1" ]] || return 0
  jq -cR 'fromjson? | select(type == "object")' "$1" 2>/dev/null
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

# ----------------------------------------------------------------------------- CLI
set -uo pipefail
SESSION="" CONFIG_DIR="" SINCE=0 TRANSCRIPT="" HEADLESS=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --session)    SESSION="${2-}";    shift 2 ;;
    --config-dir) CONFIG_DIR="${2-}"; shift 2 ;;
    --since)      SINCE="${2-}";      shift 2 ;;
    --transcript) TRANSCRIPT="${2-}"; shift 2 ;;
    --headless)   HEADLESS=true;      shift ;;
    *) echo "you-should-know: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ -n "$SESSION" ]] || { echo "you-should-know: --session is required" >&2; exit 2; }
[[ "$SINCE" =~ ^[0-9]+$ ]] || { echo "you-should-know: --since must be epoch ms" >&2; exit 2; }
# More than the mod's largest back-off (looksToSkip caps at 16).
CANARY_MAX_SKIP_PLUS_ONE=17
CANARY_GRACE="${HOTLINE_YSK_CANARY_GRACE:-120}"
[[ "$CANARY_GRACE" =~ ^[0-9]+$ ]] || CANARY_GRACE=120

quiet()  { printf '{"notes":[],"broken":null}\n'; exit 0; }
broken() { jq -nc --arg r "maybe the you-should-know relay is broken: $1" '{notes:[], broken:$r}'; exit 0; }

# The mod's check opportunities in the callee's transcript, as
# {"ops": <n>, "first": <epoch seconds of the first one, or null>}: per main-agent
# turn, floor((steps-1)/6), where steps are distinct assistant message ids (one
# streamed message spans several rows) and a turn runs between real user prompts
# (a tool_result-only user row continues it); sidechains excluded. The first
# opportunity is the row that brought a turn to its 7th step.
transcript_checks() {
  [[ -n "$TRANSCRIPT" && -f "$TRANSCRIPT" ]] || { echo '{"ops":0,"first":null}'; return; }
  grep -F -e '"type":"assistant"' -e '"type":"user"' "$TRANSCRIPT" 2>/dev/null \
    | jq -cnR 'def ops: if . > 0 then ((. - 1) / 6 | floor) else 0 end;
      def epoch: (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch null);
      reduce (inputs | fromjson? | select(type == "object" and (.isSidechain | not))) as $r
        ({cur: {}, sum: 0, first: null};
         if $r.type == "user" then
           (($r.message.content // "") as $c
            | if ($c | type) == "array" and ($c | length) > 0 and all($c[]; .type == "tool_result")
              then . else .sum += (.cur | length | ops) | .cur = {} end)
         elif $r.type == "assistant" then
           .cur[($r.message.id // $r.uuid // "?") | tostring] = true
           | if .first == null and (.cur | length) == 7
             then .first = (($r.timestamp // "") | if . == "" then null else epoch end) else . end
         else . end)
      | {ops: (.sum + (.cur | length | ops)), first}' 2>/dev/null || echo '{"ops":0,"first":null}'
}
check_opportunities() { transcript_checks | jq -r '.ops'; }

ACCOUNT_DIR="${CONFIG_DIR:-$HOME/.claude}"
# An explicit false is the only "off": a builtin's absent key is read as its
# default, which is on.
[[ "$(jq -r '.enabledPlugins["cc-plugin-you-should-know@builtin"] | tostring' "$ACCOUNT_DIR/settings.json" 2>/dev/null)" == false ]] && quiet

STORE_FILES=()
for dir in ${CONFIG_DIR:+"$CONFIG_DIR/plugins/store"} "$HOME/.claude/plugins/store"; do
  for f in "$dir"/cc-plugin-you-should-know_builtin-*.json; do
    [[ -f "$f" ]] && STORE_FILES+=("$f")
  done
  (( ${#STORE_FILES[@]} )) && break
done

if (( ${#STORE_FILES[@]} == 0 )); then
  $HEADLESS && quiet
  # The store is shared by every session on the account, so it is absent only
  # until the mod's first check anywhere; give this callee that long.
  (( $(check_opportunities) >= 1 )) && broken "no store file (cc-plugin-you-should-know_builtin-*.json) under ${CONFIG_DIR:+$CONFIG_DIR/plugins/store or }$HOME/.claude/plugins/store"
  quiet
fi

# Newest by mtime first; an older one is a previous release's leftover. Only when
# none of them parse is the store unreadable.
STORE=""
while IFS= read -r f; do
  jq -e 'type == "object"' "$f" >/dev/null 2>&1 && { STORE="$f"; break; }
done < <(ls -t "${STORE_FILES[@]}" 2>/dev/null)
[[ -n "$STORE" ]] || broken "store file is not parseable JSON: ${STORE_FILES[*]}"

jq -e '.sessions | type == "array"' "$STORE" >/dev/null 2>&1 \
  || broken "store .sessions is not an array: $STORE"

ENTRY=$(jq -c --arg s "$SESSION" '[.sessions[] | select(type == "object" and .id == $s)] | last // empty' "$STORE")
if [[ -z "$ENTRY" ]]; then
  $HEADLESS && quiet
  CHECKS=$(transcript_checks)
  OPS=$(jq -r '.ops' <<<"$CHECKS")
  if (( $(jq '.sessions | length' "$STORE") >= STORE_SESSION_CAP )); then
    # Full store: the entry may simply have been evicted. Only a store the mod
    # has not written since it should have checked this callee is evidence.
    FIRST=$(jq -r '.first // empty' <<<"$CHECKS")
    MTIME=$(stat -c %Y "$STORE" 2>/dev/null || stat -f %m "$STORE" 2>/dev/null)
    if [[ "$FIRST" =~ ^[0-9]+$ && "$MTIME" =~ ^[0-9]+$ ]] && (( FIRST - MTIME > CANARY_GRACE )); then
      broken "store $STORE (full, $STORE_SESSION_CAP sessions) was last written $((FIRST - MTIME))s before callee session $SESSION's first check opportunity"
    fi
    quiet
  fi
  NO_BACKOFF=$(jq -r '(.typedPastInARow // 0) == 0 and (.looksToSkip // 0) == 0' "$STORE" 2>/dev/null)
  if (( OPS >= CANARY_MAX_SKIP_PLUS_ONE )) || { (( OPS >= 1 )) && [[ "$NO_BACKOFF" == true ]]; }; then
    broken "callee session $SESSION had $OPS check opportunities (store back-off: $(jq -c '{typedPastInARow, looksToSkip}' "$STORE")) but has no entry in $STORE"
  fi
  quiet
fi

jq -e 'has("view") and .view != null' <<<"$ENTRY" >/dev/null || quiet
KIND=$(jq -r '.view.kind | if type == "string" then . else "<\(type)>" end' <<<"$ENTRY")
jq -e --arg k "$KIND" 'index($k) != null' <<<"$YSK_KNOWN_KINDS" >/dev/null \
  || broken "unknown view kind '$KIND' for session $SESSION in $STORE"
[[ "$KIND" == offer ]] || quiet
jq -e '(.view.line | type == "string") and (.view.shownAt | type == "number")' <<<"$ENTRY" >/dev/null \
  || broken "offer view for session $SESSION lacks line/shownAt in $STORE"

jq -c --argjson since "$SINCE" '
  {notes: (if .view.shownAt > $since
           then [{tag: (.tag // "You should know"), line: .view.line,
                  explanation: (.view.explanation // ""), shownAt: .view.shownAt}]
           else [] end),
   broken: null}' <<<"$ENTRY"
