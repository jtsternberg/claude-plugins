#!/usr/bin/env bash
# =============================================================================
# Headless Call (Async): Fire a headless call in the background
#
# Starts claude -p in the background, captures the session ID as soon as
# it appears in the stream, writes it to a known file, and continues
# collecting the full response.
#
# Output files (written under ${HOTLINE_CALL_HOME:-/tmp}/hotline-call-<random>/):
#   session_id.txt  — written as soon as session ID appears in stream
#   response.json   — written when call completes: {"session_id":"..","response":".."},
#                     plus `"awaiting_review":true` or `"blocked":true` when the
#                     turn ended on that STATUS
#   error.txt       — written if the call fails
#   done            — empty sentinel file, created when call finishes
#
# Usage:
#   headless-call-async.sh --cwd <path> --prompt <text> [--resume <id>] [--name <name>] [--fork-session]
#                          [--agent claude|codex]
#
# --agent codex runs `codex exec --json -o <last-message> -` instead: the same
# stdin prompt, the same call-dir files, session_id.txt from its thread.started
# event (the codex thread id) and response.json from the last-message file. No
# resume/fork/--name/--tools for codex: dial.sh refuses them before this runs.
#   # Returns immediately with: {"call_dir": "/tmp/hotline-call-xxxxx"}
#   # Then poll for done file and read response.json
# =============================================================================
set -euo pipefail

if [[ "${1:-}" == "--help" ]]; then
  echo "Usage: headless-call-async.sh --cwd <path> --prompt <text> [--resume <id>] [--name <name>] [--fork-session] [--tools <tools>]"
  echo ""
  echo "Fires a headless call in the background. Returns immediately with the call_dir."
  echo "Session ID written to call_dir/session_id.txt as soon as available."
  echo "Full response written to call_dir/response.json when complete."
  echo ""
  echo "  --tools <tools>  Override allowed tools (default: \"Bash Read Edit Write Grep Glob\")"
  exit 0
fi

CWD=""
PROMPT=""
PROMPT_FILE=""
RESUME_ID=""
SESSION_NAME=""
FORK_SESSION=false
ALLOWED_TOOLS="Bash Read Edit Write Grep Glob"
AGENT_KIND="claude"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cwd) CWD="$2"; shift 2 ;;
    --prompt) PROMPT="$2"; shift 2 ;;
    --prompt-file) PROMPT_FILE="$2"; shift 2 ;;
    --resume) RESUME_ID="$2"; shift 2 ;;
    --name) SESSION_NAME="$2"; shift 2 ;;
    --fork-session) FORK_SESSION=true; shift ;;
    --tools) ALLOWED_TOOLS="$2"; shift 2 ;;
    --agent) AGENT_KIND="$2"; shift 2 ;;
    *) shift ;;
  esac
done

# A running process or this transport cannot guarantee the requested account.
if [[ ${HOTLINE_CODEX_HOME+x} ]]; then
  echo '{"error":"HOTLINE_CODEX_HOME requires a fresh local herdr tab/workspace launch; this entry point cannot guarantee process identity"}'
  exit 1
fi

# --prompt-file is preferred, and dial.sh always uses it. `claude -p` reads its
# prompt from STDIN when no positional prompt is given (verified live against
# claude 2.1.226 with --output-format stream-json), so the payload can reach the
# receiver without ever appearing in an argv that `ps` publishes to every local
# user (claude-plugins-86ka). --prompt is kept for direct callers and is written
# to a private temp file below rather than passed through.
if [[ -n "$PROMPT_FILE" ]]; then
  if [[ ! -f "$PROMPT_FILE" ]]; then
    jq -nc --arg p "$PROMPT_FILE" '{error: ("--prompt-file does not exist: " + $p)}'
    exit 1
  fi
  PROMPT=$(cat "$PROMPT_FILE")
fi

if [[ -z "$PROMPT" ]]; then
  echo '{"error": "No prompt provided"}'
  exit 1
fi

# --fork-session COPIES the resumed session's transcript into a new id. With no
# --resume target there is nothing to copy, so claude forks an EMPTY session — the
# call appears to succeed but the receiver reports "fresh session, nothing run here".
# In hotline usage --fork-session is only ever valid alongside --resume, so refuse
# the combination instead of silently forking nothing.
if $FORK_SESSION && [[ -z "$RESUME_ID" ]]; then
  echo '{"error": "--fork-session requires --resume <id>; forking with no resume target silently creates an empty session"}'
  exit 1
fi

# HOTLINE_CALLEE_ENV rides the callee's argv as a settings env block — see
# scripts/callee-env.sh. dial.sh refuses a malformed value at its args stage; this
# repeats the check for a direct invocation rather than launching without it.
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/callee-env.sh"
callee_env_validate || { jq -nc --arg e "HOTLINE_CALLEE_ENV: $CALLEE_ENV_ERR" '{error: $e}'; exit 1; }
CALLEE_SETTINGS=$(callee_env_settings_json)
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/claude-config-dir.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/you-should-know.sh"
if [[ "$AGENT_KIND" == claude && -n "${HOTLINE_CLAUDE_CONFIG_DIR:-}" ]] \
   && ! claude_config_dir_validate "$HOTLINE_CLAUDE_CONFIG_DIR" HOTLINE_CLAUDE_CONFIG_DIR; then
  jq -nc --arg e "$CLAUDE_CONFIG_DIR_ERR" '{error: $e}'; exit 1
fi

# Create call directory. HOTLINE_CALL_HOME overrides the base (default /tmp) so
# test suites can point every call dir at a directory they own and wipe on exit,
# instead of leaving hundreds of /tmp/hotline-call-* dirs behind (claude-plugins-cjgn).
# Production is unchanged: unset → /tmp.
CALL_DIR=$(mktemp -d "${HOTLINE_CALL_HOME:-/tmp}/hotline-call-XXXXX")
# Which backend owns this call dir. Headless places no host, so it writes no host
# handle — this file is the only positive evidence of its backend a reader gets.
# See wait-for-session.sh's dispatch block for the whole contract.
echo headless > "$CALL_DIR/transport.txt"
echo "$AGENT_KIND" > "$CALL_DIR/agent_kind.txt"
claude_config_dir_record "$CALL_DIR" "$AGENT_KIND"
ysk_mark_seed "$CALL_DIR"
# Persist receiver cwd + [MODE:]/[CALLER:]/[SESSION:] tags from the ringing
# prompt so wait-for-session.sh can register the call in the sessions registry.
# The prompt goes on STDIN, so it needs a file inside the call dir either way:
# the background worker outlives this shell, so it cannot inherit a here-string.
# 0600 in a 0700 mktemp dir — a work order is exactly what other local users must
# not be able to read.
STDIN_PROMPT="$CALL_DIR/prompt.txt"
( umask 077; printf '%s' "$PROMPT" > "$STDIN_PROMPT" )
chmod 600 "$STDIN_PROMPT" 2>/dev/null || true

if [[ -n "$PROMPT_FILE" ]]; then
  bash "$(dirname "${BASH_SOURCE[0]}")/persist-call-meta.sh" "$CALL_DIR" "$CWD" --prompt-file "$PROMPT_FILE"
else
  bash "$(dirname "${BASH_SOURCE[0]}")/persist-call-meta.sh" "$CALL_DIR" "$CWD" --prompt-file "$STDIN_PROMPT"
fi

# Build the command. NO positional prompt: it arrives on stdin (see above).
CMD=(claude -p --allowedTools $ALLOWED_TOOLS --output-format stream-json --verbose)
[[ -n "${HOTLINE_CLAUDE_MODEL:-}" ]] && CMD+=(--model "$HOTLINE_CLAUDE_MODEL")
if [[ -n "${HOTLINE_CLAUDE_ARGS:-}" ]]; then
  read -r -a _claude_extra <<<"$HOTLINE_CLAUDE_ARGS"
  CMD+=(${_claude_extra[@]+"${_claude_extra[@]}"})
fi
# Callee system-prompt override. The FILE form, never the raw
# --append-system-prompt string: a multi-line prompt on argv is readable via
# `ps`, the same leak the work-order payload is kept off argv to avoid.
[[ -n "${HOTLINE_CLAUDE_APPEND_SYSTEM_PROMPT_FILE:-}" ]] && \
  CMD+=(--append-system-prompt-file "$HOTLINE_CLAUDE_APPEND_SYSTEM_PROMPT_FILE")
[[ -n "$CALLEE_SETTINGS" ]] && CMD+=(--settings "$CALLEE_SETTINGS")

if [[ -n "$RESUME_ID" ]]; then
  CMD+=(--resume "$RESUME_ID")
fi

if [[ "$AGENT_KIND" == "codex" ]]; then
  if [[ -n "$RESUME_ID" ]] || $FORK_SESSION; then
    echo '{"error": "--agent codex headless starts a new codex exec; --resume/--fork-session are claude-only here"}'
    rm -rf "$CALL_DIR"; exit 1
  fi
  CMD=(codex exec --json -o "$CALL_DIR/last_message.txt" -c check_for_update_on_startup=false)
  [[ -n "${HOTLINE_CODEX_MODEL:-}" ]] && CMD+=(-m "$HOTLINE_CODEX_MODEL")
  case "${HOTLINE_DANGEROUSLY_SKIP_PERMISSIONS:-}" in
    1|true|TRUE|yes|YES) CMD+=(--dangerously-bypass-approvals-and-sandbox) ;;
  esac
  while IFS= read -r -d '' _codex_env; do CMD+=(-c "$_codex_env"); done < <(callee_env_codex_config)
  if [[ -n "${HOTLINE_CODEX_ARGS:-}" ]]; then
    read -r -a _codex_extra <<<"$HOTLINE_CODEX_ARGS"
    CMD+=(${_codex_extra[@]+"${_codex_extra[@]}"})
  fi
  CMD+=(-)
  SESSION_NAME=""
fi

if [[ -n "$SESSION_NAME" ]]; then
  CMD+=(-n "$SESSION_NAME")
fi

if $FORK_SESSION; then
  CMD+=(--fork-session)
fi
# The callee's account. Unset leaves the inherited account alone, as it always has;
# the default dir is reached by unsetting it (claude-config-dir.sh). The knob itself
# is dial's: a callee inheriting it would treat every dial it makes as an explicit
# account choice, and its own CLAUDE_CONFIG_DIR already says which account it is.
# The HOTLINE_YSK_* hand-offs are this dial's alone (you-should-know.sh's
# ysk_mark_seed); dial.sh unsets them on entry as well.
CCD_ENV=(env -u HOTLINE_CLAUDE_CONFIG_DIR -u HOTLINE_YSK_SEED_MS -u HOTLINE_YSK_CARRY)
if [[ "$AGENT_KIND" == claude && -n "${HOTLINE_CLAUDE_CONFIG_DIR:-}" ]]; then
  if claude_config_dir_is_default "$HOTLINE_CLAUDE_CONFIG_DIR"; then CCD_ENV+=(-u CLAUDE_CONFIG_DIR)
  else CCD_ENV+=("CLAUDE_CONFIG_DIR=$HOTLINE_CLAUDE_CONFIG_DIR"); fi
fi
CMD=("${CCD_ENV[@]}" "${CMD[@]}")

# Determine working directory
if [[ -n "$CWD" ]]; then
  EXEC_DIR="$CWD"
elif [[ -n "$RESUME_ID" ]]; then
  EXEC_DIR=""
else
  echo '{"error": "No --cwd provided for first contact"}'
  rm -rf "$CALL_DIR"
  exit 1
fi

# Background worker: runs the call, extracts session ID early, writes response
(
  STREAM_FILE="$CALL_DIR/stream.jsonl"
  STDERR_FILE="$CALL_DIR/stderr.txt"
  SID_WRITTEN=false

  # Run claude and process the stream
  if [[ -n "$EXEC_DIR" ]]; then
    (cd "$EXEC_DIR" && "${CMD[@]}" <"$STDIN_PROMPT" 2>"$STDERR_FILE") | while IFS= read -r line; do
      echo "$line" >> "$STREAM_FILE"
      if ! $SID_WRITTEN; then
        SID=$(echo "$line" | jq -r '.session_id // .thread_id // empty' 2>/dev/null || true)
        if [[ -n "$SID" ]]; then
          echo "$SID" > "$CALL_DIR/session_id.txt"
          SID_WRITTEN=true
        fi
      fi
    done || true
  else
    "${CMD[@]}" <"$STDIN_PROMPT" 2>"$STDERR_FILE" | while IFS= read -r line; do
      echo "$line" >> "$STREAM_FILE"
      if ! $SID_WRITTEN; then
        SID=$(echo "$line" | jq -r '.session_id // empty' 2>/dev/null || true)
        if [[ -n "$SID" ]]; then
          echo "$SID" > "$CALL_DIR/session_id.txt"
          SID_WRITTEN=true
        fi
      fi
    done || true
  fi

  # claude has exited, so the stdin copy of the prompt has served its purpose.
  # The receiver's own transcript is the record of what was asked.
  rm -f "$STDIN_PROMPT"

  # Parse final response
  #
  # NOTE: plugins/hotline/tests/wait-for-response_test.sh mirrors this
  # extraction block in `synthesize_response()` so the regression suite can
  # exercise the emission path without invoking `claude -p`. If you change
  # the logic below (result-line selection, fallback order, warning text),
  # update the test helper too or the tests will silently pass against a
  # stale mirror.
  if [[ ! -s "$STREAM_FILE" ]]; then
    STDERR_MSG=$(cat "$STDERR_FILE" 2>/dev/null || true)
    echo "${STDERR_MSG:-Claude CLI produced no output}" > "$CALL_DIR/error.txt"
    touch "$CALL_DIR/done"
    exit 0
  fi

  # codex exec has no claude `result` event: its turn ends with turn.completed (or
  # turn.failed), and -o wrote the final message. Shaped into the same RESULT_LINE
  # so everything below — fallbacks, STATUS markers, response.json — is shared.
  if [[ "$AGENT_KIND" == "codex" ]]; then
    CODEX_SID=$(jq -r 'select(.type == "thread.started") | .thread_id' "$STREAM_FILE" 2>/dev/null | head -1 || true)
    if grep -q '"type":"turn.completed"' "$STREAM_FILE" 2>/dev/null && [[ -f "$CALL_DIR/last_message.txt" ]]; then
      RESULT_LINE=$(jq -nc --arg sid "$CODEX_SID" --rawfile r "$CALL_DIR/last_message.txt" \
        '{type: "result", session_id: $sid, result: ($r | sub("\\n+$"; "")), num_turns: 1}' 2>/dev/null || true)
    else
      RESULT_LINE=""
      FAILED=$(jq -r 'select(.type == "turn.failed" or .type == "error") | (.error.message // .message // empty)' "$STREAM_FILE" 2>/dev/null | tail -1 || true)
      if [[ -n "$FAILED" ]]; then
        echo "codex exec failed: $FAILED" > "$STDERR_FILE.codex"
        STDERR_FILE="$STDERR_FILE.codex"
      fi
    fi
  else
    RESULT_LINE=$(grep '"type":"result"' "$STREAM_FILE" 2>/dev/null | tail -1 || true)
  fi

  if [[ -z "$RESULT_LINE" ]]; then
    STDERR_MSG=$(cat "$STDERR_FILE" 2>/dev/null || true)
    echo "${STDERR_MSG:-Stream had data but no result event}" > "$CALL_DIR/error.txt"
    touch "$CALL_DIR/done"
    exit 0
  fi

  SESSION_ID=$(echo "$RESULT_LINE" | jq -r '.session_id // empty')
  RESPONSE=$(echo "$RESULT_LINE" | jq -r '.result // empty')

  # Fallback: extract last assistant text if result is empty
  if [[ -z "$RESPONSE" ]]; then
    RESPONSE=$(grep '"type":"assistant"' "$STREAM_FILE" \
      | jq -r '.message.content[]? | select(.type=="text") | .text' 2>/dev/null \
      | tail -1 || true)
  fi

  if [[ -z "$RESPONSE" ]]; then
    NUM_TURNS=$(echo "$RESULT_LINE" | jq -r '.num_turns // 0')
    RESPONSE="[HOTLINE WARNING: Agent ran $NUM_TURNS turns but produced no text response. Session ID: $SESSION_ID]"
  fi

  # Which STATUS the turn ended on, for the same additive markers the other
  # transports write (claude-plugins-x5zb). Outside the block the test suite
  # mirrors; tests/headless-status_test.sh drives this one through the real script.
  # claude -p has exited, so the turn is over and the text is final. A headless
  # call carries no nonce, so the callee's STATUS lines are bare; a call_id suffix
  # is tolerated anyway. Anchored to line start, as in transcript-extract.sh (a
  # STATUS that does not start its line is quoted). The first done/out_of_scope/
  # awaiting_review-class STATUS wins; a blocked-class one counts only as the last
  # STATUS with no terminal before it. Classes come from the call's
  # status_classes.txt (persist-call-meta.sh wrote the caller's declarations); an
  # unknown word (any word in no class, lowercase `done` included) ends the call
  # (class unknown) only as the last STATUS with a call_id. Free text between the word and the call_id is
  # taken only when the suffix is there: a bare line ending in text is prose.
  # shellcheck source=../../../scripts/status-classes.sh
  source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/status-classes.sh"
  SC_FILE="$CALL_DIR/$HOTLINE_STATUS_FILE_NAME"
  STATUS_LINES=$(printf '%s\n' "$RESPONSE" \
    | grep -oE "^STATUS: ${HOTLINE_STATUS_WORD_ERE}(( .*)? call_id=[^[:space:]]+)?[[:space:]]*\$" || true)
  FIRST_TERM=""; LAST_LINE=""; LAST_CLASS=""
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    cls=$(hotline_status_class "$(awk '{print $2}' <<<"$line")" "$SC_FILE")
    LAST_LINE=$line; LAST_CLASS=$cls
    [[ -z "$FIRST_TERM" && "$cls" =~ ^(done|out_of_scope|awaiting_review)$ ]] && FIRST_TERM=$line && FIRST_CLASS=$cls
  done <<<"$STATUS_LINES"
  MARKER=""; MARK_LINE=""
  if [[ -n "$FIRST_TERM" ]]; then
    MARK_LINE=$FIRST_TERM
    [[ "$FIRST_CLASS" == awaiting_review ]] && MARKER=awaiting_review
  elif [[ "$LAST_CLASS" == blocked ]]; then
    MARKER=blocked; MARK_LINE=$LAST_LINE
  elif [[ "$LAST_CLASS" == unknown && "$LAST_LINE" == *" call_id="* ]] \
       && ! hotline_status_is_wip "$(awk '{print $2}' <<<"$LAST_LINE")"; then
    # A word in no class, on a line with the call_id suffix: its own ending (the
    # waiter's exit 9). A bare one may be prose and stays unread.
    MARKER=unknown; MARK_LINE=$LAST_LINE
  fi
  MARK_EXTRA=$(hotline_status_payload_extra "$(awk '{print $2}' <<<"$MARK_LINE")" "$(hotline_status_detail "$MARK_LINE")")

  jq -n --arg sid "$SESSION_ID" --arg resp "$RESPONSE" --arg mark "$MARKER" --argjson extra "$MARK_EXTRA" \
    '{session_id: $sid, response: $resp}
     + (if $mark == "" then {} elif $mark == "unknown" then {class: "unknown"} else {($mark): true} end) + $extra' \
    > "$CALL_DIR/response.json"

  touch "$CALL_DIR/done"
) &>/dev/null &

# Return immediately with the call directory
jq -n --arg dir "$CALL_DIR" '{call_dir: $dir}'
