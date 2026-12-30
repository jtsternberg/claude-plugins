#!/usr/bin/env bash
# =============================================================================
# Wait for Response: poll until an async hotline call completes.
# This reads a result; it does not arm a Codex callback. Keep awaiting the tool
# session, or explicitly arm the plugin's scripts/completion-watch.py before
# ending the caller's turn. Re-running this waiter never sends callee work.
#
# Three modes. The launcher names its backend in call_dir/transport.txt ('cmux',
# 'herdr' or 'headless') and that is read first; an absent transport.txt names
# nothing, so the backend is inferred from the call dir's host handles. The cmux
# SUB-mode (surface vs workspace) is still the host-handle file distinction either
# way — see the dispatch block below, and wait-for-session.sh for the full contract.
#
#   Headless mode (transport.txt=headless, or no host handle at all): poll
#   call_dir/done at 2s intervals. headless-call-async.sh's own poller writes
#   response.json + done.
#
#   CMUX mode (placement.txt names a cmux placement): cmux-call-async.sh
#   doesn't run a background poller (under cmux access_mode=cmuxOnly, an orphaned
#   subshell gets "Broken pipe" on every cmux call). This script (a child of the
#   caller's cmux-spawned bash, so cmux access works) does the polling itself,
#   via two tiers:
#     PRIMARY — read the callee's Claude Code JSONL transcript (structured source
#       of truth; correlate on the CALL_ID nonce in event data, not scraped
#       pixels). transcript-extract.sh does the read; this is rendering-
#       independent and separates "never submitted" from "submitted, working".
#       Used whenever the transcript path is derivable (cwd.txt + session id).
#     FALLBACK — the legacy screen scrape (cmux read-screen + STATUS regex +
#       chrome stripping). Used for old call_dirs, a missing cwd/session, or if
#       the transcript file never appears. (claude-plugins-0pwc)
#   Either tier writes response.json + done and closes the workspace unless
#   keep_workspace.txt said otherwise.
#
#   herdr mode (transport.txt=herdr): the SAME transcript reader, gated differently.
#   herdr reports native lifecycle states, so `herdr agent wait` replaces the 2s
#   screen poll as the when-to-read gate, and transcript-extract.sh then decides
#   what the transcript MEANS exactly as above — same nonce/STATUS bracketing, same
#   0/3/4 contract, plus two outcomes only a lifecycle can report: exit 5 when the
#   agent settles `blocked` with no STATUS for our nonce (it is waiting on a human,
#   not on time), and exit 6 when it settles `idle`/`done` with no STATUS and the
#   transcript says its turn ended (see exit 6 below). There is NO screen-scrape
#   tier: a claude REPL runs on the terminal's alternate screen, whose rows never
#   enter herdr's scrollback, so an unconfirmable herdr call is reported as
#   unconfirmable rather than scraped.
#   Nothing is closed afterwards — outliving disconnects is the point of herdr.
#
# Output (stdout, every mode):
#   {"session_id":"...","response":"..."}
# plus, on exit 4 only, an additive `"awaiting_review":true`, and on exit 7 only an
# additive `"blocked":true` — every other status emits byte-identical JSON to before.
# On any exit that prints JSON, a Claude callee's output may also carry an additive
# `you_should_know` array and/or `you_should_know_broken` string. Notes are
# persisted in call_dir/you_should_know.jsonl, and stdout carries ALL notes
# collected so far on every run, so a re-run can show one again. response.json
# carries the same two fields (rewritten atomically before `done` is touched,
# refreshed on every run) for a caller that reads the file instead of stdout. A
# headless call's response.json and done are the launcher's, and stay unmerged
# until a waiter runs: a headless callee has no terminal for the mod to note in. Both are absent, and response.json
# is byte-identical, when there is nothing to relay (see scripts/you-should-know.sh).
#
# The emitted JSON is compact (single line) and re-validated via jq before
# being written to stdout — so stdout is guaranteed to be parseable JSON on
# exit 0, or the script exits non-zero with an error on stderr.
#
# Caller note: agents running under zsh MUST NOT pipe the captured output
# through `echo` (zsh's echo interprets backslash escapes and will corrupt
# any JSON with escape sequences). Use `<<<"$VAR"` or read from the
# call_dir/response.json file directly.
#
# Exit codes:
#   0 — response received, call finished (valid JSON on stdout)
#   1 — error (timeout, remote failure, unparseable response.json, or — in
#       transcript mode — no submit evidence for the nonce within
#       --submit-deadline while the payload sits in the callee's input box, either
#       as visible text or as a collapsed `[Pasted text` placeholder; message on
#       stderr)
#   3 — PREEMPTED: the callee was handed a different task mid-call AND no STATUS
#       for this nonce arrived within the grace window that followed, so it is
#       never coming. error.txt names the preempting prompt and the surface to look
#       at. The work may have completed anyway. A mid-call redirect of the SAME
#       order resolves normally instead of landing here — see the grace window
#       below. The surface/session is left LIVE (whatever keep_workspace.txt says),
#       exactly as on exit 4: this verdict is a judgement about a human's intent
#       read off a transcript, and closing the surface would destroy the only place
#       to check it — the very thing the message tells the caller to do.
#       RESUMABLE like exit 5: re-running on the same call_dir (with a larger
#       HOTLINE_PREEMPT_GRACE when the interjection was a side note) keeps waiting.
#       (claude-plugins-dvjo, claude-plugins-mrpi)
#   4 — AWAITING_REVIEW: response received, but the work order is NOT finished —
#       the callee reported a checkpoint and is idle waiting for your review or
#       follow-up. Same valid JSON on stdout as exit 0, plus
#       `"awaiting_review": true`; the surface/session is deliberately left LIVE
#       (never closed, whatever keep_workspace.txt says) so you can reply into it
#       via cmux-reuse-surface.sh. Not a failure. (claude-plugins-n4vy)
#   5 — BLOCKED (herdr only): the callee's lifecycle settled to `blocked` and its
#       transcript still carries no terminal STATUS for this nonce. It is waiting on
#       INPUT — a permission gate, or a genuine question — which is neither "still
#       working" nor "timed out", and no amount of further waiting clears it.
#       error.txt says what to look at; the agent is left live. RESUMABLE: once a
#       human has unblocked it, re-running on the same call_dir opens a fresh budget
#       and reads the answer (see WAITER_TIMEOUT_MARKER).
#   6 — STALLED (herdr only): the callee's turn ENDED without a terminal STATUS for
#       this nonce — herdr settled it `idle`/`done` and either the transcript's last
#       assistant row after our prompt is an API-error row (`isApiErrorMessage`), or
#       the transcript has not grown for HOTLINE_STALL_SECONDS while settled — or, when
#       the callee has a background task of its own still open, for the longer
#       HOTLINE_BACKGROUND_STALL_SECONDS — or, when the transcript shows the turn
#       itself ended (turn_ended_off_protocol) with nothing of its own running,
#       for the shorter HOTLINE_ENDED_STALL_SECONDS, and error.txt then quotes the
#       callee's last message. Nothing
#       is coming without a nudge, so error.txt names the condition and the resume
#       move: a follow-up dial into the same target re-targets the same agent and
#       continues its session. Left live and marked RESUMABLE like 5.
#   7 — BLOCKED QUESTION (every transport): the callee ended its turn
#       on a blocked-class STATUS (`STATUS: BLOCKED call_id=<nonce>`, or a word the
#       caller declared blocked with dial.sh --status-class) — it needs an answer before it can go
#       on. Same valid JSON on stdout as exit 0, carrying the callee's question as
#       `.response`, plus `"blocked": true`; response.json + done are written and the
#       surface/session is left LIVE, exactly as on exit 4. Answer it with a
#       follow-up dial. Not exit 5: that one is herdr's lifecycle reporting a gate
#       with NO answer in the transcript, so it carries no response; this one has
#       the callee's own words. Not 0, because callers read 0 as "work done".
#   9 — UNKNOWN STATUS (every transport): the callee ended its turn on a STATUS
#       word in no class — neither a built-in nor one the dial declared with
#       --status-class, and words in any case count (`done` is unknown, not DONE)
#       — on a line ending in call_id=<nonce>. Delivered and left
#       LIVE exactly as exit 7, with `"class": "unknown"`, the raw word as
#       `.status`, and any `.detail`. Read the word: the callee follows a
#       convention this dial did not declare. Declare it (--status-class WORD=class)
#       on the next dial to get its real class. A bare `STATUS: WORD` with no
#       call_id is never read this way, since prose can say the same.
#   8 — SUPERSEDED: the caller dialed a follow-up into this same session before
#       this call resolved, and dial.sh recorded it in call_dir/superseded_by.json
#       (`call_dir`, `call_id` of the follow-up), AND the callee has started on it:
#       a user record carrying the follow-up's nonce, or a STATUS naming it. A
#       follow-up still queued behind the old turn is not enough — that turn can
#       still answer this nonce, so the wait goes on. Exits naming that call dir
#       on stderr: wait on IT, because the callee's answer now arrives under the
#       follow-up's nonce. No response.json, no error.txt; the surface/session
#       is left LIVE — the follow-up is running in it. An answer for THIS nonce
#       already in the transcript still wins (exit 0/4/7/9).
#
# Why 8 exists: the follow-up's ringing prompt is, in the transcript, a genuine
# prompt after ours — the exact shape of a human reassigning the callee — so the
# waiter sat out the 180s preempt grace and exited 3 naming the caller's own
# follow-up as the "preempting prompt". Only dial.sh knows the prompt was the same
# caller's, so it leaves the marker; without one (another caller's dial, a human)
# exit 3 is unchanged.
#
# Why 7 exists: BLOCKED is not a ringing-protocol status, but callers whose work
# orders define it (agentic-run) get callees that end their turns on it. Unread, it
# was "still working": on herdr the wait sat out HOTLINE_STALL_SECONDS of quiet and
# exited 6 — six times in one pipeline run, 10–12 minutes each, with the question
# already in the transcript.
#
# Why 6 exists: a callee whose turn died on `API Error: Connection lost
# mid-response` sat `idle` with no STATUS, and the waiter spent its whole 4-hour
# budget on it before reporting "may simply be slower than the budget" — a turn
# that had ended four hours earlier. (claude-plugins-vw0f)
#
# Why 5 exists: herdr reports this state natively, and before this the waiter could
# only spend its whole 30-minute budget on a callee that was never going to answer
# without a human — then report a timeout, which sends a reader looking for a slow
# work order instead of a dialog box. cmux infers the same condition from screen
# wording (repl_is_interrupted) and can only act on it at delivery time; herdr is
# told, so the wait can say it.
#
# Why 4 exists: "is the work finished" and "is the reply ready" are separate
# facts, and the protocol used to have one word for both. A callee doing step 1
# of 3 with a report-and-hold instruction could only honestly say
# WORK_IN_PROGRESS — which is exactly what this script treats as "keep polling".
# Observed live: the waiter blocked past its 600s tool timeout, was backgrounded,
# and had to be killed while the finished report sat complete in the callee's
# transcript. WORK_IN_PROGRESS still means keep polling, unchanged.
#
# Usage:
#   wait-for-response.sh <call_dir> [--timeout <seconds>] [--submit-deadline <seconds>]
#
# Re-invoking on the same call_dir is supported and always opens a FRESH --timeout
# budget. A previous waiter's timeout is a fact about how long that waiter was
# willing to wait, not about the call, so it is recorded as a resumable marker
# instead of a terminal verdict — see WAITER_TIMEOUT_MARKER below. So is a
# preemption (exit 3), which is a judgement about intent, not a failure. A real
# remote failure (launcher error) still short-circuits instantly.
# (claude-plugins-tyaj)
#
# Environment:
#   HOTLINE_POLL_SLEEP — real seconds to sleep per poll tick (default 2, i.e.
#     $POLL_INTERVAL). The budget is accounted in fixed integer POLL_INTERVAL
#     ticks either way, so lowering this collapses wall-clock WITHOUT changing
#     how many iterations run or what they decide. Tests set it to ~0.
#     (claude-plugins-fhn3)
#   HOTLINE_CMUX_TURN_WAIT_SLICE — seconds one cmux turn-end gate may block for
#     (default 30). Once the transcript has confirmed our message submitted, there
#     is nothing left to look for but the turn ending, so the wait blocks on the
#     event instead of re-reading the transcript every 2s. It is a SLICE, not the
#     whole budget: a Stop that lands between the transcript read and the gate's
#     marker is missed, and the slice is the ceiling on what that costs. 0 disables
#     the gate and restores the plain poll.
#   HOTLINE_PREEMPT_GRACE — how long (default 180, in the same integer POLL_INTERVAL
#     tick accounting as --timeout) to keep polling after the callee's session shows
#     a preempting prompt, before giving up with exit 3. A human who interrupts to
#     REDIRECT the same work order looks identical to one who reassigns the session;
#     only the callee's next STATUS tells them apart, so the waiter waits for it.
#     Tests set it small. (claude-plugins-mrpi)
#   HOTLINE_STALL_SECONDS — herdr only: how long (default 600, same tick accounting
#     as --timeout) a callee may sit settled `idle`/`done` with an unchanging
#     transcript and no terminal STATUS before the wait exits 6. 0 disables this
#     quiet-window check; the API-error-row check is always on. A callee that ended
#     its turn to wait on its own background work looks the same from outside,
#     which is why 6 is resumable rather than a verdict — but a background task the
#     transcript shows open (see HOTLINE_BACKGROUND_STALL_SECONDS) holds the window
#     open. Growth in the session's
#     subagent transcripts (<session>/subagents/*.jsonl) counts as activity, so a
#     callee waiting on its own Agent subagents is not quiet; a REMOTE call reads
#     only the main-transcript mirror and does not see them. (claude-plugins-vw0f)
#   HOTLINE_BACKGROUND_STALL_SECONDS — herdr, Claude callees (default 14400, same
#     tick accounting): the quiet window that replaces HOTLINE_STALL_SECONDS while
#     the transcript shows a background Bash / Monitor / async Agent the callee
#     launched after our prompt with no terminal <task-notification> and no TaskStop.
#     Past it the wait exits 6 anyway, and error.txt names the task: a task reaped
#     without a notice must not hide a real stall forever. 0 turns the carve-out off.
#     The wait's own --timeout still applies, so a wait meant to outlast the default
#     1800s needs a larger one. Codex rollouts carry no such signal; codex callees
#     keep the plain window.
#   HOTLINE_ENDED_STALL_SECONDS — herdr only (default 120, same tick accounting):
#     the quiet window that replaces HOTLINE_STALL_SECONDS when the transcript
#     shows the callee's turn ENDED (end_turn last, after our prompt; Codex:
#     task_complete) with no STATUS for us, no WORK_IN_PROGRESS in the ending
#     message, no background task open and no ScheduleWakeup/CronCreate. A
#     callee that skipped the protocol used to cost the caller the full 600s
#     (seen live 2026-12-23, a GLM callee on a remote host). 0 turns it off, as
#     does HOTLINE_STALL_SECONDS=0.
#   HOTLINE_HERDR_STALL_SETTLE — herdr only: seconds between the two settled reads
#     that must both find the turn ended on an API error before the wait exits 6
#     (default 5). Claude Code sometimes auto-continues after an error row, writing
#     the next assistant row or tool_result seconds later with no user row between;
#     one read inside that gap is not a verdict. (claude-plugins-vw0f)
# =============================================================================
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRANSCRIPT_EXTRACT="$SELF_DIR/transcript-extract.sh"
HOTLINE_SCRIPTS="$(cd "$SELF_DIR/../../.." && pwd)/scripts"
TRANSCRIPT_PATH_SH="$HOTLINE_SCRIPTS/transcript-path.sh"
# input_box_content: what is sitting in the callee's live input box, as opposed to
# anywhere on its screen. The same one definition cmux-paste.sh confirms against —
# two readers of the REPL's box would drift (repl-state.sh's header says why).
# shellcheck source=../../../scripts/repl-state.sh
source "$HOTLINE_SCRIPTS/repl-state.sh"
# shellcheck source=../../../scripts/transport.sh
source "$HOTLINE_SCRIPTS/transport.sh"

CALL_DIR="${1:-}"
source "$HOTLINE_SCRIPTS/claude-config-dir.sh"
claude_config_dir_adopt "$CALL_DIR"
# The call's STATUS word → class map (dial.sh wrote any declarations here); the
# extractor and the screen scrape both read it, so they classify alike.
# shellcheck source=../../../scripts/status-classes.sh
source "$HOTLINE_SCRIPTS/status-classes.sh"
STATUS_CLASSES_FILE="$CALL_DIR/$HOTLINE_STATUS_FILE_NAME"
SC_TERM_WORDS=$(hotline_status_words "$STATUS_CLASSES_FILE" done out_of_scope awaiting_review); SC_TERM_WORDS=${SC_TERM_WORDS:-_NONE_}
SC_BLK_WORDS=$(hotline_status_words "$STATUS_CLASSES_FILE" blocked); SC_BLK_WORDS=${SC_BLK_WORDS:-_NONE_}
TIMEOUT=""
# Two separate numbers on purpose:
#   POLL_INTERVAL — the tick the timeout budget is accounted in. Must stay an
#     integer; the ELAPSED counters below are $(( )) arithmetic.
#   POLL_SLEEP    — the real time one tick costs.
# They are equal in production. Splitting them is what lets the suite run the
# poller's full logic — same iteration count, same branch decisions, same
# messages — for ~0 wall-clock. Note the budget deliberately is NOT anchored to
# $SECONDS: a wall-clock budget could not be collapsed this way, and the counter
# already restarts at 0 on every invocation. (claude-plugins-fhn3)
POLL_INTERVAL=2
POLL_SLEEP="${HOTLINE_POLL_SLEEP:-$POLL_INTERVAL}"
# How long a preempting prompt buys the callee before we call the call lost. Same
# integer tick accounting as TIMEOUT, so the suite can collapse it too.
# (claude-plugins-mrpi)
PREEMPT_GRACE="${HOTLINE_PREEMPT_GRACE:-180}"
STALL_SECONDS="${HOTLINE_STALL_SECONDS:-600}"
STALL_SETTLE="${HOTLINE_HERDR_STALL_SETTLE:-5}"
BG_STALL_SECONDS="${HOTLINE_BACKGROUND_STALL_SECONDS:-14400}"
ENDED_STALL_SECONDS="${HOTLINE_ENDED_STALL_SECONDS:-120}"
# The least the settle is charged to the budget, in whole ticks: `date +%s` reads a
# sub-second sleep as 0s, and an uncharged settle lets a flapping callee stretch
# the wait far past --timeout.
STALL_SETTLE_TICKS=$(awk -v s="$STALL_SETTLE" 'BEGIN { c = int(s); if (c < s) c++; print c }')
# Transcript mode: how long to wait for the transcript to show ANY evidence the
# nonce reached the callee (user record, queued-command injection, enqueue, or a
# STATUS naming our call_id — see transcript-extract.sh) before asking the input
# box what happened. Evidence appears within ~1-2s of a real submit, so this is
# deliberately short — it separates "sitting in the prompt box" (fast-fail) from
# "submitted, model working" (patient until --timeout).
SUBMIT_DEADLINE=15

if [[ -z "$CALL_DIR" || ! -d "$CALL_DIR" ]]; then
  echo "Call directory not provided or does not exist" >&2
  exit 1
fi

shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    --timeout)         TIMEOUT="$2";         shift 2 ;;
    --submit-deadline) SUBMIT_DEADLINE="$2"; shift 2 ;;
    *) shift ;;
  esac
done

# --- Backend dispatch --------------------------------------------------------
# Same contract as wait-for-session.sh, which documents it in full: transport.txt
# is read FIRST and names the backend ('cmux' | 'herdr' | 'headless'); it is COARSE, so the
# cmux sub-mode comes from placement.txt. An absent transport.txt is a legacy call
# dir and falls back to the old inference; a value outside the contract's set is
# refused outright (scripts/transport.sh). cmux still requires a placement, because
# that is what names the host the branch below polls and because a launcher that
# failed before placing one hands us a host-less dir whose error.txt only the
# file-watch path reports.
TRANSPORT=$(call_dir_transport "$CALL_DIR") || exit 1
# Which cmux placement hosts this call, from the launcher's own placement.txt
# (scripts/transport.sh). Empty means the dir names no cmux host. `|| CMUX_PLACEMENT=""`
# because this script runs under `set -e`, where the resolver's "no host here"
# return would otherwise abort instead of taking the file-watch path.
CMUX_PLACEMENT=$(call_dir_placement "$CALL_DIR") || CMUX_PLACEMENT=""

CMUX_MODE=false
SURFACE_MODE=false
HERDR_MODE=false
case "$TRANSPORT" in
  headless)
    # Stated headless: never poll a cmux host, whatever else the dir holds.
    ;;
  herdr)
    # herdr mode: `herdr agent wait` is the WHEN-TO-READ gate and
    # transcript-extract.sh is still the answer. See the herdr block below.
    HERDR_MODE=true
    ;;
  *)
    # 'cmux', or absent (legacy inference) — nothing else. Every contract backend
    # has its own branch above, and a value outside the set was already refused by
    # call_dir_transport. A backend added to HOTLINE_TRANSPORTS without a branch
    # here would land in this one and file-watch to --timeout, which is the
    # failure claude-plugins-r6jj names.
    if [[ -n "$CMUX_PLACEMENT" ]]; then CMUX_MODE=true; fi
    ;;
esac
# SURFACE_MODE answers two questions at once, and both answers come from the
# PLACEMENT, not from which handle files exist. A detached call records a surface
# handle too now — so a follow-up can re-address the tab instead of opening
# another one — and inferring the sub-mode from that handle would poll the right
# thing but close the wrong one: `cmux close-surface` cannot close the only
# surface in a workspace ("invalid_state: Cannot close the last surface"), so a
# detached tab would never auto-close again (claude-plugins-zaus).
if $CMUX_MODE; then
  case "$CMUX_PLACEMENT" in side|window) SURFACE_MODE=true ;; esac
fi
# CMUX mode gets a longer default (30 min) since work orders can run a while.
# herdr shares it: the same work orders, and its whole selling point is outliving
# the events that would have killed a cmux surface.
if [[ -z "$TIMEOUT" ]]; then
  if $CMUX_MODE || $HERDR_MODE; then TIMEOUT=1800; else TIMEOUT=300; fi
fi

# A waiter that runs out of budget writes done+error.txt so a caller who does NOT
# want to wait again sees the failure without re-polling. That is deliberate, and
# it is also what made a long work order unwaitable: once the 1800s budget expired,
# every later invocation on the same call_dir replayed "Timed out" within seconds
# instead of opening a fresh window, so a caller could not resume the wait at all.
#
# The fix separates the two facts. A timeout drops this marker alongside
# done+error.txt, and finding it here means "a waiter gave up", not "the call
# failed" — so we clear the terminal state and poll again with a full budget
# measured from now. A real remote failure (launcher error) writes
# error.txt WITHOUT the marker and still short-circuits immediately, unchanged.
# response.json is the guard against clearing a call that genuinely finished.
# (claude-plugins-tyaj)
# Who is waiting on this call, for the callee's notify-caller.sh: a live waiter
# delivers the answer itself, so the push notice is only for a call nobody waits
# on. Left behind on exit on purpose — the reader checks the pid is still a waiter.
echo "$$" > "$CALL_DIR/waiter.pid" 2>/dev/null || true

WAITER_TIMEOUT_MARKER="$CALL_DIR/waiter_timeout.txt"
if [[ -f "$WAITER_TIMEOUT_MARKER" && ! -f "$CALL_DIR/response.json" ]]; then
  echo "hotline: a previous waiter gave up on this call ($(tr -d '\n' < "$WAITER_TIMEOUT_MARKER")) — resuming with a fresh ${TIMEOUT}s budget from now." >&2
  rm -f "$CALL_DIR/done" "$CALL_DIR/error.txt" "$WAITER_TIMEOUT_MARKER"
fi

# Record an expired budget as resumable. Called only where the wait itself ran
# out — never on a remote failure, which must stay terminal.
record_waiter_timeout() {   # $1 = which loop expired
  printf 'budget=%ss %s' "$TIMEOUT" "$1" 2>/dev/null > "$WAITER_TIMEOUT_MARKER" || true
}

# shellcheck source=../../../scripts/you-should-know.sh
source "$HOTLINE_SCRIPTS/you-should-know.sh"

# Every note the callee's "You should know" mod showed since the dial, collected in
# you_should_know.jsonl, goes into response.json too: a caller's own wrapper may run
# this waiter and then read only the file. Merged BEFORE `done` is touched on every
# path that writes response.json here, so a consumer that waits for done and reads
# the file never sees it without them. A file with neither field and nothing to
# relay is left untouched (byte-identical); one carrying a field from an earlier run
# is refreshed, so a cleared `_broken` goes away with it.
YSK_MERGED=false YSK_PERSISTED=false YSK_OUT=""
ysk_merge_response() {
  local f="$CALL_DIR/response.json" sid ysk merged
  YSK_MERGED=true
  jq -e . "$f" >/dev/null 2>&1 || return 0
  sid=$(jq -r '.session_id // empty' "$f" 2>/dev/null) || sid=""
  [[ -n "$sid" ]] || sid=$(tr -d '[:space:]' < "$CALL_DIR/session_id.txt" 2>/dev/null) || sid=""
  # A read that overran still prints the collected notes; nothing else waits on it.
  ysk=$(ysk_relay "$CALL_DIR" "$sid") || true
  jq -e '(.notes | length) > 0 or .broken != null' <<<"$ysk" >/dev/null 2>&1 || ysk=""
  YSK_OUT="$ysk"
  if [[ -z "$ysk" ]] && ! jq -e 'has("you_should_know") or has("you_should_know_broken")' "$f" >/dev/null 2>&1; then
    return 0
  fi
  merged=$(ysk_onto "$f") || merged=""
  [[ -n "$merged" ]] || return 0
  if printf '%s\n' "$merged" > "$f.ysk.$$" 2>/dev/null && mv -f "$f.ysk.$$" "$f" 2>/dev/null; then
    YSK_PERSISTED=true
  fi
  rm -f "$f.ysk.$$" 2>/dev/null || true
  return 0
}
ysk_onto() { # <json-file> → it with YSK_OUT's fields in place of any old ones
  jq -c --argjson y "${YSK_OUT:-null}" 'del(.you_should_know, .you_should_know_broken)
    + (if ($y.notes // [] | length) > 0 then {you_should_know: $y.notes} else {} end)
    + (if ($y.broken // null) != null then {you_should_know_broken: $y.broken} else {} end)' "$1"
}

emit_response_json() {
  # Re-emit as compact, validated JSON. If response.json is somehow
  # unparseable, jq exits non-zero with an error on stderr — we surface that
  # loudly rather than hand a caller visibly-valid-but-broken bytes.
  if ! jq -c . "$CALL_DIR/response.json" >/dev/null; then
    echo "response.json is not parseable JSON — hotline emission bug" >&2
    exit 1
  fi
  $YSK_MERGED || ysk_merge_response
  if [[ -n "$YSK_OUT" ]] && ! $YSK_PERSISTED; then
    # The rewrite failed: stdout still carries the notes, but they are not counted
    # as shown, so the next reader shows them again.
    ysk_onto "$CALL_DIR/response.json"
    return 0
  fi
  jq -c . "$CALL_DIR/response.json"
  if [[ -n "$YSK_OUT" ]]; then
    ysk_mark_shown "$CALL_DIR" "$(jq -c '.notes' <<<"$YSK_OUT" 2>/dev/null || true)" || true
  fi
  return 0
}

# Exit 8 when dial.sh has recorded a same-caller follow-up into this session AND the
# callee has started on it. Called only where the transcript (or screen) holds no
# answer for this nonce, so a STATUS that already landed is never traded for a
# pointer. Closes nothing: the follow-up is running in this call's surface.
#
# The marker alone is not enough: dial.sh writes it the moment the follow-up is
# delivered, and into a busy REPL that only QUEUES it — the old turn runs on and can
# still end on this nonce's STATUS. So the follow-up has to have reached the model:
# a user record carrying its nonce (an idle send, or the queue flushed after our
# turn ended, so any answer of ours is already above it), or the callee's own STATUS
# naming its nonce (the only proof for a follow-up injected mid-turn as a
# queued_command attachment, which the old turn could still finish around). Not the
# enqueue record, and not a queued prompt drawn on screen: both say "still queued".
# Until then, return and keep waiting on our own nonce.
SUPERSEDED_MARKER="$CALL_DIR/superseded_by.json"
follow_up_started() {  # $1 = next nonce  $2 = transcript path or ""  $3 = screen text
  local tag="CALL_ID: $1" stag="call_id=$1"
  if [[ -n "$2" && -f "$2" ]]; then
    jq -e -n --arg tag "$tag" --arg stag "$stag" '
      any(inputs;
        (.type == "user" and ((.message.content | tostring) | contains($tag)))
        or (.type == "assistant" and ((.isSidechain // false) != true)
            and (([.message.content[]? | select(.type == "text") | .text] | join("\n"))
                 | test("(^|\n)STATUS: [A-Za-z][A-Za-z0-9_]*( [^\n]*)? " + $stag + "\\b"))))' "$2" >/dev/null 2>&1
  else
    printf '%s\n' "$3" | grep -Eq "STATUS: ${HOTLINE_STATUS_WORD_ERE}( .*)? ${stag}([^A-Za-z0-9_-]|\$)"
  fi
}
superseded_exit() {  # $1 = transcript path or ""  $2 = screen text (screen path only)
  [[ -f "$SUPERSEDED_MARKER" ]] || return 0
  local next_dir next_id
  next_dir=$(jq -r '.call_dir // empty' "$SUPERSEDED_MARKER" 2>/dev/null)
  next_id=$(jq -r '.call_id // empty' "$SUPERSEDED_MARKER" 2>/dev/null)
  [[ "$next_id" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
  follow_up_started "$next_id" "${1-}" "${2-}" || return 0
  touch "$CALL_DIR/done"
  declare -F cleanup_script_only >/dev/null && cleanup_script_only
  echo "Superseded — the callee has started on your follow-up (call_id=$next_id) without answering call_id=$CALL_ID, so its answer arrives under the follow-up's nonce. Wait on that call instead: wait-for-response.sh ${next_dir:-<see $SUPERSEDED_MARKER>}" >&2
  exit 8
}

if $HERDR_MODE; then
  # =========================================================================
  # herdr mode. The gate changes; the answer does not.
  #
  # herdr reports native lifecycle states (idle / working / blocked / done /
  # unknown), so "when should I read the transcript" stops being a 2s screen poll
  # and becomes one blocking `herdr agent wait`. What the transcript MEANS is
  # unchanged: transcript-extract.sh runs here byte-identically to the cmux
  # transcript-PRIMARY path above, with the same nonce/STATUS bracketing and the
  # same exit-code contract (0 / 4 / 3 / 1).
  #
  # WHY THE STATES CANNOT REPLACE THE PROTOCOL. herdr's lifecycle is COARSER than
  # hotline's semantics: a callee ending on `STATUS: WORK_COMPLETE` and one ending
  # on `STATUS: AWAITING_REVIEW` both settle to the same state. The STATUS line
  # carries a distinction the lifecycle cannot express, and the callee is
  # transport-blind — the ringing skill emits the same protocol whichever
  # multiplexer hosts it. So the state is the gate and the nonce is the meaning.
  #
  # AND THERE IS NO SCREEN FALLBACK. The cmux path degrades to scraping the
  # rendered screen when it cannot derive a transcript path. herdr cannot: a claude
  # REPL is a full-screen alternate-screen TUI, and rows that leave the alternate
  # screen never enter herdr's host scrollback, so `agent read` cannot recover what
  # the transcript missed. An undecidable herdr call is reported as undecidable.
  # =========================================================================
  HERDR_SCRIPTS="$HOTLINE_SCRIPTS"
  # WHICH BOX, read from the call dir BEFORE herdr-state.sh is asked anything. This
  # process gets no arguments but the call dir, so remote_target.txt is the only
  # thing that can tell it the agent lives elsewhere — and getting it wrong is not a
  # degraded read but a false verdict: the local herdr answers "no such agent" for a
  # remote one, which this branch reports as "the callee exited before answering".
  # Absent = local, which is what every call dir written before hotline 0.31.0 means.
  if [[ -s "$CALL_DIR/remote_target.txt" ]]; then
    HOTLINE_HERDR_REMOTE=$(tr -d '[:space:]' < "$CALL_DIR/remote_target.txt")
    export HOTLINE_HERDR_REMOTE
  fi
  # shellcheck source=../../../scripts/herdr-state.sh
  source "$HERDR_SCRIPTS/herdr-state.sh"
  # The dual-cwd-spelling rule lives in ONE place and this is a second caller of it,
  # not a second copy. Delivery already reads the callee's transcript through this
  # helper; the wait deriving its own single-spelling path is precisely how the two
  # disagreed live — delivery confirmed the nonce while the wait reported "the prompt
  # never reached the agent" about a transcript that held the finished answer.
  # shellcheck source=../../../scripts/transcript-confirm.sh
  source "$HERDR_SCRIPTS/transcript-confirm.sh"

  # HOW A HUMAN REACHES THIS AGENT. `herdr agent attach <name>` is the single most
  # useful thing every refusal below tells the caller to run — and for a remote callee
  # it has to be run ON THAT BOX. An attach hint that silently omits the hop sends the
  # reader to a local herdr that has never heard of the agent, which reads as "hotline
  # lied about the agent name".
  HERDR_HOP=""
  # An `if`, not an `&&` chain: this script runs under `set -e`, where a
  # short-circuited list is a failing command and would abort the wait outright on
  # every LOCAL call — the common case.
  if hotline_remote_active; then HERDR_HOP="ssh $(hotline_remote_target) "; fi

  AGENT=""
  [[ -s "$CALL_DIR/herdr_agent.txt" ]] && AGENT=$(tr -d '[:space:]' < "$CALL_DIR/herdr_agent.txt")
  SESSION_ID=""
  [[ -f "$CALL_DIR/session_id.txt"        ]] && SESSION_ID=$(cat "$CALL_DIR/session_id.txt")
  [[ -z "$SESSION_ID" && -f "$CALL_DIR/session_id_preset.txt" ]] && \
    SESSION_ID=$(cat "$CALL_DIR/session_id_preset.txt")
  CALL_ID=""
  [[ -f "$CALL_DIR/call_id.txt" ]] && CALL_ID=$(cat "$CALL_DIR/call_id.txt")

  # If the launcher already wrote done+error.txt, surface that immediately.
  if [[ -f "$CALL_DIR/done" && -f "$CALL_DIR/error.txt" ]]; then
    cat "$CALL_DIR/error.txt" >&2
    exit 1
  fi

  # Everything the extraction needs, checked UP FRONT and reported as one message.
  # There is no weaker tier to fall through to, so a missing input is a hard stop
  # rather than a silent downgrade — and saying which input is missing is the
  # difference between a fixable report and "it timed out".
  #
  # CANDIDATES, PLURAL. The transcript may be under either spelling of the callee's
  # cwd, because Claude Code encodes the path it RESOLVED: a callee under a symlink
  # (/tmp on macOS) writes to the realpath encoding. The launcher now canonicalizes
  # cwd.txt so the two normally coincide, but a hand-staged or older call dir does
  # not, and asking the shared helper costs nothing.
  #
  # A REMOTE CALLEE'S CANDIDATES ARE REMOTE PATHS, and the derivation moves with
  # them: the remote $HOME and the remote realpath are asked of that box rather than
  # taken from here (claude-plugins-7wze.10). The transcript is then FETCHED into a
  # local mirror each poll and handed to an UNCHANGED transcript-extract.sh — which
  # is the whole reason the answer half of hotline needed no remote fork (§8): the
  # extractor reads a file, and a file is the one thing ssh can move.
  TRANSCRIPT_CANDIDATES=()
  REMOTE_MIRROR=""
  # The hop's diagnostic when the REMOTE derivation failed, "" otherwise. Kept
  # because zero candidates then means something else entirely (below).
  REMOTE_DERIVE_ERR=""
  # A CODEX CALLEE answers through its rollout, not a Claude transcript (see
  # scripts/codex-rollout.sh). The rollout is found by the nonce — dial.sh records it
  # in codex_rollout.txt after delivery, and a hand-run waiter re-finds it — and each
  # poll normalizes it into codex_transcript.jsonl, which is what the UNCHANGED
  # extractor reads. TRANSCRIPT_PATH names the rollout, the file a human would open.
  AGENT_KIND="claude"
  [[ -s "$CALL_DIR/agent_kind.txt" ]] && AGENT_KIND=$(tr -d '[:space:]' < "$CALL_DIR/agent_kind.txt")
  CODEX_ROLLOUT=""
  if [[ "$AGENT_KIND" == "codex" ]]; then
    # shellcheck source=../../../scripts/codex-rollout.sh
    source "$HERDR_SCRIPTS/codex-rollout.sh"
    [[ -s "$CALL_DIR/codex_rollout.txt" ]] && CODEX_ROLLOUT=$(cat "$CALL_DIR/codex_rollout.txt")
    if [[ -z "$CALL_ID" ]]; then
      echo "Cannot read a codex callee's response: $CALL_DIR has no call_id.txt, and the rollout is found by that nonce." >&2
      exit 1
    fi
    TRANSCRIPT_CANDIDATES=("${CODEX_ROLLOUT:-$(codex_sessions_root)/**/rollout-*.jsonl containing CALL_ID: $CALL_ID}")
  elif [[ -n "$SESSION_ID" && -n "$CALL_ID" && -f "$CALL_DIR/cwd.txt" && -x "$TRANSCRIPT_PATH_SH" ]]; then
    RECV_CWD=$(cat "$CALL_DIR/cwd.txt")
    if hotline_remote_active; then
      # A REDIRECTION TO A FILE, not the process substitution the local twin uses,
      # and not a command substitution either. Two things have to survive this call
      # and only this form keeps both: the EXIT STATUS (`< <(…)` discards it, so an
      # unreachable box would be indistinguishable from a box with nothing to read)
      # and HOTLINE_REMOTE_ERR, which the hop sets in whatever shell it runs in —
      # a `$(…)` subshell's copy dies with the subshell, taking the diagnostic.
      _cand_file=$(mktemp)
      if hotline_remote_transcript_candidates "$RECV_CWD" "$SESSION_ID" > "$_cand_file"; then
        while IFS= read -r _cand; do
          [[ -n "$_cand" ]] && TRANSCRIPT_CANDIDATES+=("$_cand")
        done < "$_cand_file"
      else
        REMOTE_DERIVE_ERR="${HOTLINE_REMOTE_ERR:-no diagnostic}"
      fi
      rm -f "$_cand_file"
      # Inside the call dir, so it is wiped with the call and a reader who wants to
      # see what the waiter actually read can find it next to everything else.
      REMOTE_MIRROR="$CALL_DIR/remote_transcript.jsonl"
    else
      while IFS= read -r _cand; do
        [[ -n "$_cand" ]] && TRANSCRIPT_CANDIDATES+=("$_cand")
      done < <(hotline_transcript_candidates "$RECV_CWD" "$SESSION_ID")
    fi
  fi
  if [[ ${#TRANSCRIPT_CANDIDATES[@]} -eq 0 ]]; then
    {
      if [[ -n "$REMOTE_DERIVE_ERR" ]]; then
        # A BOX THAT WENT AWAY IS NOT A MISSING INPUT. Half this derivation is a
        # question put to that box — its own $HOME, its own realpath
        # (claude-plugins-7wze.10) — so an unreachable box lands here with all three
        # local inputs present, and the wording below would list them as present
        # while blaming the call dir for the failure.
        echo "Cannot read a herdr callee's response: its transcript path has to be derived ON $(hotline_remote_target), and that box did not answer — $REMOTE_DERIVE_ERR"
        echo "The call dir is fine: session_id=$SESSION_ID, call_id=$CALL_ID, cwd=$RECV_CWD. What is missing is that box's own \$HOME and realpath, which cannot be assumed from here."
        echo "Prove the hop by hand — \`ssh -o BatchMode=yes $(hotline_remote_target) true\` — then re-run this script on the same call_dir: nothing was sent, no answer was discarded, and the callee is still whatever it was."
      else
        echo "Cannot read a herdr callee's response: no transcript path could be derived from $CALL_DIR."
        echo "Needed: session_id.txt (or session_id_preset.txt)=${SESSION_ID:-MISSING}, call_id.txt=${CALL_ID:-MISSING}, cwd.txt=$( [[ -f "$CALL_DIR/cwd.txt" ]] && cat "$CALL_DIR/cwd.txt" || echo MISSING )."
        echo "herdr has no screen fallback — a claude REPL runs on the terminal's alternate screen, so its output is not in herdr's scrollback. Read the callee's transcript directly, or re-dial."
      fi
    } >&2
    exit 1
  fi
  # The one that exists, re-resolved every poll: the file does not exist until the
  # first prompt lands, so which candidate is live is not knowable up front.
  # TRANSCRIPT_PATH is the reported path — the live one when there is one, otherwise
  # the first candidate, so a diagnostic always names something concrete.
  TRANSCRIPT_PATH="${TRANSCRIPT_CANDIDATES[0]}"
  ALL_CANDIDATES="${TRANSCRIPT_CANDIDATES[*]}"
  # The LOCAL path to read this poll, or nothing when no transcript exists yet.
  # Remote: one ssh hop fetches whichever candidate exists into the mirror and the
  # mirror is what the extractor reads, so every downstream branch below is
  # transport-blind. TRANSCRIPT_PATH keeps naming the REMOTE path in that case —
  # every diagnostic here is read by a human who has to go look at the file, and
  # the mirror is a copy this script made, not a thing they can inspect on the box.
  herdr_live_transcript() {
    local c
    if [[ "$AGENT_KIND" == "codex" ]]; then
      if [[ -z "$CODEX_ROLLOUT" ]] || { ! hotline_remote_active && [[ ! -f "$CODEX_ROLLOUT" ]]; }; then
        CODEX_ROLLOUT=$(codex_find_rollout "$CALL_ID") || { CODEX_ROLLOUT=""; return 1; }
        printf '%s\n' "$CODEX_ROLLOUT" > "$CALL_DIR/codex_rollout.txt"
      fi
      local raw="$CODEX_ROLLOUT"
      if hotline_remote_active; then
        raw="$CALL_DIR/codex_rollout_mirror.jsonl"
        hotline_remote_fetch_transcript "$raw" "$CODEX_ROLLOUT" >/dev/null || return 1
      fi
      codex_rollout_normalize "$raw" "$CALL_DIR/codex_transcript.jsonl" || return 1
      printf '%s' "$CALL_DIR/codex_transcript.jsonl"; return 0
    fi
    if hotline_remote_active; then
      if hotline_remote_fetch_transcript "$REMOTE_MIRROR" "${TRANSCRIPT_CANDIDATES[@]}" >/dev/null; then
        printf '%s' "$REMOTE_MIRROR"; return 0
      fi
      return 1
    fi
    for c in "${TRANSCRIPT_CANDIDATES[@]}"; do
      if [[ -f "$c" ]]; then printf '%s' "$c"; return 0; fi
    done
    return 1
  }

  # A herdr call dir with no agent name is a launcher bug, and it stays one — but the
  # ANSWER may already be on disk, and refusing to look for it because the gate is
  # missing would throw away a completed work order. So the loop below runs its
  # transcript read first and only refuses when it reaches the point of needing the
  # gate. (HAS_GATE is also what keeps the lifecycle probes from querying an empty
  # agent name.)
  HAS_GATE=true
  [[ -z "$AGENT" ]] && HAS_GATE=false

  # herdr never closes anything after a call: outliving disconnects is the reason
  # to pick this transport, and a follow-up re-targets this same agent by
  # name. keep_workspace.txt is written 'true' by the launcher and this is where
  # that promise is kept — the agent and its pane are left live on every exit path.
  # (`herdr pane close $(cat $CALL_DIR/herdr_pane.txt)` is the manual teardown.)

  # A `blocked` callee is waiting on INPUT, and that is a DIFFERENT fact from every
  # other reason the transcript has no terminal STATUS yet. `working` means be
  # patient; a gone agent means it died; a timeout means the budget was too small.
  # `blocked` means a human has to look — a permission gate, or the callee asking a
  # question — and waiting longer cannot change it. So it gets its own exit (5) and
  # its own message instead of being spent as 30 minutes of budget and reported as a
  # timeout. It is NOT a new terminal STATUS: the protocol is untouched, this is the
  # LIFECYCLE saying why no STATUS is coming.
  #
  # Recorded through record_waiter_timeout on purpose. That marker means "a waiter
  # stopped, but the call did not fail" — which is exactly this: once the human
  # clears the gate, re-running on the same call_dir clears done+error.txt and reads
  # the answer with a fresh budget. Writing done+error.txt WITHOUT the marker (the
  # remote-failure shape) would make every later invocation replay this instead.
  #
  # blocked_confirmed is the gate on all of that: a settle is never acted on
  # unbacked. `blocked` can be a blink — a gate the callee's own hook answered a
  # moment later — so one confirming read separates a real dialog box from a
  # flicker, and it updates LAST_STATUS on the way past. Every caller goes through
  # this, so the rule has ONE implementation: the first version confirmed at the top
  # of the loop but not at the end of the budget, and the end-of-budget path then
  # ended calls on a state the confirming probe would have refuted.
  blocked_confirmed() {
    $BLOCKED_SETTLE && $HAS_GATE || return 1
    herdr_agent_status "$AGENT"; LAST_STATUS="$HERDR_AGENT_STATUS"
    [[ "$LAST_STATUS" == "blocked" ]]
  }

  report_blocked() {  # report_blocked <what-we-had-read>
    {
      echo "herdr agent $AGENT is BLOCKED and its transcript carries no terminal STATUS for call_id=$CALL_ID — the callee is waiting on INPUT, not still working, and this is not a timeout."
      echo "That is a permission gate or a genuine question, and only a human can clear it: \`${HERDR_HOP}herdr agent attach $AGENT\` shows what it is asking. (Unattended callees avoid the permission case by dialing with HOTLINE_DANGEROUSLY_SKIP_PERMISSIONS=1 — a real trust decision, see the plugin README.)"
      echo "Read so far: $1 (transcript $TRANSCRIPT_PATH)."
      echo "Nothing was sent by this script and no answer was discarded. Once the callee is unblocked, re-run this script on the same call_dir to resume with a fresh ${TIMEOUT}s budget."
    } > "$CALL_DIR/error.txt"
    record_waiter_timeout "mode=herdr settle=blocked"
    touch "$CALL_DIR/done"
    cat "$CALL_DIR/error.txt" >&2
    exit 5
  }

  # A turn that ENDED without our STATUS. herdr settles a callee `idle` whether it
  # finished properly or its turn died, so the settle alone means nothing — the
  # transcript says which. Claude Code writes a synthetic assistant row flagged
  # `isApiErrorMessage` when a turn dies on an API error and then goes idle; that
  # row coming after our prompt (or after our last WORK_IN_PROGRESS) is the turn's
  # last word. Only user/assistant rows are matched for the nonce: api-request-blob
  # rows replay the whole conversation, nonce included.
  turn_ended_on_api_error() {  # <transcript>
    jq -Rn --arg n "$CALL_ID" '
      [inputs | fromjson? | select(type == "object" and .isSidechain != true
                                   and (.type == "user" or .type == "assistant"))] as $r
      | ([range(0; $r | length) | select(($r[.] | tostring) | contains($n))] | last) as $i
      | if $i == null then false
        else ([$r[$i + 1:][] | select(.type == "assistant")] | last | .isApiErrorMessage == true)
        end' "$1" 2>/dev/null | grep -qx true
  }

  # The oldest background task the callee launched after OUR prompt that has not
  # finished: a launch (Bash run_in_background → toolUseResult.backgroundTaskId,
  # Monitor → taskId + timeoutMs, async Agent → isAsync + agentId) with no later
  # <task-notification> carrying its <task-id> and a terminal <status>, and no later
  # TaskStop. A Monitor's per-event notices carry no <status>, so they leave it open.
  # A notice that lands mid-turn arrives as an attachment row (type "queued_command",
  # text in .attachment.prompt), not a user row. queue-operation rows are not read:
  # they only record the enqueue/remove, the attachment is the delivery, and a notice
  # still queued has not reached the callee.
  # Scoped to rows after this call's prompt: a task from an earlier turn that was
  # reaped without a notice would otherwise hold every later call open. Prints the
  # id; prints nothing when none is open.
  open_background_task() {  # <transcript>
    jq -Rrn --arg n "$CALL_ID" '
      def txt: if type == "string" then . elif type == "array" then (map(.text? // "") | join("")) else "" end;
      [inputs | fromjson? | select(type == "object" and .isSidechain != true
                                   and (.type == "user" or .type == "assistant"
                                        or (.type == "attachment" and .attachment.type == "queued_command")))] as $r
      | ([range(0; $r | length) | select($r[.].type == "user" and (($r[.] | tostring) | contains($n)))] | first) as $p
      | if $p == null then empty else
          [range($p + 1; $r | length) as $i | $r[$i] as $row
           | ((($row.toolUseResult // null) | if type == "object"
                 then (.backgroundTaskId // (if .timeoutMs != null then .taskId else null end)
                       // (if .isAsync == true then .agentId else null end))
                 else null end) // empty) as $id
           | {i: $i, id: $id}] as $launches
          | [range($p + 1; $r | length) as $i | $r[$i] as $row
             | (if ($row.type == "user" or $row.type == "attachment") then
                  (($row.message.content // $row.attachment.prompt) | txt | [scan("<task-notification>[\\s\\S]*?</task-notification>")][]
                   | select(test("<status>(completed|failed|killed|stopped)</status>"))
                   | capture("<task-id>(?<id>[^<]+)</task-id>").id)
                else
                  (($row.message.content // []) | if type == "array" then .[] else empty end
                   | select(.type == "tool_use" and .name == "TaskStop") | .input.task_id // empty)
                end) as $id
             | {i: $i, id: $id}] as $closers
          | [$launches[] | . as $l | select(([$closers[] | select(.id == $l.id and .i > $l.i)] | length) == 0)]
          | first | .id // empty
        end' "$1" 2>/dev/null || true
  }

  # Did the callee's turn END off-protocol? True when, after our prompt, the last
  # row is an end_turn assistant message (not an API-error row), that message
  # carries no WORK_IN_PROGRESS for our nonce in any case (a callee that says it
  # is still going and ends its turn is waiting on something), and the callee
  # scheduled no wake of its own (ScheduleWakeup / CronCreate). A STATUS it did
  # write already resolved in the extractor, so reaching here means none did.
  # Prints {"text": <the ending message>} when true, nothing otherwise. The
  # background-task half of "waiting on its own work" is open_background_task.
  turn_ended_off_protocol() {  # <transcript>
    jq -Rcn --arg n "$CALL_ID" '
      def txt: [.message.content[]? | select(.type == "text") | .text] | join("\n");
      [inputs | fromjson? | select(type == "object" and .isSidechain != true
                                   and (.type == "user" or .type == "assistant")
                                   and (.isMeta // false) != true)] as $r
      | ([range(0; $r | length) | select($r[.].type == "user" and (($r[.] | tostring) | contains($n)))] | first) as $p
      | if $p == null then empty else
          $r[$p + 1:] as $after
          | ($after | last) as $la
          | if $la == null or $la.type != "assistant" or ($la.isApiErrorMessage // false)
               or (($la.message.stop_reason // "") != "end_turn") then empty
            elif any($after[] | select(.type == "assistant") | .message.content[]?;
                     .type == "tool_use" and (.name == "ScheduleWakeup" or .name == "CronCreate")) then empty
            else
              ([$after[] | select(.type == "assistant")
                         | select(if $la.message.id == null then . == $la else .message.id == $la.message.id end)
                         | txt] | join("\n")) as $t
              | if ($t | ascii_downcase | test("(^|\n)status: work_in_progress( [^\n]*)? call_id=" + ($n | ascii_downcase) + "[[:space:]]*($|\n)"))
                then empty else {text: $t} end
            end
        end' "$1" 2>/dev/null || true
  }

  # BG_OPEN_ID for this transcript size (see open_background_task). Codex rollouts
  # carry no task signal, so a codex callee never has one.
  refresh_bg_open() {  # <transcript> <size>
    [[ "$AGENT_KIND" == "codex" ]] && { BG_OPEN_ID=""; return 0; }
    [[ "$2" == "$BG_CHECKED_SIZE" ]] && return 0
    BG_CHECKED_SIZE="$2"
    BG_OPEN_ID=$(open_background_task "$1")
  }

  # The bytes the callee has written: its transcript plus, locally, its subagents'
  # transcripts beside it. A callee that ended its turn to wait on its own Agent
  # subagents sits `idle` with a flat main transcript while they work; only their
  # files show it. A remote call has only the main-transcript mirror.
  activity_size() {  # <transcript>
    # A codex callee's tool calls land in the raw rollout, never in the normalized
    # copy (which carries messages only), so the rollout is what shows it working.
    if [[ "$AGENT_KIND" == "codex" && -n "$CODEX_ROLLOUT" ]]; then
      local raw="$CODEX_ROLLOUT"
      hotline_remote_active && raw="$CALL_DIR/codex_rollout_mirror.jsonl"
      wc -c < "$raw" 2>/dev/null | tr -d '[:space:]'; return 0
    fi
    {
      wc -c < "$1"
      local d="${1%.jsonl}/subagents"
      if ! hotline_remote_active && [[ -d "$d" ]]; then
        find "$d" -maxdepth 1 -type f -name '*.jsonl' -exec wc -c {} + || true
      fi
    } 2>/dev/null | awk '$2 != "total" { s += $1 } END { print s + 0 }'
  }

  # The API-error verdict must survive a second settled read with the transcript
  # unchanged: Claude Code can auto-continue after the error row (an assistant row
  # or tool_result 0.2–3s later, no user row between), so the first read alone can
  # land inside a turn that is still going.
  api_stall_confirmed() {  # <transcript> <size at the first read>
    local t0; t0=$(date +%s)
    sleep "$STALL_SETTLE"
    SETTLE_SECONDS=$(( $(date +%s) - t0 ))
    [[ $SETTLE_SECONDS -lt $STALL_SETTLE_TICKS ]] && SETTLE_SECONDS=$STALL_SETTLE_TICKS
    herdr_agent_status "$AGENT"; LAST_STATUS="$HERDR_AGENT_STATUS"
    [[ "$LAST_STATUS" == "idle" || "$LAST_STATUS" == "done" ]] || return 1
    [[ "$(wc -c < "$1" 2>/dev/null | tr -d '[:space:]')" == "$2" ]] || return 1
    turn_ended_on_api_error "$1"
  }

  report_stalled() {  # report_stalled <condition sentence> [<the callee's last message>]
    local target
    target=$(cat "$CALL_DIR/cwd.txt" 2>/dev/null || echo "<the same target>")
    {
      echo "herdr agent $AGENT is STALLED: $1 Its transcript carries no terminal STATUS for call_id=$CALL_ID, so no answer is coming without a nudge — this is not a timeout."
      echo "Resume: send a follow-up dial to the same target ($target). hotline re-targets agent $AGENT and the callee continues its session with its context intact — tell it its last turn ended early and to finish and emit its STATUS."
      echo "Look first: \`${HERDR_HOP}herdr agent attach $AGENT\` · transcript $TRANSCRIPT_PATH. Nothing was sent by this script; if the callee is only idle waiting on its own background work, re-run this script on the same call_dir to keep waiting with a fresh ${TIMEOUT}s budget."
      if [[ -n "${2:-}" ]]; then
        echo "Its last message (no recognised STATUS; the work may well be done — read it before re-dialing):"
        printf '%s\n' "${2:0:4000}"
      fi
    } > "$CALL_DIR/error.txt"
    record_waiter_timeout "mode=herdr settle=stalled"
    touch "$CALL_DIR/done"
    cat "$CALL_DIR/error.txt" >&2
    exit 6
  }

  # The gate's per-iteration budget. `agent wait` blocks until the agent settles,
  # so a slice bounds how long we go without re-reading the transcript: a callee
  # that emits its terminal STATUS mid-turn and keeps working would otherwise not
  # be noticed until it settled. It also bounds a wait on an agent that has already
  # settled (which returns instantly) into a poll rather than a spin.
  GATE_SLICE_MS="${HOTLINE_HERDR_WAIT_SLICE_MS:-30000}"

  H_ELAPSED=0
  H_SUBMITTED=false
  SUBMIT_UNCONFIRMED=false
  LAST_STATUS=""
  FILE_GRACE=10
  # Set when the gate settled on `blocked`. Acted on at the TOP of the next
  # iteration, after that iteration's transcript read: a callee can emit its
  # terminal STATUS and then block (on the next thing it wants to do), and an answer
  # on disk outranks the lifecycle every time.
  BLOCKED_SETTLE=false
  # Quiet-window state: the activity size last seen (activity_size), and the
  # H_ELAPSED at which the callee was last either growing it or not settled. API_CHECKED_SIZE
  # keeps the API-error scan to once per transcript change.
  LAST_SIZE=-1
  QUIET_SINCE=0
  API_CHECKED_SIZE=-1
  BG_CHECKED_SIZE=-1
  BG_OPEN_ID=""
  ENDED_CHECKED_SIZE=-1
  ENDED_JSON=""
  # Grace-window state, as in cmux mode: -1 = no preempting prompt seen yet.
  H_PREEMPT_SEEN_AT=-1
  H_PREEMPT_TEXT=""
  # Exit 3 is recorded resumable (record_waiter_timeout): it is a guess about a
  # human's intent, so a caller who knows the interjection was theirs can re-run on
  # the same call_dir — with a larger HOTLINE_PREEMPT_GRACE — and keep waiting.
  herdr_preempt_exit() {
    {
      echo "Callee reassigned mid-call — a new prompt arrived in its session after ours, and no STATUS for call_id=$CALL_ID arrived within the ${PREEMPT_GRACE}s grace window after the preempting prompt."
      echo "Preempting prompt: $H_PREEMPT_TEXT"
      echo "herdr agent: $AGENT · transcript: $TRANSCRIPT_PATH"
      echo "Our work order may well have completed anyway — read the transcript, or \`${HERDR_HOP}herdr agent attach $AGENT\`, before re-dialing."
      echo "If that prompt was a side note and the order is still running, re-run this script on the same call_dir to keep waiting (raise HOTLINE_PREEMPT_GRACE so the window outlasts the work); it sends nothing."
    } > "$CALL_DIR/error.txt"
    record_waiter_timeout "mode=herdr preempted"
    touch "$CALL_DIR/done"
    cat "$CALL_DIR/error.txt" >&2
    exit 3
  }
  while [[ $H_ELAPSED -lt $TIMEOUT ]]; do
    # --- The transcript FIRST, every iteration. -----------------------------
    # Before the gate, deliberately: the answer may already be on disk (the callee
    # settled while a previous waiter was between polls, or before this waiter
    # started at all), and asking herdr to wait for a state change that has already
    # happened would burn a whole slice to learn nothing.
    LIVE_TRANSCRIPT=$(herdr_live_transcript) || LIVE_TRANSCRIPT=""
    # Only for a local call: remotely LIVE_TRANSCRIPT is the mirror this script
    # wrote, and reporting it as "the transcript" would send a reader to a temp copy
    # instead of the file on the box that is still being appended to.
    if [[ -n "$LIVE_TRANSCRIPT" && "$AGENT_KIND" == "codex" ]]; then
      # Found inside the $(…) above, so only its file reached this shell.
      [[ -z "$CODEX_ROLLOUT" && -s "$CALL_DIR/codex_rollout.txt" ]] && CODEX_ROLLOUT=$(cat "$CALL_DIR/codex_rollout.txt")
      TRANSCRIPT_PATH="$CODEX_ROLLOUT"
    elif [[ -n "$LIVE_TRANSCRIPT" ]] && ! hotline_remote_active; then
      TRANSCRIPT_PATH="$LIVE_TRANSCRIPT"
    fi
    if [[ -n "$LIVE_TRANSCRIPT" ]]; then
      set +e
      T_OUT=$(bash "$TRANSCRIPT_EXTRACT" "$LIVE_TRANSCRIPT" "$CALL_ID" "$STATUS_CLASSES_FILE" 2>/dev/null)
      T_RC=$?
      set -e
      case $T_RC in 0|13|14|15) ;; *) superseded_exit "$LIVE_TRANSCRIPT" ;; esac
      case $T_RC in
        0)   # turn complete
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          emit_response_json
          exit 0
          ;;
        13)  # checkpoint reached — reply ready, work order unfinished, agent live
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          emit_response_json
          exit 4
          ;;
        14)  # the callee ended its turn on a question — agent live for the answer
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          emit_response_json
          exit 7
          ;;
        15)  # the turn ended on a STATUS word in no class — agent live, as on 14
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          emit_response_json
          exit 9
          ;;
        10)                       # submitted, model working — be patient
          H_SUBMITTED=true
          # Post-interjection evidence we are still the live order voids the window.
          H_PREEMPT_SEEN_AT=-1
          H_PREEMPT_TEXT=""
          ;;
        12)                       # a new prompt landed after ours, nothing since names our nonce
          # Same grace window as cmux mode, for the same reason: a human redirecting
          # THIS order and one reassigning the session look identical until the
          # callee's next STATUS. herdr used to exit 3 here on first sight, so one
          # typed note into a remote callee ended the wait on a live work order.
          H_PREEMPT_TEXT="$T_OUT"
          if [[ $H_PREEMPT_SEEN_AT -lt 0 ]]; then
            H_PREEMPT_SEEN_AT=$H_ELAPSED
            echo "hotline: a new prompt arrived in the callee's session after ours — it may be a redirect of this same work order, so waiting ${PREEMPT_GRACE}s for a STATUS naming call_id=$CALL_ID before giving up." >&2
          fi
          if [[ $((H_ELAPSED - H_PREEMPT_SEEN_AT)) -ge $PREEMPT_GRACE ]]; then
            herdr_preempt_exit
          fi
          ;;
        11)                       # nothing in the transcript carries the nonce yet
          # cmux answers "unsubmitted or merely queued?" by reading the callee's
          # input box. herdr cannot see that box at all (alternate screen), so the
          # honest substitute is its lifecycle state — which is a genuine signal and
          # not a guess: an agent sitting `idle`/`done` with no record of our nonce
          # anywhere is very unlikely to be about to answer it, while a `working`
          # one plainly has something in flight. Neither is proof, so this REPORTS
          # and keeps waiting rather than concluding.
          if ! $H_SUBMITTED && [[ $H_ELAPSED -ge $SUBMIT_DEADLINE ]] && ! $SUBMIT_UNCONFIRMED; then
            SUBMIT_UNCONFIRMED=true
            LAST_STATUS=""
            $HAS_GATE && { herdr_agent_status "$AGENT"; LAST_STATUS="$HERDR_AGENT_STATUS"; }
            echo "hotline: no submit confirmation within ${SUBMIT_DEADLINE}s — nothing in $TRANSCRIPT_PATH carries call_id=$CALL_ID. herdr reports agent ${AGENT:-<none recorded>} as '${LAST_STATUS:-unreadable}'. Still waiting (up to ${TIMEOUT}s); \`${HERDR_HOP}herdr agent attach $AGENT\` shows what it is actually doing." >&2
          fi
          ;;
        *)   # extractor usage / read error — no second tier to fall back to
          echo "transcript-extract.sh failed on $TRANSCRIPT_PATH (rc=$T_RC). herdr has no screen fallback; read the transcript directly." >&2
          exit 1
          ;;
      esac
    elif [[ $H_ELAPSED -ge $FILE_GRACE ]]; then
      # The transcript does NOT exist until the first prompt lands, so a brief
      # absence right after launch is normal. A LASTING absence is not, and there
      # is nothing else to read: say so instead of waiting out 30 minutes.
      #
      # EVERY candidate is named, not just the one we would have reported. This
      # message used to name a single derived path and assert the prompt never
      # arrived — and it said that, live, about a callee whose finished answer was
      # sitting in the OTHER spelling of that same path.
      LAST_STATUS=""
      $HAS_GATE && { herdr_agent_status "$AGENT"; LAST_STATUS="$HERDR_AGENT_STATUS"; }
      # A blocked callee with no transcript at all is still a blocked callee, and
      # that is the more useful thing to say: "the prompt never reached the agent"
      # sends a reader hunting a delivery bug when what is actually there is a gate
      # the callee raised before it could record anything (a trust prompt at
      # startup, say).
      #
      # THROUGH blocked_confirmed, like every other path that ends a call on this
      # state. This one used to act on the single read above — the one exception,
      # and the reason the documented "always re-probed" promise was not true. A
      # blink refuted here now falls through to the message below, which reports the
      # state the confirming probe actually found.
      #
      # One poll tick between the two reads, unlike the other two callers: they
      # reach blocked_confirmed with a whole `agent wait` slice already spent since
      # the state was read, and this branch would otherwise read twice in the same
      # instant — which filters nothing.
      if [[ "$LAST_STATUS" == "blocked" ]]; then
        sleep "$POLL_SLEEP"
        BLOCKED_SETTLE=true
        blocked_confirmed && report_blocked "no transcript at any derived path ($ALL_CANDIDATES)"
        BLOCKED_SETTLE=false
      fi
      {
        echo "No transcript after ${H_ELAPSED}s at any derived path ($ALL_CANDIDATES) — a herdr callee's transcript appears as soon as its first prompt lands, so this means the prompt never reached the agent (or the session id is wrong)."
        echo "herdr reports agent ${AGENT:-<none recorded>} as '${LAST_STATUS:-unreadable}'. Check \`herdr agent get $AGENT\`, or attach to it; do NOT blindly re-dial."
        echo "Nothing was sent by this script and no terminal state was recorded, so re-running it on the same call_dir simply looks again."
      } >&2
      exit 1
    fi

    # --- Blocked, and the transcript above had nothing terminal for us. ------
    # The answer on disk has already had its chance (above), so a confirmed block
    # here is the real reason no STATUS is coming. An unconfirmed one moved on, so
    # the flag is dropped and the wait continues.
    if blocked_confirmed; then
      report_blocked "no terminal STATUS for call_id=$CALL_ID in $TRANSCRIPT_PATH"
    fi
    BLOCKED_SETTLE=false

    # --- The gate. ----------------------------------------------------------
    # No agent name recorded: the transcript read above got its chance (which is the
    # whole reason this check is here and not up front — a completed work order on
    # disk is worth more than a tidy early exit), and now there is nothing to wait
    # ON. That is a launcher bug, so it fails loudly rather than degrading into a
    # bare file poll that would sit here for the full budget.
    if ! $HAS_GATE; then
      {
        echo "Cannot gate a herdr wait: $CALL_DIR has no herdr_agent.txt, so there is no agent to wait on (launcher bug)."
        echo "The transcript was read first and carries no terminal STATUS for call_id=$CALL_ID yet ($ALL_CANDIDATES) — read it directly, or \`herdr agent list\` to find the callee and record its name."
      } >&2
      exit 1
    fi

    # An agent whose name no longer resolves has EXITED (herdr clears the name with
    # it). Checked after the transcript read, so a callee that answered and then
    # quit is reported as an answer, not as a death.
    herdr_agent_status "$AGENT"; LAST_STATUS="$HERDR_AGENT_STATUS"
    if [[ -z "$LAST_STATUS" ]]; then
      {
        echo "herdr agent $AGENT is gone (${HERDR_CLI_ERR:-no live agent answers to that name}) and its transcript carries no terminal STATUS for call_id=$CALL_ID — the callee exited before answering."
        echo "The transcript is still on disk at $TRANSCRIPT_PATH; read it before re-dialing."
      } > "$CALL_DIR/error.txt"
      touch "$CALL_DIR/done"
      cat "$CALL_DIR/error.txt" >&2
      exit 1
    fi

    # Block until the lifecycle settles, bounded by the slice. Whether it settled or
    # timed out is still not branched on: a timeout means "still working", which is
    # exactly what the next transcript read will confirm or refute. This is a gate,
    # not a verdict — herdr's states are too coarse to be one (see the block header).
    #
    # WHICH state it settled on is worth one question, though: `blocked` is the one
    # answer that no further waiting can improve, and reporting it is the whole point
    # of gating on a lifecycle instead of a screen. Read from the wait's own reply
    # when it carries a state, else asked outright — the state matters more than the
    # shape of the reply that happened to deliver it.
    GATE_START=$(date +%s)
    GATE_STATE=""
    if herdr_cli agent wait "$AGENT" "${HERDR_SETTLED_ARGS[@]}" \
         --timeout "$GATE_SLICE_MS" >/dev/null 2>&1; then
      GATE_STATE=$(jq -r '.result.agent.agent_status // empty' <<<"$HERDR_CLI_OUT" 2>/dev/null || true)
      if [[ -z "$GATE_STATE" ]]; then
        herdr_agent_status "$AGENT"; GATE_STATE="$HERDR_AGENT_STATUS"
      fi
    fi
    [[ -n "$GATE_STATE" ]] && LAST_STATUS="$GATE_STATE"
    BLOCKED_SETTLE=false
    [[ "$GATE_STATE" == "blocked" ]] && BLOCKED_SETTLE=true
    GATE_SECONDS=$(( $(date +%s) - GATE_START ))
    [[ $GATE_SECONDS -lt 0 ]] && GATE_SECONDS=0

    # --- Settled with our prompt submitted: did the turn end without us? -----
    SETTLE_SECONDS=0
    if $H_SUBMITTED && [[ -n "$LIVE_TRANSCRIPT" ]] \
       && [[ "$GATE_STATE" == "idle" || "$GATE_STATE" == "done" ]]; then
      T_SIZE=$(wc -c < "$LIVE_TRANSCRIPT" 2>/dev/null | tr -d '[:space:]') || T_SIZE=0
      A_SIZE=$(activity_size "$LIVE_TRANSCRIPT")
      if [[ "$A_SIZE" != "$LAST_SIZE" ]]; then LAST_SIZE="$A_SIZE"; QUIET_SINCE=$H_ELAPSED; fi
      if [[ "$T_SIZE" != "$API_CHECKED_SIZE" ]]; then
        API_CHECKED_SIZE="$T_SIZE"
        if turn_ended_on_api_error "$LIVE_TRANSCRIPT"; then
          api_stall_confirmed "$LIVE_TRANSCRIPT" "$T_SIZE" \
            && report_stalled "its last turn ended on an API error (a synthetic \`isApiErrorMessage\` row, e.g. \"API Error: Connection lost mid-response\") and herdr reports it '$LAST_STATUS' on two settled reads."
          # Refuted: the next settled iteration scans again, size changed or not.
          API_CHECKED_SIZE=-1
        fi
      fi
      # The turn visibly ENDED with no STATUS for us and nothing of its own still
      # running: no answer is coming, so the short ended settle applies instead of
      # the plain window. The settle (not zero) leaves room for a Claude Code
      # auto-continue and for subagent files still growing.
      if [[ "$STALL_SECONDS" -gt 0 && "$ENDED_STALL_SECONDS" -gt 0 ]] \
         && [[ $((H_ELAPSED - QUIET_SINCE)) -ge "$ENDED_STALL_SECONDS" ]]; then
        if [[ "$T_SIZE" != "$ENDED_CHECKED_SIZE" ]]; then
          ENDED_CHECKED_SIZE="$T_SIZE"
          ENDED_JSON=$(turn_ended_off_protocol "$LIVE_TRANSCRIPT")
        fi
        if [[ -n "$ENDED_JSON" ]]; then
          refresh_bg_open "$LIVE_TRANSCRIPT" "$T_SIZE"
          if [[ -z "$BG_OPEN_ID" ]]; then
            report_stalled "its turn ended (end_turn) with no STATUS for this call, nothing of its own is running, and herdr has reported it '$GATE_STATE' with an unchanged transcript for $((H_ELAPSED - QUIET_SINCE))s (HOTLINE_ENDED_STALL_SECONDS=$ENDED_STALL_SECONDS)." \
              "$(jq -r '.text' <<<"$ENDED_JSON")"
          fi
        fi
      fi
      if [[ "$STALL_SECONDS" -gt 0 && $((H_ELAPSED - QUIET_SINCE)) -ge "$STALL_SECONDS" ]]; then
        # A callee waiting on its own background task looks exactly like a dead turn
        # from here, so an open task extends the quiet window to its own, longer
        # budget. A codex rollout is normalized to messages only and carries no such
        # task, so codex keeps the plain window. Cached per transcript size: the
        # quiet window is by definition a run of polls over an unchanged file.
        [[ "$BG_STALL_SECONDS" -gt 0 ]] && refresh_bg_open "$LIVE_TRANSCRIPT" "$T_SIZE"
        if [[ "$BG_STALL_SECONDS" -gt 0 && "$AGENT_KIND" != "codex" && -n "$BG_OPEN_ID" ]]; then
          if [[ $((H_ELAPSED - QUIET_SINCE)) -ge "$BG_STALL_SECONDS" ]]; then
            report_stalled "herdr has reported it '$GATE_STATE' with an unchanged transcript for $((H_ELAPSED - QUIET_SINCE))s while it waited on background task $BG_OPEN_ID (HOTLINE_BACKGROUND_STALL_SECONDS=$BG_STALL_SECONDS)."
          fi
        else
          report_stalled "herdr has reported it '$GATE_STATE' with an unchanged transcript for $((H_ELAPSED - QUIET_SINCE))s (HOTLINE_STALL_SECONDS=$STALL_SECONDS)."
        fi
      fi
    else
      QUIET_SINCE=$H_ELAPSED
    fi

    sleep "$POLL_SLEEP"
    # The gate's real wall time is charged to the budget alongside the tick, or a
    # 30s block would cost 2s of a 1800s budget and this loop would run for hours.
    # A refuted API-error settle is charged too (QUIET_SINCE runs on this clock).
    H_ELAPSED=$((H_ELAPSED + POLL_INTERVAL + GATE_SECONDS + SETTLE_SECONDS))
  done

  # The budget ran out on the same iteration the gate settled `blocked`, so the loop
  # exited before the check at its top could run. The blocked report is still the
  # true one — "timed out" would send a reader looking for a slow work order — and
  # nothing is lost either way, because both paths mark the call resumable and a
  # re-run re-reads the transcript first.
  if blocked_confirmed; then
    report_blocked "no terminal STATUS for call_id=$CALL_ID within the ${TIMEOUT}s budget ($ALL_CANDIDATES)"
  fi
  # Budget gone mid-grace: the last thing we knew was a preemption — report that.
  if [[ $H_PREEMPT_SEEN_AT -ge 0 ]]; then herdr_preempt_exit; fi

  {
    if $SUBMIT_UNCONFIRMED; then
      echo "Timed out after ${TIMEOUT}s waiting on herdr agent $AGENT with NO submit confirmation — nothing in the transcript ever carried call_id=$CALL_ID ($ALL_CANDIDATES)."
      echo "Last state herdr reported: '${LAST_STATUS:-unreadable}'. Either the prompt never landed or the callee has been busy the whole time; herdr cannot tell these apart from outside (its states do not name what is being worked on)."
    else
      echo "Timed out waiting for the herdr callee to finish (${TIMEOUT}s) — $TRANSCRIPT_PATH, agent $AGENT, last state '${LAST_STATUS:-unreadable}'."
      echo "The callee may simply be slower than the budget."
    fi
    echo "Re-run this script on the same call_dir to resume with a fresh ${TIMEOUT}s budget; it re-reads the transcript and sends nothing. The agent is still live — \`${HERDR_HOP}herdr agent attach $AGENT\` to look."
  } > "$CALL_DIR/error.txt"
  record_waiter_timeout "mode=herdr"
  touch "$CALL_DIR/done"
  cat "$CALL_DIR/error.txt" >&2
  exit 1
fi

if $CMUX_MODE; then
  # Resolve the read-screen target: a surface (side-by-side/window placement)
  # or a workspace (detached placement). See SURFACE_MODE above — the placement
  # decides, not which handle files happen to be present.
  if $SURFACE_MODE; then
    REF=$(cat "$CALL_DIR/surface_ref.txt")
    READ_TARGET=(--surface "$REF")
  else
    REF=$(cat "$CALL_DIR/workspace_ref.txt")
    READ_TARGET=(--workspace "$REF")
  fi
  WS_REF="$REF"
  # THE CLOSE GETS THE UUID; the reads and the diagnostics keep the ref the
  # launcher sent to. `close-workspace` fires up to 30 minutes after that ref was
  # minted, and `workspace:N` names whatever sits in slot N at close time — a tab
  # earlier in the window closing renumbers it onto the USER'S workspace, which is
  # then the one reaped, with whatever was running in it. The launcher records
  # workspace_id.txt for exactly this (cmux-call-async.sh's detached path); a call
  # dir written before it existed has only the ref, which is what it always used.
  WS_CLOSE_REF="$WS_REF"
  if ! $SURFACE_MODE && [[ -s "$CALL_DIR/workspace_id.txt" ]]; then
    WS_CLOSE_REF=$(cat "$CALL_DIR/workspace_id.txt")
  fi
  # The handle of the surface hosting the REPL, whatever the placement — for advice
  # that has to name a SURFACE. In surface mode WS_REF already is one; a detached
  # call records surface_ref.txt too now, so `--surface <a workspace ref>` no
  # longer has to be printed at a caller who would run it.
  SURFACE_HANDLE="$WS_REF"
  if ! $SURFACE_MODE && [[ -s "$CALL_DIR/surface_ref.txt" ]]; then
    SURFACE_HANDLE=$(cat "$CALL_DIR/surface_ref.txt")
  fi
  KEEP=$(cat "$CALL_DIR/keep_workspace.txt" 2>/dev/null || echo false)
  LAUNCH_SCRIPT=$(cat "$CALL_DIR/launch_script.txt" 2>/dev/null || true)
  SESSION_ID=""
  [[ -f "$CALL_DIR/session_id.txt"        ]] && SESSION_ID=$(cat "$CALL_DIR/session_id.txt")
  [[ -z "$SESSION_ID" && -f "$CALL_DIR/session_id_preset.txt" ]] && \
    SESSION_ID=$(cat "$CALL_DIR/session_id_preset.txt")
  ESC=$(printf '\x1b')

  # Per-call nonce match. When call_id.txt is present (new launcher), we
  # require every STATUS line we accept to carry `call_id=<nonce>`. This
  # makes replayed scrollback from `claude --resume` (which restores the
  # prior transcript including its STATUS markers) impossible to mistake
  # for completion of THIS call. Without the nonce, the bare regex would
  # match the replayed STATUS and return stale response text — see
  # claude-plugins-gkj for the failure mode.
  CALL_ID=""
  [[ -f "$CALL_DIR/call_id.txt" ]] && CALL_ID=$(cat "$CALL_DIR/call_id.txt")
  if [[ -n "$CALL_ID" ]]; then
    STATUS_TAIL=" call_id=${CALL_ID}[[:space:]]*\$"
    STATUS_TAIL_AWK=" call_id=${CALL_ID}[[:space:]]*$"
    # Free text between the word and the call_id. Only with a nonce: a bare line's
    # end-of-line anchor is all that tells a STATUS from prose that mentions one.
    STATUS_TEXT_AWK="( .*)?"
  else
    STATUS_TAIL="[[:space:]]*\$"
    STATUS_TAIL_AWK="[[:space:]]*$"
    STATUS_TEXT_AWK=""
  fi

  # AWAITING_REVIEW leaves the surface alone: a follow-up is expected, so closing
  # it would destroy the very session the caller is about to reply into. This is
  # the one path that overrides keep_workspace.txt=false. (claude-plugins-n4vy)
  cleanup_script_only() {
    rm -f "$LAUNCH_SCRIPT" 2>/dev/null || true
  }

  # A CLEANUP FAILURE IS RECORDED, NEVER SWALLOWED. Both closes below used to end
  # in `|| true`, so a close that cmux refused left no trace whatsoever: the call
  # reported success, the surface or tab stayed open, and nothing anywhere said why
  # (claude-plugins-5k43). The diagnostic goes to three places a reader actually
  # reaches — cleanup_err.txt in the call dir, this script's stderr, and an
  # additive `cleanup_error` on the response JSON, which is the only one the
  # calling AGENT reads by default. response.json is written before every call to
  # cleanup_workspace_and_script and re-read by emit_response_json, so the field
  # reaches stdout too.
  record_cleanup_failure() {
    printf '%s\n' "$1" >> "$CALL_DIR/cleanup_err.txt"
    printf 'hotline: %s\n' "$1" >&2
    [[ -f "$CALL_DIR/response.json" ]] || return 0
    if jq -c --arg e "$1" '. + {cleanup_error: $e}' "$CALL_DIR/response.json" \
         > "$CALL_DIR/response.json.tmp" 2>/dev/null; then
      mv -f "$CALL_DIR/response.json.tmp" "$CALL_DIR/response.json"
    else
      rm -f "$CALL_DIR/response.json.tmp"
    fi
    return 0
  }

  # `force` (first arg) is passed ONLY by the two sites that just captured the
  # response for OUR nonce. cmux 0.65.0 refuses to close a tab holding a live
  # process, and the callee's REPL always is one, so without it the tab this
  # placement promises to auto-close never closes. Timeout and transport-failure
  # callers share this function and must not force: they have no such proof.
  cleanup_workspace_and_script() {
    local out force=""
    [[ "${1:-}" == "force" ]] && force="--force"
    rm -f "$LAUNCH_SCRIPT" 2>/dev/null || true
    [[ "$KEEP" == "true" ]] && return 0
    # Stdout is discarded on both paths — close-{surface,workspace}'s "OK …"
    # message would otherwise pollute the JSON we emit on stdout, breaking jq
    # parsing in callers. Stderr is now CAPTURED rather than discarded, because it
    # is the only thing that says why a close did not happen.
    if $SURFACE_MODE; then
      # --workspace is not optional here, even for a surface UUID — see
      # cmux_close_surface_scoped in repl-state.sh. Surface placements default to
      # KEEP=true (the surface lives in the caller's own window and is meant to
      # stay visible), so this branch is only reached when a caller asked for a
      # surface placement AND for it to be closed.
      cmux_close_surface_scoped "response-time cleanup" "$WS_REF" ${force:+force} \
        || record_cleanup_failure "could not close surface $WS_REF after the response: $CMUX_CLOSE_ERR"
    else
      # A DETACHED callee's tab auto-closes once its response is captured — that is
      # the placement's contract, and it is why a detached call is closed by
      # WORKSPACE even though it records a surface handle now: cmux refuses to close
      # the last surface in a workspace ("invalid_state: Cannot close the last
      # surface"), so closing the surface would leave the tab open forever
      # (claude-plugins-zaus). A follow-up arriving after this reads its cached
      # surface as gone and takes the existing `surface-reuse→fresh(...)` path.
      if ! out=$(CMUX_QUIET=1 cmux close-workspace --workspace "$WS_CLOSE_REF" ${force:+"$force"} 2>&1); then
        record_cleanup_failure "could not close workspace $WS_CLOSE_REF after the response: $(cmux_err_text "$out")"
      fi
    fi
    return 0
  }

  # The one exit-3 site. Reached either at the end of the grace window or when the
  # overall budget runs out with the window still open — a budget expiring mid-grace
  # is still a preemption, and the generic timeout message would bury the one fact
  # the caller needs. PREEMPT_TEXT holds the latest preempting prompt the extractor
  # reported. (claude-plugins-mrpi)
  preempt_exit() {
    local surf
    surf=$(cat "$CALL_DIR/surface_ref.txt" 2>/dev/null || echo '?')
    {
      echo "Callee reassigned mid-call — a new prompt arrived in its session after ours, and no STATUS for call_id=$CALL_ID arrived within the ${PREEMPT_GRACE}s grace window after the preempting prompt."
      echo "Preempting prompt: $PREEMPT_TEXT"
      echo "Surface: $surf · transcript: $TRANSCRIPT_PATH"
      echo "Our work order may well have completed anyway — the surface and session are left OPEN so you can check: read the transcript or look at the surface before re-dialing."
      echo "If that prompt was a side note and the order is still running, re-run this script on the same call_dir to keep waiting (raise HOTLINE_PREEMPT_GRACE so the window outlasts the work); it sends nothing."
    } > "$CALL_DIR/error.txt"
    # Resumable, not terminal: the verdict is a guess about a human's intent, and
    # the caller may know better — it may have been their own side note.
    record_waiter_timeout "mode=transcript preempted"
    touch "$CALL_DIR/done"
    # Keeps the surface, like exit 4 does and for the same reason: this verdict is
    # inferred from a human's typing, the message tells the caller to go look at the
    # surface, and closing it would delete the evidence — plus a wrong exit 3 stays
    # cheap to recover from. (claude-plugins-mrpi)
    cleanup_script_only
    cat "$CALL_DIR/error.txt" >&2
    exit 3
  }

  ELAPSED=0
  # If the launcher already wrote done+error.txt, surface that immediately.
  if [[ -f "$CALL_DIR/done" && -f "$CALL_DIR/error.txt" ]]; then
    cat "$CALL_DIR/error.txt" >&2
    exit 1
  fi

  # === PRIMARY PATH: read the callee's structured JSONL transcript ===========
  # Rendering-independent submit-confirmation + response-capture. The transcript
  # is the source of truth (Claude Code flushes one JSON event per line in real
  # time); we correlate on the nonce in DATA, not on scraped pixels, so REPL
  # chrome changes can't break it. Falls through to the screen-scrape loop below
  # only when the path can't be derived or the file never appears — old
  # call_dirs, missing cwd.txt/session, or a mis-derived path. (claude-plugins-0pwc)
  TRANSCRIPT_PATH=""
  if [[ -n "$SESSION_ID" && -n "$CALL_ID" && -f "$CALL_DIR/cwd.txt" && -x "$TRANSCRIPT_PATH_SH" ]]; then
    RECV_CWD=$(cat "$CALL_DIR/cwd.txt")
    TRANSCRIPT_PATH=$(bash "$TRANSCRIPT_PATH_SH" --cwd "$RECV_CWD" --session "$SESSION_ID" 2>/dev/null || true)
  fi
  # A CODEX callee in a cmux surface: the same normalized-rollout transcript the herdr
  # branch reads (see codex-rollout.sh), refreshed at the top of every poll below.
  CMUX_AGENT_KIND="claude"
  [[ -s "$CALL_DIR/agent_kind.txt" ]] && CMUX_AGENT_KIND=$(tr -d '[:space:]' < "$CALL_DIR/agent_kind.txt")
  codex_refresh() { :; }
  if [[ "$CMUX_AGENT_KIND" == "codex" && -n "$CALL_ID" ]]; then
    # shellcheck source=../../../scripts/codex-rollout.sh
    source "$HOTLINE_SCRIPTS/codex-rollout.sh"
    TRANSCRIPT_PATH="$CALL_DIR/codex_transcript.jsonl"
    codex_refresh() {
      local r=""
      [[ -s "$CALL_DIR/codex_rollout.txt" ]] && r=$(cat "$CALL_DIR/codex_rollout.txt")
      if [[ -z "$r" || ! -f "$r" ]]; then
        r=$(codex_find_rollout "$CALL_ID") || return 0
        printf '%s\n' "$r" > "$CALL_DIR/codex_rollout.txt"
      fi
      codex_rollout_normalize "$r" "$TRANSCRIPT_PATH" || true
    }
    codex_refresh
  fi

  # Is the nonce sitting unsubmitted in the callee's input box? That is the only
  # thing that actually distinguishes "never submitted" from "submitted, queued
  # behind the callee's current turn" — the submit deadline cannot (mo8m).
  #
  # Measured: a user event lands 0.35-1.0s after Enter on an idle REPL, and
  # 3.1-4.2s when the REPL has anything in flight, because a follow-up sent
  # mid-turn is QUEUED and its event only lands when that turn ends. A callee
  # working a long task therefore has no upper bound worth hard-coding.
  #
  # We only ever ask this when the transcript shows NO submit evidence at all,
  # which is what makes the check sound: a submitted message renders into the
  # transcript, so if the nonce is on screen with nothing behind it, it is still
  # in the prompt box. Note a QUEUED message is also drawn on screen while it
  # waits — that used to read here as "unsubmitted", and the enqueue record now
  # rules it out before we ever look. (claude-plugins-1jpz)
  # A COLLAPSED PASTE HIDES THE NONCE. CC renders any paste over ~800 chars or 3
  # lines as `[Pasted text #N +M lines]`, so a parked work order — which is most of
  # them — puts nothing on screen that carries the call_id. Looking for the nonce
  # alone therefore answers "not visible" for the exact payload shape most likely to
  # be parked, and the waiter then sits out its full 1800s budget on a message that
  # was never going to submit. So the live input box HOLDING a placeholder counts as
  # the same evidence: the box is where an unsubmitted payload sits, and after the
  # submit deadline with nothing in the transcript, that placeholder is ours.
  #
  # BOX-SCOPED, BOTH SHAPES. `[Pasted text` in the scrollback is a submitted turn's
  # echo and would incriminate a healthy delivery — and the nonce is no different.
  # A whole-screen nonce match looks safe — a per-call nonce cannot be a leftover —
  # and is beside the point: a SUBMITTED payload echoes its own nonce back into the
  # transcript above the box, so finding it anywhere on screen proves arrival, never
  # non-submission. Read through a scrolled viewport that echo is often the ONLY
  # thing on screen, and a hard exit 1 then asserts the message is sitting
  # unsubmitted while the callee is mid-turn on it (claude-plugins-r465.6). The box
  # is where "arrived but never submitted" lives, and a short payload renders its
  # nonce there verbatim, so nothing legitimate is lost.
  #
  # The read is also scroll-immune (cmux_read_live) and tailed to the live screen
  # rows, so the box this looks at is the current one.
  #
  # This function looks and reports. It never presses Enter: an extra Enter on a
  # payload that did submit is a double submit, and the waiter cannot tell the two
  # apart (references/error-recovery.md § Delivery). Recovery is the caller's call.
  #
  # BOX_EVIDENCE names which shape fired, so the diagnostic can say what was actually
  # seen rather than asserting a nonce is on screen when a placeholder is.
  # Returns 0 = visibly unsubmitted, 1 = not visible, 2 = could not look.
  BOX_EVIDENCE=""
  nonce_visible_in_input_box() {
    [[ -z "$CALL_ID" ]] && return 2
    [[ ${#READ_TARGET[@]} -eq 0 ]] && return 2
    local raw scr box rows
    raw=$(cmux_read_live "response wait" "${READ_TARGET[0]}" "${READ_TARGET[1]}") || return 2
    [[ -z "$raw" ]] && return 2
    # The window is the pane's measured height where that can be read, and the
    # 60-row constant where it cannot (repl-state.sh; the measurement is one bare
    # read, memoized per handle). This looks at the INPUT BOX, which is the bottom
    # row of the live screen, so a window that overshoots onto history can only find
    # a `❯` echo from a turn that already ended — and reading that as "the payload is
    # sitting unsubmitted" is a hard exit 1 on a delivery that landed.
    rows=$(cmux_screen_rows "response wait" "${READ_TARGET[0]}" "${READ_TARGET[1]}" || true)
    scr=$(repl_screen_tail "$raw" "$(repl_screen_tail_lines "$rows")")
    box=$(input_box_content "$scr")
    if [[ -n "$box" ]] && printf '%s' "$box" | grep -qF "$CALL_ID"; then
      BOX_EVIDENCE="call_id=$CALL_ID is sitting in the callee's input box"
      return 0
    fi
    if [[ -n "$box" ]] && printf '%s' "$box" | grep -qF '[Pasted text'; then
      BOX_EVIDENCE="the callee's input box is holding a collapsed paste placeholder ($box), which hides the nonce"
      return 0
    fi
    return 1
  }

  if [[ -n "$TRANSCRIPT_PATH" ]]; then
    T_ELAPSED=0
    T_SUBMITTED=false
    FELL_BACK=false
    # Set once the submit deadline passes with no confirmation, so the final
    # timeout message can say submit was never confirmed without asserting why.
    SUBMIT_UNCONFIRMED=false
    FILE_GRACE=10   # transcript appears ~instantly for a live session; else fall back
    # --- The when-to-read gate. -------------------------------------------
    # This loop's 2s tick is doing two different jobs, and only one of them needs
    # a tick at all. BEFORE submit is confirmed it is the fast-fail: the submit
    # deadline and the input-box check below are what tell "sitting unsubmitted in
    # the box" from "submitted, model working", and both are tick-accounted. AFTER
    # submit is confirmed there is nothing left to look for but the turn ending, and
    # re-deriving that from the transcript every 2s is 900 pointless reads across a
    # 30-minute work order.
    #
    # So the gate arms only once the transcript has confirmed the submit
    # ($T_SUBMITTED), which is exactly the state herdr mode gates in, with
    # `herdr agent wait`, for the same reason (see its own gate above). Everything
    # the unconfirmed path does keeps running unchanged on the 2s tick.
    #
    # A SLICE, NOT THE BUDGET. The gate's marker is read AFTER the transcript read,
    # so a Stop that lands in between is not in the gate's window and the gate
    # blocks for nothing — the slice is the ceiling on that latency, and the
    # transcript read at the top of the next iteration is what actually answers.
    # A single 600s blocking wait would have turned that miss into a 10-minute stall
    # with the answer already on disk.
    #
    # GATED ON THE CALLEE'S SESSION ID, never on its cwd or its surface. A hotline
    # callee runs in the caller's own cwd, and both of the weaker discriminators
    # were measured to fail there — see cmux_wait_session_turn_end in repl-state.sh
    # for the numbers. The screen-reading fallback below is untouched and is still
    # the only thing that works on a cmux predating the event stream.
    CMUX_GATE_SLICE="${HOTLINE_CMUX_TURN_WAIT_SLICE:-30}"
    # cmux_events_supported caches its probe, so this costs one `cmux events
    # --snapshot` per process however many ticks run.
    turn_gate_ready() {
      # The gate waits on claude's own Stop hook event; codex emits none.
      [[ "$CMUX_AGENT_KIND" != "codex" ]] || return 1
      $T_SUBMITTED || return 1
      [[ "$CMUX_GATE_SLICE" != "0" ]] || return 1
      [[ -n "$SESSION_ID" ]] || return 1
      cmux_events_supported || return 1
    }
    # Grace-window state. -1 = no preempting prompt seen yet; otherwise the tick at
    # which one first appeared, so the window is measured from it in the same
    # accounting as TIMEOUT. (claude-plugins-mrpi)
    PREEMPT_SEEN_AT=-1
    PREEMPT_TEXT=""
    while [[ $T_ELAPSED -lt $TIMEOUT ]]; do
      codex_refresh
      if [[ ! -f "$TRANSCRIPT_PATH" ]]; then
        # No transcript file yet — brief grace, then fall back to scraping
        # rather than hard-fail (guards against a mis-derived path).
        [[ $T_ELAPSED -ge $FILE_GRACE ]] && { FELL_BACK=true; break; }
        sleep "$POLL_SLEEP"; T_ELAPSED=$((T_ELAPSED + POLL_INTERVAL)); continue
      fi

      set +e
      T_OUT=$(bash "$TRANSCRIPT_EXTRACT" "$TRANSCRIPT_PATH" "$CALL_ID" "$STATUS_CLASSES_FILE" 2>/dev/null)
      T_RC=$?
      set -e
      case $T_RC in 0|13|14|15) ;; *) superseded_exit "$TRANSCRIPT_PATH" ;; esac
      case $T_RC in
        0)  # turn complete — T_OUT is {"session_id":..,"response":..}
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          cleanup_workspace_and_script force
          emit_response_json
          exit 0
          ;;
        13)  # checkpoint reached — reply ready, work order unfinished, session live.
          # Same delivery as exit 0 (response.json + done + stdout JSON, and T_OUT
          # already carries awaiting_review:true from the extractor) minus the
          # close: the caller replies into this same surface next.
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          cleanup_script_only
          emit_response_json
          exit 4
          ;;
        14)  # the callee ended its turn on a question. Same delivery and same kept
          # surface as 13: the answer goes back into this session.
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          cleanup_script_only
          emit_response_json
          exit 7
          ;;
        15)  # an undeclared STATUS word ended the turn: same delivery as 14
          printf '%s' "$T_OUT" > "$CALL_DIR/response.json"
          ysk_merge_response
          touch "$CALL_DIR/done"
          cleanup_script_only
          emit_response_json
          exit 9
          ;;
        10)                       # submitted, model working — be patient
          T_SUBMITTED=true
          # The extractor sees post-preempt evidence we are still the live order
          # (its STATUS names our nonce after the interjection), so any grace window
          # we had opened is void, not merely paused. (claude-plugins-mrpi)
          PREEMPT_SEEN_AT=-1
          PREEMPT_TEXT=""
          ;;
        12)                       # …but only while the receiver is still OURS.
          # A new human prompt arrived after our turn with nothing since naming our
          # call_id. That is EITHER a reassignment (our STATUS is never coming) or a
          # mid-course correction of our own order the callee has not answered yet —
          # and at this instant the two are indistinguishable, which is exactly what
          # made instant-bail wrong: the redirected callee reported WORK_COMPLETE to
          # nobody. So start a bounded window and keep polling; the callee resolves
          # it by naming our nonce again (→ RC 0/10/13), or the window closes and we
          # exit 3 with the prompt we saw. (claude-plugins-mrpi, claude-plugins-dvjo)
          PREEMPT_TEXT="$T_OUT"
          if [[ $PREEMPT_SEEN_AT -lt 0 ]]; then
            PREEMPT_SEEN_AT=$T_ELAPSED
            echo "hotline: a new prompt arrived in the callee's session after ours — it may be a redirect of this same work order, so waiting ${PREEMPT_GRACE}s for a STATUS naming call_id=$CALL_ID before giving up." >&2
          fi
          if [[ $((T_ELAPSED - PREEMPT_SEEN_AT)) -ge $PREEMPT_GRACE ]]; then
            preempt_exit
          fi
          ;;
        11)                       # nothing in the transcript carries the nonce yet
          if ! $T_SUBMITTED && [[ $T_ELAPSED -ge $SUBMIT_DEADLINE ]]; then
            # The deadline alone proves nothing (mo8m). Ask the input box, which
            # is the only thing that can actually tell the two cases apart.
            set +e
            nonce_visible_in_input_box
            BOX_RC=$?
            set -e
            if [[ $BOX_RC -eq 0 ]]; then
              # EVIDENCE: our payload is on the callee's screen — either the nonce
              # itself, or the collapsed placeholder holding it in the live input box
              # — and the transcript holds no record of it arriving: not a user
              # record, not a queued-command injection, not even an enqueue. So it is
              # sitting in the prompt box unsubmitted.
              {
                echo "Message is still sitting UNSUBMITTED in the callee's input box after ${SUBMIT_DEADLINE}s — ${BOX_EVIDENCE}, but nothing in the transcript carries call_id=$CALL_ID: no user record, no queued-command injection, no enqueue ($TRANSCRIPT_PATH)."
                echo "This is a transport failure, not a problem with your message content — escaping/quoting is almost never the cause."
                echo "Send Enter to the surface (cmux send-key --surface $SURFACE_HANDLE Enter) rather than re-sending the text, which would append to what is already in the box. Or re-dial via a fresh surface."
              } >&2
              touch "$CALL_DIR/done" 2>/dev/null || true
              cleanup_workspace_and_script
              exit 1
            fi
            # Not visible, or we could not look: a follow-up sent while the callee
            # was mid-turn is QUEUED, and if the enqueue record has not landed yet
            # this is indistinguishable from a slow submit. Do not assert a cause
            # and do not give up — stay patient until --timeout.
            if ! $SUBMIT_UNCONFIRMED; then
              SUBMIT_UNCONFIRMED=true
              if [[ $BOX_RC -eq 2 ]]; then
                echo "hotline: no submit confirmation within ${SUBMIT_DEADLINE}s and the callee's screen could not be read, so slow-vs-never-submitted is undecidable — still waiting (up to ${TIMEOUT}s)." >&2
              else
                echo "hotline: no submit confirmation within ${SUBMIT_DEADLINE}s, but the text is not in the callee's input box either — it may be queued behind the callee's current turn. Still waiting (up to ${TIMEOUT}s)." >&2
              fi
            fi
          fi
          ;;
        *)  FELL_BACK=true; break ;;   # extractor usage/read error → fall back
      esac
      # Block on the callee's turn ending rather than ticking, where that is
      # possible. Whether it settled or timed out is deliberately NOT branched on:
      # a timeout means "still working", which is what the next transcript read
      # confirms or refutes. This is a gate, not a verdict.
      GATE_SECONDS=0
      if turn_gate_ready; then
        GATE_AFTER=$(cmux_events_seq 2>/dev/null || true)
        if [[ -n "$GATE_AFTER" ]]; then
          GATE_START=$(date +%s)
          # The marker is set and cleared around the call rather than passed as a
          # prefix assignment: on a FUNCTION call that assignment persists past the
          # call in bash, and a stale seq inherited by the next tick's gate would
          # match a replayed frame and return instantly — a gate that silently
          # becomes the poll it replaced.
          HOTLINE_EVENTS_AFTER="$GATE_AFTER"
          cmux_wait_session_turn_end "$SESSION_ID" "$CMUX_GATE_SLICE" >/dev/null 2>&1 || true
          HOTLINE_EVENTS_AFTER=""
          GATE_SECONDS=$(( $(date +%s) - GATE_START ))
          [[ $GATE_SECONDS -lt 0 ]] && GATE_SECONDS=0
        fi
      fi
      sleep "$POLL_SLEEP"
      # The gate's real wall time is charged to the budget alongside the tick, the
      # same way herdr mode charges its own: a 30s block costing 2s of budget would
      # run a 1800s wait for hours.
      T_ELAPSED=$((T_ELAPSED + POLL_INTERVAL + GATE_SECONDS))
    done
    if ! $FELL_BACK; then
      # Budget gone with the grace window still open: the last thing we knew was a
      # preemption, so report THAT rather than a timeout the caller cannot act on.
      # (claude-plugins-mrpi)
      if [[ $PREEMPT_SEEN_AT -ge 0 ]]; then
        preempt_exit
      fi
      # Ran the full TIMEOUT in transcript mode while merely working → a genuine
      # timeout, not a reason to re-scrape. Report it and stop.
      if $SUBMIT_UNCONFIRMED; then
        # Never got submit confirmation, and the box check did not incriminate the
        # transport either. Report both live possibilities and how to settle it,
        # rather than picking one the script cannot observe (mo8m).
        {
          echo "Timed out after ${TIMEOUT}s in transcript mode with NO submit confirmation — nothing in the transcript ever carried call_id=$CALL_ID: no user record, no queued-command injection, no enqueue ($TRANSCRIPT_PATH)."
          echo "Could not confirm whether the message submitted: it may still be queued behind a long turn, or it may never have submitted. The script cannot tell these apart from timing alone."
          echo "To check: cmux read-screen ${READ_TARGET[*]} --scrollback --lines 80 (the --scrollback form is scroll-immune; the bare form returns whatever the pane is scrolled to) — if your text is sitting in the input box it never submitted; if the callee is mid-turn it was queued. Do NOT blindly re-dial; that risks double-queueing the same work."
          echo "To keep waiting instead, re-run this script on the same call_dir — that resumes with a fresh ${TIMEOUT}s budget and sends nothing."
        } > "$CALL_DIR/error.txt"
      else
        {
          echo "Timed out waiting for the callee to finish (transcript mode, ${TIMEOUT}s) — $TRANSCRIPT_PATH"
          echo "The callee may simply be slower than the budget. Re-run this script on the same call_dir to resume with a fresh ${TIMEOUT}s budget; it re-reads the transcript and sends nothing."
        } > "$CALL_DIR/error.txt"
      fi
      record_waiter_timeout "mode=transcript"
      touch "$CALL_DIR/done"
      cleanup_workspace_and_script
      cat "$CALL_DIR/error.txt" >&2
      exit 1
    fi
    # else: fall through to the screen-scrape backstop below.
  fi

  # === FALLBACK PATH: scrape the rendered cmux screen ========================
  while [[ $ELAPSED -lt $TIMEOUT ]]; do
    sleep "$POLL_SLEEP"
    ELAPSED=$((ELAPSED + POLL_INTERVAL))

    # Scroll-immune (repl-state.sh): a plain read-screen would hand back the user's
    # scrolled viewport, and this loop would never see the STATUS line that is
    # already sitting at the live tail.
    SCREEN=$(cmux_read_live "response wait" "${READ_TARGET[0]}" "${READ_TARGET[1]}" 9999 || true)
    [[ -z "$SCREEN" ]] && continue

    # Strip ANSI escape sequences and carriage returns. cmux returns
    # colorized terminal output, including colored STATUS lines, and raw
    # matching would miss those completion signals.
    CLEAN=$(echo "$SCREEN" | sed "s/${ESC}\[[0-9;]*[mGKHFJKsu]//g; s/${ESC}(B//g; s/\r//g")

    # Find the LATEST STATUS line anywhere in the screen. Robust against
    # trailing terminal chrome (shell prompts, the claude REPL's `│ > │` box
    # bottom, etc.). Receivers put their real STATUS at message tail — if a
    # response body quotes STATUS strings earlier, the real one still wins
    # because we always take the last occurrence.
    # Match any line that ENDS with `STATUS: <signal>` (allowing trailing
    # whitespace). The "latest such line wins" rule combined with the
    # end-of-line anchor handles every claude REPL rendering variant —
    # column-0, 2-space indent, `⏺ ` assistant marker, future UI tweaks —
    # without needing per-variant regex updates. Quoted STATUS strings
    # inside response prose almost never appear at end-of-line in
    # practice; if they do, "latest wins" still picks the receiver's real
    # terminal STATUS that comes after them.
    #
    # Trim everything before the matched STATUS for the comparison value.
    STATUS_RE="STATUS: ${HOTLINE_STATUS_WORD_ERE}${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
    LATEST_STATUS=$(echo "$CLEAN" | awk -v re="$STATUS_RE" '
      match($0, re) {
        s=substr($0, RSTART)
        sub(/[[:space:]]+$/, "", s)
      }
      END {print s}
    ')

    if [[ -z "$LATEST_STATUS" ]] || hotline_status_is_wip "$(awk '{print $2}' <<<"$LATEST_STATUS")"; then
      superseded_exit "" "$CLEAN"
      continue
    fi

    # A BLOCKED on screen yields to any terminal STATUS above it, as in transcript
    # mode, where a DONE followed by a BLOCKED is exit 0. Being the latest STATUS
    # is the only turn-end evidence this path has: the screen carries no
    # stop_reason, and the input box is drawn whether the callee is idle or busy.
    # So a BLOCKED the callee is about to work past (a tool call next, no STATUS
    # yet) can still resolve here. The gap is confined to calls with no transcript,
    # which is the only time this loop runs.
    LATEST_WORD=$(awk '{print $2}' <<<"$LATEST_STATUS")
    LATEST_CLASS=$(hotline_status_class "$LATEST_WORD" "$STATUS_CLASSES_FILE")
    # An unknown ending yields the same way.
    if [[ "$LATEST_CLASS" == blocked || "$LATEST_CLASS" == unknown ]]; then
      LATEST_TERMINAL=$(echo "$CLEAN" | awk -v re="STATUS: (${SC_TERM_WORDS})${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}" '
        match($0, re) {
          s=substr($0, RSTART)
          sub(/[[:space:]]+$/, "", s)
        }
        END {print s}
      ')
      if [[ -n "$LATEST_TERMINAL" ]]; then
        LATEST_STATUS=$LATEST_TERMINAL
        LATEST_WORD=$(awk '{print $2}' <<<"$LATEST_STATUS")
        LATEST_CLASS=$(hotline_status_class "$LATEST_WORD" "$STATUS_CLASSES_FILE")
      fi
    fi

    # An unknown word ends the wait (exit 9) only on a line ending in our call_id,
    # as the transcript path's exit 15 does; with no nonce a bare line may be prose.
    if [[ "$LATEST_CLASS" != unknown || -n "$STATUS_TEXT_AWK" ]]; then
      # Strip terminal chrome before extracting the response. Aggressive
      # prefix match strips lines starting with claude's box-drawing
      # characters (the REPL renders its idle prompt as a multi-line box
      # where the middle line `│ > │` carries text; a stricter "pure chrome
      # only" regex leaves that line in the response).
      #
      # Lines we strip:
      #   - the `bash /tmp/hotline-launch-*` command echoed at the prompt
      #   - lines starting with claude's banner / box-drawing characters
      #   - claude's "ℹ ..." info lines (update available / tip banners)
      #   - the bare REPL prompt `> ` on its own line (markdown blockquotes
      #     starting with `> text` survive)
      #
      # Walk lines, reset buffer on every WORK_IN_PROGRESS, save buffer on
      # every terminal STATUS, emit the LAST saved buffer — matches the
      # LATEST_STATUS we chose for detection.
      WIP_RE="STATUS: WORK_IN_PROGRESS${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
      # BLOCKED ends a body only when it won detection; when a terminal won, a
      # BLOCKED line is just a sentinel to drop.
      BLK_RE="STATUS: (${SC_BLK_WORDS})${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
      if [[ "$LATEST_CLASS" == unknown ]]; then
        TERM_RE="STATUS: (${SC_TERM_WORDS}|${LATEST_WORD})${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
      elif [[ "$LATEST_CLASS" == blocked ]]; then
        TERM_RE="STATUS: (${SC_TERM_WORDS}|${SC_BLK_WORDS})${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
      else
        TERM_RE="STATUS: (${SC_TERM_WORDS})${STATUS_TEXT_AWK}${STATUS_TAIL_AWK}"
      fi
      RESPONSE=$(echo "$CLEAN" \
        | grep -v "^bash /tmp/hotline-launch" \
        | grep -vE "^[╭│╰─└┌┘┐ℹ]" \
        | grep -vE "^>[[:space:]]*$" \
        | awk -v wip="$WIP_RE" -v term="$TERM_RE" -v blk="$BLK_RE" '
            $0 ~ wip  {buf=""; next}
            $0 ~ term {result=buf; buf=""; next}
            $0 ~ blk  {next}
            {buf = buf $0 ORS}
            END {printf "%s", result}
          ')

      # Same additive status/detail keys as transcript-extract.sh: a non-built-in
      # word names itself, and the resolving line's free text is its detail.
      SC_DETAIL=""
      [[ -z "$STATUS_TEXT_AWK" ]] || SC_DETAIL=$(hotline_status_detail "$LATEST_STATUS")
      SC_EXTRA=$(hotline_status_payload_extra "$LATEST_WORD" "$SC_DETAIL")
      # Scrape path mirrors the transcript path's AWAITING_REVIEW contract, or a
      # callee that checkpoints would hang here exactly as it used to: the status
      # matched neither the WIP `continue` nor the terminal branch, so the loop ran
      # to timeout with the report on screen. (claude-plugins-n4vy)
      if [[ "$LATEST_CLASS" == awaiting_review ]]; then
        jq -n --arg sid "$SESSION_ID" --arg resp "$RESPONSE" --argjson x "$SC_EXTRA" \
          '{session_id: $sid, response: $resp, awaiting_review: true} + $x' > "$CALL_DIR/response.json"
        ysk_merge_response
        touch "$CALL_DIR/done"
        cleanup_script_only
        emit_response_json
        exit 4
      fi
      # BLOCKED is LATEST_STATUS here only when it is the last STATUS on screen and
      # no terminal precedes it — the transcript path's rule, minus its end_turn check.
      if [[ "$LATEST_CLASS" == blocked ]]; then
        jq -n --arg sid "$SESSION_ID" --arg resp "$RESPONSE" --argjson x "$SC_EXTRA" \
          '{session_id: $sid, response: $resp, blocked: true} + $x' > "$CALL_DIR/response.json"
        ysk_merge_response
        touch "$CALL_DIR/done"
        cleanup_script_only
        emit_response_json
        exit 7
      fi
      if [[ "$LATEST_CLASS" == unknown ]]; then
        jq -n --arg sid "$SESSION_ID" --arg resp "$RESPONSE" --argjson x "$SC_EXTRA" \
          '{session_id: $sid, response: $resp, class: "unknown"} + $x' > "$CALL_DIR/response.json"
        ysk_merge_response
        touch "$CALL_DIR/done"
        cleanup_script_only
        emit_response_json
        exit 9
      fi

      jq -n --arg sid "$SESSION_ID" --arg resp "$RESPONSE" --argjson x "$SC_EXTRA" \
        '{session_id: $sid, response: $resp} + $x' > "$CALL_DIR/response.json"
      ysk_merge_response
      touch "$CALL_DIR/done"
      cleanup_workspace_and_script force

      emit_response_json
      exit 0
    fi
  done

  # Timeout: write error.txt and done so a caller who does not want to wait again
  # sees the failure without re-polling — plus the marker that lets one who does
  # re-run this script for a fresh budget instead (claude-plugins-tyaj).
  {
    echo "Timed out waiting for STATUS in cmux ${WS_REF} (${TIMEOUT}s)"
    echo "Re-run this script on the same call_dir to resume with a fresh ${TIMEOUT}s budget; it re-reads the screen and sends nothing."
  } > "$CALL_DIR/error.txt"
  record_waiter_timeout "mode=scrape"
  touch "$CALL_DIR/done"
  cleanup_workspace_and_script
  cat "$CALL_DIR/error.txt" >&2
  exit 1
fi

# Headless mode — original file-watch behavior. This path needs no
# WAITER_TIMEOUT_MARKER: it writes neither done nor error.txt when it gives up, so
# a re-invocation already gets a fresh budget. Only `done` written by
# headless-call-async.sh's own poller — a real remote outcome — is terminal here.
ELAPSED=0
while [[ ! -f "$CALL_DIR/done" ]]; do
  if [[ $ELAPSED -ge $TIMEOUT ]]; then
    echo "Timed out waiting for response (${TIMEOUT}s) — re-run on the same call_dir to keep waiting with a fresh budget." >&2
    exit 1
  fi
  sleep "$POLL_SLEEP"
  ELAPSED=$((ELAPSED + POLL_INTERVAL))
done

if [[ -f "$CALL_DIR/error.txt" ]]; then
  cat "$CALL_DIR/error.txt" >&2
  exit 1
fi

if [[ ! -f "$CALL_DIR/response.json" ]]; then
  echo "Done but no response.json found" >&2
  exit 1
fi

# headless-call-async.sh classifies the final STATUS into these markers; map them
# to the codes every other transport uses (claude-plugins-x5zb). The session is
# resumable either way, so "left live" is a follow-up dial with --resume.
emit_response_json
jq -e '.blocked == true' "$CALL_DIR/response.json" >/dev/null 2>&1 && exit 7
jq -e '.class == "unknown"' "$CALL_DIR/response.json" >/dev/null 2>&1 && exit 9
jq -e '.awaiting_review == true' "$CALL_DIR/response.json" >/dev/null 2>&1 && exit 4
exit 0
