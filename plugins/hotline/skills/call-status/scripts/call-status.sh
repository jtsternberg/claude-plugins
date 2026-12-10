#!/usr/bin/env bash
# =============================================================================
# Call Status: print the hotline call registry as JSON lines, one per callee.
#
# It runs the shared registry reader at <plugin>/scripts/call-registry.mjs — the
# same one the switchboard server uses: no registry writes, no switchboard process
# or browser. The one other thing it does is relay each Claude callee's
# "You should know" notes (additive `you_should_know` / `you_should_know_broken`),
# which reads the mod's store and that callee's transcript and collects new notes
# into its last call dir's you_should_know.jsonl, so a note seen here is kept.
#
# Usage:
#   call-status.sh [--plugin-root <dir>] [sessions-dir]
#
# --plugin-root is how the skill hands over the installed plugin directory, so
# the reader is addressed from the plugin root rather than by counting parent
# directories. Omit the flag entirely and the script falls back to its own
# location, which keeps a direct invocation (and the tests) working; pass it with
# no value and it exits 2, because a --plugin-root that resolves to nothing is a
# broken invocation, not a request for the fallback.
#
# Defaults to $HOTLINE_SESSIONS_DIR, else ~/.agents-hotline/sessions. An empty or
# missing registry prints nothing and exits 0. A malformed registry file is
# skipped with a stderr warning; every other entry still comes through.
# =============================================================================
set -uo pipefail

PLUGIN_ROOT=""
ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help)
      echo "Usage: call-status.sh [--plugin-root <dir>] [sessions-dir]"
      echo ""
      echo "Prints one JSON object per hotline callee: caller_session_id, caller_path,"
      echo "target, callee_session_id, mode, started, last_contact, exchange_count,"
      echo "host_handle, transport, remote."
      exit 0
      ;;
    --plugin-root|--plugin-root=*)
      if [[ "$1" == --plugin-root ]]; then
        PLUGIN_ROOT="${2-}"
        [[ $# -ge 2 ]] && shift 2 || shift
      else
        PLUGIN_ROOT="${1#*=}"
        shift
      fi
      if [[ -z "$PLUGIN_ROOT" ]]; then
        echo "call-status: --plugin-root needs a directory (omit the flag to use the script's own location)" >&2
        exit 2
      fi
      ;;
    *)
      ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ -n "$PLUGIN_ROOT" ]]; then
  READER="$PLUGIN_ROOT/scripts/call-registry.mjs"
else
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  READER="$SCRIPT_DIR/../../../scripts/call-registry.mjs"
fi

if ! command -v node >/dev/null 2>&1; then
  echo "call-status: node not found on PATH — install Node.js to read the call registry" >&2
  exit 1
fi

if [[ ! -f "$READER" ]]; then
  echo "call-status: shared registry reader not found at $READER" >&2
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  exec node "$READER" ${ARGS[@]+"${ARGS[@]}"}
fi

# A Claude callee's "You should know" notes for the connection's last exchange
# (scripts/you-should-know.sh, ysk_late): a note can land after the callee's final
# STATUS, when nothing else is waiting on it. Only notes the caller has not been
# shown (you_should_know_shown.jsonl) are added, and this does not mark them shown:
# a poller sees one until a waiter or dial relays it, not every collected note on
# every poll. The registry reader names a dir only when it holds a seed, so every
# other record (Codex dirs aside: ysk_late skips those) costs a string split and is
# passed on byte-for-byte, as is any record with nothing to add.
#
# A full read costs ~0.13s per dir and a registry holds dozens of seeded ones,
# most of them idle, so each dir keeps its last answer in
# you_should_know_status.cache and reuses it while ysk_key_world and ysk_key_dir
# still hold. The world key is the one taken BEFORE the read, so a note shown
# mid-read changes it and the next poll reads again; the dir key is taken after,
# so this read's own collecting does not force a second read.
# shellcheck source=../../../scripts/you-should-know.sh
source "$(dirname "$READER")/you-should-know.sh"
YSK_STATUS_CACHE=you_should_know_status.cache
# A --remote callee's store is fetched once per box per TTL bucket for all its
# dirs (you-should-know.sh, _ysk_remote_payload), and a remote dir idle longer
# than HOTLINE_YSK_REMOTE_MAX_AGE_HOURS (default 24, the switchboard's stale line;
# idle = since the record's last_contact and the transcript mirror's mtime) is
# not fetched at all: a poll would otherwise pay a hop for every old call.
YSK_REMOTE_SHARED=true
YSK_REMOTE_MAX_AGE_S=86400
[[ "${HOTLINE_YSK_REMOTE_MAX_AGE_HOURS:-}" =~ ^[1-9][0-9]*$ ]] && YSK_REMOTE_MAX_AGE_S=$(( HOTLINE_YSK_REMOTE_MAX_AGE_HOURS * 3600 ))
ysk_remote_idle() { # <call-dir> <record-line> → 0 when the remote dir is past the max age
  local lc=0 m
  [[ -s "$1/remote_target.txt" ]] || return 1
  [[ "$2" =~ \"last_contact\":([0-9]+) ]] && lc=${BASH_REMATCH[1]}
  m=$(stat -c %Y "$1/remote_transcript.jsonl" 2>/dev/null || stat -f %m "$1/remote_transcript.jsonl" 2>/dev/null)
  [[ "$m" =~ ^[0-9]+$ ]] && (( m > lc )) && lc=$m
  (( $(date +%s) - lc > YSK_REMOTE_MAX_AGE_S ))
}
ysk_late_cached() { # <call-dir> <sid> → ysk_late's output
  local d="$1" sid="$2" world dirk k1 k2 cached out rc=0
  world=$(ysk_key_world "$d" "$sid") || world=""
  dirk=$(ysk_key_dir "$d")
  # Three lines: the two keys, then the answer (one JSON line, or empty).
  if [[ -n "$world" && -s "$d/$YSK_STATUS_CACHE" ]] \
     && { IFS= read -r k1; IFS= read -r k2; IFS= read -r cached; } < "$d/$YSK_STATUS_CACHE" 2>/dev/null \
     && [[ "$k1" == "$world" && "$k2" == "$dirk" ]]; then
    printf '%s' "$cached"
    return 0
  fi
  # A read that overran its bound or failed still prints the collected, unshown
  # notes, but read nothing, so it is not cached: a cached blind read would hide
  # the store's note until the entry or the dir changed.
  # A remote dir's failed fetch IS cached, for its key's time bucket only: else an
  # unreachable box would cost a read deadline per dir on every poll.
  out=$(HOTLINE_YSK_LOCK_TRIES=3 ysk_late "$d" "$sid" 2>/dev/null) || rc=$?
  printf '%s' "$out"
  [[ -n "$world" ]] && { (( rc == 0 )) || [[ $rc -eq $YSK_READ_FAILED && "$world" == *" remote="* ]]; } || return 0
  dirk=$(ysk_key_dir "$d")
  { printf '%s\n%s\n%s\n' "$world" "$dirk" "$out" > "$d/$YSK_STATUS_CACHE.$$" \
      && mv -f "$d/$YSK_STATUS_CACHE.$$" "$d/$YSK_STATUS_CACHE"; } 2>/dev/null
  rm -f "$d/$YSK_STATUS_CACHE.$$" 2>/dev/null
  return 0
}
node "$READER" --call-dirs ${ARGS[@]+"${ARGS[@]}"} | while IFS= read -r raw; do
  dir=${raw%%$'\t'*} line=${raw#*$'\t'}
  if [[ -z "$dir" || ! -d "$dir" ]]; then
    printf '%s\n' "$line"
    continue
  fi
  # The reader's own JSON.stringify output, and session ids are plain tokens, so
  # a match needs no jq.
  sid=""
  [[ "$line" =~ \"callee_session_id\":\"([A-Za-z0-9_-]+)\" ]] && sid=${BASH_REMATCH[1]}
  [[ -n "$sid" ]] || sid=$(tr -d '[:space:]' < "$dir/session_id.txt" 2>/dev/null)
  if ysk_remote_idle "$dir" "$line"; then
    printf '%s\n' "$line"
    continue
  fi
  ysk=$(ysk_late_cached "$dir" "$sid")
  if [[ -n "$ysk" ]] \
     && out=$(jq -c --argjson y "$ysk" '. + (if ($y.notes | length) > 0 then {you_should_know: $y.notes} else {} end)
          + (if $y.broken != null then {you_should_know_broken: $y.broken} else {} end)' <<<"$line" 2>/dev/null); then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$line"
  fi
done
exit "${PIPESTATUS[0]}"
