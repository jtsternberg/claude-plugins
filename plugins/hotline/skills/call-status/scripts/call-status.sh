#!/usr/bin/env bash
# =============================================================================
# Call Status: print the hotline call registry as JSON lines, one per callee.
#
# It runs the shared registry reader at <plugin>/scripts/call-registry.mjs — the
# same one the switchboard server uses: no registry writes, no switchboard process
# or browser. The one other thing it does is relay each local Claude callee's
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
# shellcheck source=../../../scripts/you-should-know.sh
source "$(dirname "$READER")/you-should-know.sh"
node "$READER" --call-dirs ${ARGS[@]+"${ARGS[@]}"} | while IFS= read -r raw; do
  dir=${raw%%$'\t'*} line=${raw#*$'\t'}
  if [[ -z "$dir" || ! -d "$dir" ]]; then
    printf '%s\n' "$line"
    continue
  fi
  sid=$(jq -r '.callee_session_id // empty' <<<"$line" 2>/dev/null)
  [[ -n "$sid" ]] || sid=$(tr -d '[:space:]' < "$dir/session_id.txt" 2>/dev/null)
  # A read that overran its bound still prints the collected, unshown notes.
  ysk=$(HOTLINE_YSK_LOCK_TRIES=3 ysk_late "$dir" "$sid" 2>/dev/null) || true
  if [[ -n "$ysk" ]] \
     && out=$(jq -c --argjson y "$ysk" '. + (if ($y.notes | length) > 0 then {you_should_know: $y.notes} else {} end)
          + (if $y.broken != null then {you_should_know_broken: $y.broken} else {} end)' <<<"$line" 2>/dev/null); then
    printf '%s\n' "$out"
  else
    printf '%s\n' "$line"
  fi
done
exit "${PIPESTATUS[0]}"
