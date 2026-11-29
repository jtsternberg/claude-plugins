#!/usr/bin/env bash
# =============================================================================
# listen.sh — post a Slack update and wait, without model tokens, for a human
# to reply in its thread
#
# Usage:
#   listen.sh --check --to <role> [--channel <id>]
#   listen.sh post    --to <role> [--channel <id>] [--thread-ts <ts>] [--dry-run]
#                     [--no-session-link]
#                     [--listen [listen options]]
#                     [text | --text <s> | --text-file <path> | stdin]
#   listen.sh listen  --to <role> [--channel <id>] <ts | permalink>
#                     [--since <ts>] [--timeout 8h] [--interval 20] [--dry-run]
#   listen.sh stop    --to <role> [--channel <id>]
#
# post    chat.postMessage; prints channel=, ts= and permalink= lines. With
#         --listen it then listens on that ts in the same process — no gap.
#         From a Claude Code session with Remote Control on
#         ($CLAUDE_CODE_BRIDGE_SESSION_ID set) the text ends with a
#         "<https://claude.ai/code/…|Open Claude session>" line, unless it
#         already links that session or --no-session-link is passed.
# listen  Adds :ear: to the message, polls its thread every --interval seconds,
#         and as soon as a human reply lands: adds :eyes: to each new reply,
#         removes the :ear:, and exits 0 printing the replies.
#         Exits 3 on --timeout, 4 when stopped (signal, `stop`, or a newer
#         listener for the same role + channel). Every exit except SIGKILL
#         removes the :ear:; the next listen or stop for that role + channel
#         clears an ear a killed listener left behind, and retries one whose
#         removal failed until it succeeds.
# stop    Stops the role + channel's listener and removes its :ear:.
# --check auth.test: identity, granted scopes vs. required, channel access.
#
# Human reply: a thread message newer than the baseline that has a user, no
# bot_id, no subtype other than thread_broadcast/file_share, was not posted by
# this script, and has not already been marked seen (:eyes:) by it. The
# default baseline is the newest reply this script already delivered (per its
# journal), or the parent when none was — never the agent's own ack, so a reply
# that landed between delivery and the ack, or between `post` and `listen`,
# still counts. --since <ts> overrides.
#
# Auth: --to <role> reads SLACK_LISTEN_TOKEN_<ROLE> (a bot xoxb- or user xoxp-
# token) or a 1Password ref in SLACK_LISTEN_TOKEN_OP_REF_<ROLE> via `op read`
# (`--account` from SLACK_LISTEN_TOKEN_OP_ACCOUNT_<ROLE> when set),
# and the default channel from SLACK_LISTEN_CHANNEL_<ROLE>. ROLE is the --to
# name uppercased with - . and space mapped to _. There is no unsuffixed
# default: the role also keys the one-listener-at-a-time state. The token is
# handed to curl on stdin (--config -) so it never appears in argv / `ps`.
# Scopes: chat:write, reactions:write, channels:history (groups:history for a
# private channel).
#
# State: $SLACK_LISTEN_STATE_DIR, default ${XDG_STATE_HOME:-~/.local/state}/slack-listen.
#
# Deps: curl, jq, and flock or perl. (op only if a *_OP_REF_* var is used.)
# =============================================================================
set -euo pipefail

API="https://slack.com/api"
REQUIRED_SCOPES="chat:write reactions:write channels:history"
DEFAULT_TIMEOUT="8h"
# conversations.replies is Tier 3 (~50 calls/min per workspace for an internal
# app), so 20s leaves room for several listeners plus the agent's own reads.
DEFAULT_INTERVAL=20
# Slack's documented maximum for a message's `text` field.
MAX_TEXT=40000
# Consecutive network/5xx failures a listener rides out before giving up.
MAX_TRANSIENT=5
EAR="ear"
SEEN="eyes"

CMD=""
ROLE=""
CHANNEL=""
THREAD_TS=""
TEXT=""
TEXT_SET=0
TEXT_FILE=""
SINCE=""
TIMEOUT_ARG="$DEFAULT_TIMEOUT"
INTERVAL="$DEFAULT_INTERVAL"
DRY_RUN=0
LISTEN_AFTER=0
SESSION_LINK=1
POSITIONAL=""
POSITIONAL_N=0

TOKEN=""
TOKEN_SOURCE=""
SUFFIX=""
TMPDIR_SELF=""
SLEEP_PID=""
EAR_ADDED=0
OWN_PIDFILE=0

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

# shellcheck source=../../../scripts/op-read.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/op-read.sh"
# shellcheck source=../../../scripts/session-link.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../../scripts/session-link.sh"

usage() { awk 'NR>2 && /^# =+$/{exit} NR>2{sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"; }

# ---- argument parsing -------------------------------------------------------

while [[ $# -gt 0 ]]; do
	case "$1" in
		--check)       CMD="check"; shift;;
		--to)          ROLE="${2:-}"; [[ -n "$ROLE" ]] || die "--to needs a role name"; shift 2;;
		--channel)     CHANNEL="${2:-}"; [[ -n "$CHANNEL" ]] || die "--channel needs a channel id"; shift 2;;
		--thread-ts)   THREAD_TS="${2:-}"; [[ -n "$THREAD_TS" ]] || die "--thread-ts needs a timestamp"; shift 2;;
		--text)        TEXT="${2:-}"; TEXT_SET=1; shift 2;;
		--text-file)   TEXT_FILE="${2:-}"; [[ -n "$TEXT_FILE" ]] || die "--text-file needs a path"; shift 2;;
		--since)       SINCE="${2:-}"; [[ -n "$SINCE" ]] || die "--since needs a timestamp"; shift 2;;
		--timeout)     TIMEOUT_ARG="${2:-}"; [[ -n "$TIMEOUT_ARG" ]] || die "--timeout needs a duration"; shift 2;;
		--interval)    INTERVAL="${2:-}"; [[ -n "$INTERVAL" ]] || die "--interval needs seconds"; shift 2;;
		--dry-run)     DRY_RUN=1; shift;;
		--listen)      LISTEN_AFTER=1; shift;;
		--no-session-link) SESSION_LINK=0; shift;;
		-h|--help)     usage; exit 0;;
		-)             POSITIONAL="$(cat)"; POSITIONAL_N=$((POSITIONAL_N + 1)); shift;;
		-*)            die "Unknown option: $1";;
		*)
			if [[ -z "$CMD" ]]; then
				CMD="$1"
			else
				POSITIONAL="$1"; POSITIONAL_N=$((POSITIONAL_N + 1))
			fi
			shift;;
	esac
done

case "$CMD" in
	check|post|listen|stop) ;;
	"") usage >&2; exit 1;;
	*) die "Unknown subcommand: $CMD (try: post | listen | stop | --check)";;
esac
[[ $POSITIONAL_N -le 1 ]] || die "Too many arguments. Quote the message text, or pass it with --text-file or stdin."

command -v curl >/dev/null 2>&1 || die "curl is required but not installed."
command -v jq   >/dev/null 2>&1 || die "jq is required but not installed."

# ---- configuration ----------------------------------------------------------

[[ -n "$ROLE" ]] || die "--to <role> is required: it picks SLACK_LISTEN_TOKEN_<ROLE> and SLACK_LISTEN_CHANNEL_<ROLE>, and keys the one-listener-per-role state."
SUFFIX="$(printf '%s' "$ROLE" | tr '[:lower:]' '[:upper:]' | tr -- '-. ' '___')"
[[ "$SUFFIX" =~ ^[A-Z0-9_]+$ ]] || die "--to name must be alphanumeric (plus - . _): got '$ROLE'"
TOKEN_VAR="SLACK_LISTEN_TOKEN_$SUFFIX"
REF_VAR="SLACK_LISTEN_TOKEN_OP_REF_$SUFFIX"
ACCOUNT_VAR="SLACK_LISTEN_TOKEN_OP_ACCOUNT_$SUFFIX"
CHANNEL_VAR="SLACK_LISTEN_CHANNEL_$SUFFIX"

# Once per process: `post --listen` reaches this from both subcommands, and
# each `op read` can mean another 1Password approval prompt or timeout.
resolve_token() {
	[[ -n "$TOKEN" ]] && return 0
	if [[ -n "${!REF_VAR:-}" ]]; then
		TOKEN="$(slack_op_read "$REF_VAR" "$ACCOUNT_VAR" token)" || exit 1
		TOKEN_SOURCE="$(slack_op_source "$REF_VAR" "$ACCOUNT_VAR")"
	elif [[ -n "${!TOKEN_VAR:-}" ]]; then
		TOKEN="${!TOKEN_VAR}"
		TOKEN_SOURCE="$TOKEN_VAR"
	else
		die "No token for --to $ROLE. Set $TOKEN_VAR=xoxb-… (or $REF_VAR to a 1Password op:// ref). See the plugin README for the app, scopes and install."
	fi
	# The token is spliced into a curl config line; anything outside Slack's
	# token alphabet could break out of the quoted value.
	[[ "$TOKEN" =~ ^xox[a-z]-[A-Za-z0-9-]+$ ]] || die "$TOKEN_SOURCE does not look like a Slack token (expected xoxb-… or xoxp-…)."
}

valid_ts() { [[ "$1" =~ ^[0-9]+\.[0-9]+$ ]]; }

# A permalink carries channel + ts: …/archives/C123/p1763502924627409
parse_target() {
	local input="$1" chan p
	if [[ "$input" == http* ]]; then
		chan="$(sed -nE 's#.*/archives/([A-Z0-9]+)/.*#\1#p' <<<"$input")"
		p="$(sed -nE 's#.*/archives/[A-Z0-9]+/p([0-9]{7,}).*#\1#p' <<<"$input")"
		[[ -n "$chan" && -n "$p" ]] || die "Could not read a channel and message from: $input"
		if [[ -n "$CHANNEL" && "$CHANNEL" != "$chan" ]]; then
			die "--channel $CHANNEL disagrees with the permalink's channel $chan."
		fi
		CHANNEL="$chan"
		TARGET_TS="${p:0:${#p}-6}.${p: -6}"
	else
		TARGET_TS="$input"
	fi
	valid_ts "$TARGET_TS" || die "Message ts must look like 1763502924.627409: got '$TARGET_TS'"
}

resolve_channel() {
	if [[ -z "$CHANNEL" ]]; then
		CHANNEL="${!CHANNEL_VAR:-}"
		[[ -n "$CHANNEL" ]] || die "No channel for --to $ROLE. Pass --channel <id> or set $CHANNEL_VAR=C…."
	fi
	[[ "$CHANNEL" =~ ^[CGD][A-Z0-9]{2,}$ ]] || die "Channel must be a Slack channel id like C0C2LT0KJJZ: got '$CHANNEL'"
}

STATE_DIR="${SLACK_LISTEN_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/slack-listen}"
state_init() {
	mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" || die "Cannot create state dir $STATE_DIR"
	KEY="$SUFFIX.$CHANNEL"
	PIDFILE="$STATE_DIR/$KEY.pid"
	POSTED="$STATE_DIR/$KEY.posted"
	SEEN_LOG="$STATE_DIR/$KEY.seen"
	# ts of ears whose removal failed; kept until a later stop/listen succeeds.
	STALE="$STATE_DIR/$KEY.stale"
}

TMPDIR_SELF="$(mktemp -d)"
chmod 700 "$TMPDIR_SELF"
RESP="$TMPDIR_SELF/resp.json"
HDRS="$TMPDIR_SELF/headers"
trap 'rm -rf "$TMPDIR_SELF"' EXIT

# ---- Slack Web API ----------------------------------------------------------

# slack_call <method> [--json <file>] [key=value ...]
# Body lands in $RESP, headers in $HDRS, status in $HTTP_CODE. Returns non-zero
# only when curl itself failed (no HTTP answer at all).
HTTP_CODE=""
slack_call() {
	local method="$1" json="" kv
	shift
	if [[ "${1:-}" == "--json" ]]; then json="$2"; shift 2; fi
	: > "$RESP"; : > "$HDRS"
	HTTP_CODE="$(
		{
			printf 'url = "%s/%s"\n' "$API" "$method"
			printf 'header = "Authorization: Bearer %s"\n' "$TOKEN"
			if [[ -n "$json" ]]; then
				printf 'header = "Content-type: application/json; charset=utf-8"\n'
				printf 'data-binary = "@%s"\n' "$json"
			else
				for kv in "$@"; do printf 'data-urlencode = "%s"\n' "$kv"; done
			fi
			printf 'output = "%s"\n' "$RESP"
			printf 'dump-header = "%s"\n' "$HDRS"
			printf 'write-out = "%%{http_code}"\n'
			# Bounded so a signal waiting on this foreground call is honoured
			# well inside stop_listener's grace period.
			printf 'max-time = 20\n'
			printf 'silent\n'
			printf 'show-error\n'
		} | curl --config -
	)" || return 1
}

# api_error — "" when $RESP is ok:true, otherwise Slack's error string.
api_error() {
	if [[ "$HTTP_CODE" == "429" ]]; then printf 'ratelimited'; return; fi
	jq -r 'if .ok == true then "" else (.error // "unknown_error") end' "$RESP" 2>/dev/null \
		|| printf 'unparseable_response(HTTP %s)' "$HTTP_CODE"
}

header_value() { # name — case-insensitive, CR stripped
	awk -v want="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" '
		{ sub(/\r$/, ""); i = index($0, ":"); if (i == 0) next
		  k = tolower(substr($0, 1, i - 1)); if (k == want) { v = substr($0, i + 1); sub(/^[ \t]+/, "", v); val = v } }
		END { printf "%s", val }' "$HDRS"
}

# hint_for <error> — what to do about it; empty when there is nothing better
# than Slack's own string.
hint_for() {
	case "$1" in
		not_authed|invalid_auth|token_revoked|token_expired|account_inactive)
			printf '%s' "The token in $TOKEN_SOURCE is invalid or revoked. Reinstall the app (OAuth & Permissions) and store the new token.";;
		missing_scope)
			printf '%s' "The token lacks the scope Slack names in 'needed'. Add it under OAuth & Permissions, click Reinstall, and store the re-issued token. Run --check to see every missing scope.";;
		not_in_channel)
			printf '%s' "The token's owner is not a member of $CHANNEL. Invite the app to the channel: /invite @${SELF_NAME:-<app name>} in it.";;
		channel_not_found)
			printf '%s' "$CHANNEL is not visible to this token — wrong id, or a private channel the app has not been invited to (/invite @${SELF_NAME:-<app name>}).";;
		thread_not_found|message_not_found)
			printf '%s' "No message with that ts in $CHANNEL. Pass the PARENT message's ts (the one post printed).";;
		is_archived|channel_is_archived)
			printf '%s' "$CHANNEL is archived. Unarchive it or use another channel.";;
		restricted_action|restricted_action_read_only_channel|restricted_action_thread_only_channel)
			printf '%s' "A workspace or channel setting forbids this. Do not retry; ask a workspace admin.";;
		msg_too_long)
			printf '%s' "Post a summary plus a link instead.";;
		ratelimited)
			printf '%s' "Slack is rate limiting this token. Raise --interval.";;
	esac
}

die_api() { # method error
	local hint needed
	needed="$(jq -r '.needed // empty' "$RESP" 2>/dev/null || true)"
	# The invite hint names the bot; post has not called auth.test yet.
	if [[ -z "${SELF_NAME:-}" && ( "$2" == not_in_channel || "$2" == channel_not_found ) ]]; then
		if slack_call auth.test && [[ -z "$(api_error)" ]]; then SELF_NAME="$(jq -r '.user // ""' "$RESP")"; fi
	fi
	hint="$(hint_for "$2")"
	printf 'Error: Slack API %s failed: %s%s\n' "$1" "$2" "${needed:+ (needed: $needed)}" >&2
	[[ -n "$hint" ]] && printf '%s\n' "$hint" >&2
	exit 1
}

# reaction <add|remove> <ts> [name] — returns 0 on success or the benign no-op
# answer.
reaction() {
	local verb="$1" ts="$2" name="${3:-$EAR}" err
	slack_call "reactions.$verb" "channel=$CHANNEL" "timestamp=$ts" "name=$name" || { REACTION_ERR="network error"; return 1; }
	err="$(api_error)"
	case "$err" in
		""|already_reacted|no_reaction) return 0;;
	esac
	REACTION_ERR="$err"
	return 1
}

# auth.test fills SELF_USER / SELF_BOT / TEAM_URL / TEAM
auth_test() {
	slack_call auth.test || die "curl failed to reach Slack (network error)."
	local err; err="$(api_error)"
	[[ -z "$err" ]] || die_api auth.test "$err"
	SELF_USER="$(jq -r '.user_id // ""' "$RESP")"
	SELF_NAME="$(jq -r '.user // ""' "$RESP")"
	SELF_BOT="$(jq -r '.bot_id // ""' "$RESP")"
	TEAM_URL="$(jq -r '.url // ""' "$RESP")"
	TEAM="$(jq -r '.team // ""' "$RESP")"
}

permalink() { # ts — built from auth.test's workspace url; no extra scope needed
	local ts="$1"
	[[ -n "${TEAM_URL:-}" ]] || return 0
	printf '%sarchives/%s/p%s' "${TEAM_URL%/}/" "$CHANNEL" "${ts/./}"
}

fmt_ts() {
	local epoch="${1%%.*}"
	date -r "$epoch" +'%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$epoch" +'%Y-%m-%d %H:%M'
}

# ---- listener bookkeeping ---------------------------------------------------

# A pid file outlives its process, so a live pid only names our listener once
# its command line says so — otherwise a recycled pid gets signalled.
is_our_listener() {
	local pid="$1" cmdline
	[[ "$pid" =~ ^[0-9]+$ && "$pid" != "$$" ]] || return 1
	kill -0 "$pid" 2>/dev/null || return 1
	cmdline="$(ps -p "$pid" -o command= 2>/dev/null || true)"
	[[ "$cmdline" == *listen.sh*listen* ]]
}

# Reading the pid file, stopping the old listener and writing the new pid are
# one step under this lock; otherwise two simultaneous starts both find no
# listener and both run, with only one recorded. flock(2) is released by the
# kernel when its holder dies, so a killed listener cannot leave it stuck the
# way a mkdir lock would. macOS has no flock(1), hence the perl fallback.
LOCK_HELD=0
take_lock() { # [nonblock]
	local mode="${1:-block}"
	exec 9>>"$STATE_DIR/$KEY.lock" || return 1
	if command -v flock >/dev/null 2>&1; then
		if [[ "$mode" == nonblock ]]; then flock -n 9; else flock -w 60 9; fi
	elif command -v perl >/dev/null 2>&1; then
		perl -MFcntl=:flock -e '
			open(my $fh, ">>&=", 9) or exit 3;
			if ($ARGV[0] eq "nonblock") { flock($fh, LOCK_EX | LOCK_NB) or exit 1; exit 0 }
			$SIG{ALRM} = sub { exit 1 }; alarm 60;
			flock($fh, LOCK_EX) or exit 1;' "$mode"
	else
		exec 9>&-
		die "Needs flock or perl to serialize listeners for a role + channel; neither is installed."
	fi || { exec 9>&-; return 1; }
	LOCK_HELD=1
}
release_lock() {
	[[ $LOCK_HELD -eq 1 ]] || return 0
	exec 9>&-
	LOCK_HELD=0
}
lock_or_die() {
	take_lock || die "Another listen or stop for --to $ROLE in $CHANNEL held the lock for 60s; try again."
}

# stop_listener <reason> — stop the role+channel's listener, or clean up after
# one that died without running its trap, then retry any ear whose removal
# failed earlier. Sets STOPPED to a one-line summary.
STOPPED=""
stop_listener() {
	STOPPED=""
	stop_recorded_listener "$1"
	retry_stale_ears
}

remember_stale_ear() { printf '%s\n' "$1" >> "$STALE"; }

retry_stale_ears() {
	[[ -s "$STALE" ]] || return 0
	local ts keep="$TMPDIR_SELF/stale" cleared=""
	: > "$keep"
	while IFS= read -r ts; do
		valid_ts "$ts" || continue
		if reaction remove "$ts"; then
			cleared="$cleared $ts"
		else
			printf '%s\n' "$ts" >> "$keep"
			printf 'Warning: still could not remove the :%s: left on %s: %s — the next listen or stop retries it.\n' "$EAR" "$ts" "$REACTION_ERR" >&2
		fi
	done < <(sort -u "$STALE")
	if [[ -s "$keep" ]]; then mv "$keep" "$STALE"; else rm -f "$STALE"; fi
	[[ -n "$cleared" ]] && STOPPED="${STOPPED:+$STOPPED }Cleared the :$EAR: left on${cleared}."
	return 0
}

stop_recorded_listener() {
	local reason="$1" pid="" old_ts="" waited=0
	[[ -f "$PIDFILE" ]] || return 0
	read -r pid old_ts < "$PIDFILE" || true
	if is_our_listener "$pid"; then
		printf '%s\n' "$reason" > "$STATE_DIR/$KEY.stop-reason.$pid"
		kill -TERM "$pid" 2>/dev/null || true
		while kill -0 "$pid" 2>/dev/null; do
			[[ $waited -lt 250 ]] || die "The listener on $old_ts (pid $pid) did not exit within 25s of SIGTERM; its :ear: is still up. Kill it, then run stop again."
			sleep 0.1; waited=$((waited + 1))
		done
		rm -f "$STATE_DIR/$KEY.stop-reason.$pid"
		STOPPED="Stopped the listener on $old_ts (pid $pid)."
		# Its own trap removed the ear and the pid file. If the pid file is
		# still there the trap did not finish, so fall through and clean up.
		[[ -f "$PIDFILE" ]] || return 0
	fi
	# Dead listener (SIGKILL, crash, reboot): its trap never ran. A failed
	# removal goes to the stale record that retry_stale_ears works through.
	if valid_ts "${old_ts:-}"; then
		if reaction remove "$old_ts"; then
			STOPPED="${STOPPED:-Cleared the :ear: a dead listener left on $old_ts.}"
		else
			remember_stale_ear "$old_ts"
		fi
	fi
	rm -f "$PIDFILE"
}

listener_cleanup() {
	local rc=$?
	trap - INT TERM HUP
	[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null
	if [[ $EAR_ADDED -eq 1 ]]; then
		if ! reaction remove "$TARGET_TS"; then
			remember_stale_ear "$TARGET_TS"
			printf 'Warning: could not remove :%s: from %s: %s — the next listen or stop retries it.\n' "$EAR" "$TARGET_TS" "$REACTION_ERR" >&2
		fi
	fi
	# Lock busy means a takeover is mid-flight: it waits for this process to
	# exit and then clears the record itself, so skip rather than race it.
	if [[ $OWN_PIDFILE -eq 1 && -f "$PIDFILE" ]] && { [[ $LOCK_HELD -eq 1 ]] || take_lock nonblock; }; then
		local pid="" rest=""
		read -r pid rest < "$PIDFILE" || true
		[[ "$pid" == "$$" ]] && rm -f "$PIDFILE"
		release_lock
	fi
	rm -rf "$TMPDIR_SELF"
	exit "$rc"
}

on_signal() {
	local reason_file="$STATE_DIR/$KEY.stop-reason.$$"
	trap - INT TERM HUP
	if [[ -f "$reason_file" ]]; then
		printf 'Stopped listening on %s: %s\n' "$TARGET_TS" "$(cat "$reason_file")"
	else
		printf 'Stopped listening on %s: received SIG%s.\n' "$TARGET_TS" "$1"
	fi
	exit 4
}

# ---- thread reading ---------------------------------------------------------

# fetch_thread [oldest] — every message of the thread into $THREAD (a JSON
# array), following cursors. Returns 1 on network failure, 2 on an API error
# (left in FETCH_ERR).
THREAD="$TMPDIR_SELF/thread.json"
fetch_thread() {
	local oldest="${1:-}" cursor="" pages="$TMPDIR_SELF/pages" err
	: > "$pages"
	while :; do
		local args=("channel=$CHANNEL" "ts=$TARGET_TS" "limit=200")
		[[ -n "$oldest" ]] && args+=("oldest=$oldest")
		[[ -n "$cursor" ]] && args+=("cursor=$cursor")
		slack_call conversations.replies "${args[@]}" || return 1
		[[ "$HTTP_CODE" =~ ^5 ]] && return 1
		err="$(api_error)"
		if [[ -n "$err" ]]; then FETCH_ERR="$err"; return 2; fi
		jq -c '.messages // []' "$RESP" >> "$pages"
		cursor="$(jq -r '.response_metadata.next_cursor // ""' "$RESP")"
		[[ -n "$cursor" ]] || break
	done
	jq -s 'add // []' "$pages" > "$THREAD"
}

# Slack ts strings are 10-digit seconds + 6-digit micros, so string order is
# time order — and jq's numbers are doubles that cannot hold all 16 digits.
JQ_HUMAN='
	def own: . as $m | ($posted | split("\n") | any(. == $m.ts));
	def seen: . as $m | ($seenlog | split("\n") | any(. == $m.ts))
		or (.reactions // [] | any(.name == $seen_name and any((.users // [])[]; . == $self_user)));
	def human: .ts != $parent
		and .bot_id == null
		and .user != null
		and ((.subtype // "") as $s | $s == "" or $s == "thread_broadcast" or $s == "file_share")
		and (if $self_bot != "" then .user != $self_user else true end)
		and (own | not)
		and (seen | not);
'

# Only a delivery advances the baseline. An ack is newer than any reply the
# human sent while the agent was composing it, so basing on the agent's own
# posts would skip those replies for good. Deliveries come from the journal
# alone: with a user token the human's own hand-added :eyes: looks exactly like
# ours, so the reaction only guards against re-delivery and never moves this.
auto_baseline() {
	jq -r --arg parent "$TARGET_TS" --rawfile seenlog "$SEEN_LOG" \
		'($seenlog | split("\n")) as $j | [ .[] | .ts as $t | select($t != $parent and ($j | any(. == $t))) | .ts ] + [$parent] | max' "$THREAD"
}

new_replies() { # baseline → JSON array of human replies newer than it
	jq -c --arg parent "$TARGET_TS" --rawfile posted "$POSTED" --rawfile seenlog "$SEEN_LOG" --arg seen_name "$SEEN" \
		--arg self_user "$SELF_USER" --arg self_bot "$SELF_BOT" --arg base "$1" \
		"$JQ_HUMAN"' [ .[] | select(human and .ts > $base) ] | sort_by(.ts)' "$THREAD"
}

# ---- duration ---------------------------------------------------------------

to_seconds() { # 90 | 90s | 30m | 8h | 1d
	local v="$1" n unit
	[[ "$v" =~ ^([0-9]+)([smhd]?)$ ]] || return 1
	n="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[2]}"
	case "$unit" in
		""|s) printf '%s' "$n";;
		m) printf '%s' $((n * 60));;
		h) printf '%s' $((n * 3600));;
		d) printf '%s' $((n * 86400));;
	esac
}

# ---- subcommands ------------------------------------------------------------

cmd_check() {
	printf 'deps:     curl OK, jq OK\n'
	resolve_token
	printf 'token:    %s (%s)\n' "$TOKEN_SOURCE" "$( [[ "$TOKEN" == xoxb-* ]] && echo 'bot token' || { [[ "$TOKEN" == xoxp-* ]] && echo 'user token' || echo "${TOKEN%%-*} token"; } )"
	auth_test
	printf 'identity: user %s%s in %s (%s)\n' "$SELF_USER" "${SELF_BOT:+, bot $SELF_BOT}" "$TEAM" "$TEAM_URL"

	local granted missing="" s fail=0
	granted="$(header_value x-oauth-scopes)"
	if [[ -z "$granted" ]]; then
		printf 'scopes:   Slack sent no x-oauth-scopes header; cannot verify %s\n' "$REQUIRED_SCOPES"
		fail=1
	else
		printf 'scopes:   %s\n' "$granted"
		for s in $REQUIRED_SCOPES; do
			[[ ",$granted," == *",$s,"* ]] || missing="$missing $s"
		done
		if [[ -n "$missing" ]]; then
			printf 'MISSING: %s — add under %s Token Scopes, click Reinstall, store the re-issued token.\n' \
				"${missing# }" "$( [[ "$TOKEN" == xoxp-* ]] && echo User || echo Bot )"
			fail=1
		fi
		[[ ",$granted," == *",groups:history,"* ]] \
			|| printf 'note:     no groups:history — listening in a private channel will fail.\n'
	fi

	if [[ -n "$CHANNEL" || -n "${!CHANNEL_VAR:-}" ]]; then
		resolve_channel
		if slack_call conversations.history "channel=$CHANNEL" "limit=1"; then
			local err; err="$(api_error)"
			if [[ -z "$err" ]]; then
				printf 'channel:  %s readable\n' "$CHANNEL"
			else
				printf 'channel:  %s NOT readable: %s\n' "$CHANNEL" "$err"
				local hint; hint="$(hint_for "$err")"; [[ -n "$hint" ]] && printf '          %s\n' "$hint"
				fail=1
			fi
		else
			printf 'channel:  %s — network error while checking\n' "$CHANNEL"; fail=1
		fi
		state_init
		local pid="" ts=""
		if [[ -f "$PIDFILE" ]]; then
			read -r pid ts < "$PIDFILE" || true
			if is_our_listener "$pid"; then printf 'listener: pid %s on %s\n' "$pid" "$ts"
			else printf 'listener: none (stale record for %s; the next listen or stop clears its :ear:)\n' "$ts"; fi
		else
			printf 'listener: none\n'
		fi
		[[ -s "$STALE" ]] && printf 'stale:    :%s: removal pending on %s (the next listen or stop retries it)\n' "$EAR" "$(sort -u "$STALE" | paste -sd' ' -)"
	else
		printf 'channel:  none configured (set %s or pass --channel)\n' "$CHANNEL_VAR"
	fi
	printf 'Posting and reacting were not exercised; --check only reads.\n'
	[[ $fail -eq 0 ]] || exit 1
}

cmd_post() {
	resolve_channel
	state_init
	if [[ -n "$THREAD_TS" ]]; then valid_ts "$THREAD_TS" || die "--thread-ts must look like 1763502924.627409: got '$THREAD_TS'"; fi
	if [[ $LISTEN_AFTER -eq 1 ]]; then
		[[ -z "$THREAD_TS" ]] || die "--listen watches the thread of a new top-level post; it cannot follow a --thread-ts reply. Listen on the parent instead."
		validate_listen_opts
	fi
	local text_src="$TMPDIR_SELF/text" payload="$TMPDIR_SELF/payload.json" trimmed
	if [[ -n "$TEXT_FILE" ]]; then
		[[ -f "$TEXT_FILE" ]] || die "--text-file not found: $TEXT_FILE"
		cat "$TEXT_FILE" > "$text_src"
	elif [[ $TEXT_SET -eq 1 ]]; then
		printf '%s' "$TEXT" > "$text_src"
	elif [[ $POSITIONAL_N -eq 1 ]]; then
		printf '%s' "$POSITIONAL" > "$text_src"
	elif [[ ! -t 0 ]]; then
		cat > "$text_src"
	else
		die "No message text. Pass it as an argument, --text, --text-file, or on stdin."
	fi
	# Trailing newlines render as blank lines in Slack.
	trimmed="$(cat "$text_src")"; printf '%s' "$trimmed" > "$text_src"; unset trimmed
	[[ -s "$text_src" ]] || die "Message text is empty."
	local link=""
	if [[ $SESSION_LINK -eq 1 ]]; then link="$(slack_session_link "$text_src")"; fi
	if [[ -n "$link" ]]; then printf '\n%s' "$link" >> "$text_src"; fi
	local len; len=$(wc -c < "$text_src" | tr -d ' ')
	[[ "$len" -le "$MAX_TEXT" ]] || die "Message is $len bytes; Slack's limit for a message's text is $MAX_TEXT. Post a summary plus a link."

	jq -n --rawfile text "$text_src" --arg channel "$CHANNEL" --arg thread_ts "$THREAD_TS" \
		'{channel: $channel, text: $text} + (if $thread_ts != "" then {thread_ts: $thread_ts} else {} end)' \
		> "$payload" || die "Failed to build the JSON payload."

	resolve_token
	if [[ $DRY_RUN -eq 1 ]]; then
		printf 'DRY RUN — nothing sent.\n'
		printf 'token:   %s\n' "$TOKEN_SOURCE"
		printf 'channel: %s\n' "$CHANNEL"
		printf 'payload:\n'; cat "$payload"; printf '\n'
		exit 0
	fi

	slack_call chat.postMessage --json "$payload" \
		|| die "curl failed to reach Slack (network error). Nothing was confirmed sent — check the channel before posting again."
	local err; err="$(api_error)"
	[[ -z "$err" ]] || die_api chat.postMessage "$err"
	local ts; ts="$(jq -r '.ts // ""' "$RESP")"
	valid_ts "$ts" || die "Slack accepted the message but returned no ts; check the channel."
	# Recorded so the listener never mistakes the agent's own posts for a
	# human reply — with a user token they carry the human's own user id.
	printf '%s\n' "$ts" >> "$POSTED"
	tail -n 500 "$POSTED" > "$POSTED.tmp" && mv "$POSTED.tmp" "$POSTED"
	printf 'Posted to Slack%s.\n' "${THREAD_TS:+ (thread reply under $THREAD_TS)}"
	printf 'channel=%s\n' "$CHANNEL"
	printf 'ts=%s\n' "$ts"
	# The post already succeeded; a failed lookup only costs the permalink.
	if slack_call auth.test && [[ -z "$(api_error)" ]]; then
		TEAM_URL="$(jq -r '.url // ""' "$RESP")"
		printf 'permalink=%s\n' "$(permalink "$ts")"
	fi
	if [[ $LISTEN_AFTER -eq 1 ]]; then
		POSITIONAL="$ts"; POSITIONAL_N=1
		cmd_listen
	fi
}

cmd_stop() {
	resolve_channel
	state_init
	resolve_token
	lock_or_die
	stop_listener "stopped by \`listen.sh stop\`."
	release_lock
	printf '%s\n' "${STOPPED:-No listener for --to $ROLE in $CHANNEL.}"
}

# Checked before `post --listen` sends anything, so a bad flag never leaves a
# posted update with nobody listening to it.
TIMEOUT_S=""
validate_listen_opts() {
	if [[ -n "$SINCE" ]]; then valid_ts "$SINCE" || die "--since must look like 1763502924.627409: got '$SINCE'"; fi
	TIMEOUT_S="$(to_seconds "$TIMEOUT_ARG")" || die "--timeout must look like 90, 90s, 30m, 8h or 1d: got '$TIMEOUT_ARG'"
	[[ "$TIMEOUT_S" -gt 0 ]] || die "--timeout must be greater than zero."
	[[ "$INTERVAL" =~ ^[0-9]+$ && "$INTERVAL" -ge 1 ]] || die "--interval must be a whole number of seconds, at least 1: got '$INTERVAL'"
	# A zero nap would spin against the API.
	[[ -z "${SLACK_LISTEN_TEST_NAP:-}" || "$SLACK_LISTEN_TEST_NAP" =~ ^([1-9][0-9]*(\.[0-9]+)?|0?\.[0-9]*[1-9][0-9]*)$ ]] \
		|| die "SLACK_LISTEN_TEST_NAP must be a positive number of seconds: got '$SLACK_LISTEN_TEST_NAP'"
}

cmd_listen() {
	[[ $POSITIONAL_N -eq 1 ]] || die "listen needs the message ts (or its permalink): listen.sh listen --to $ROLE <ts>"
	parse_target "$POSITIONAL"
	resolve_channel
	state_init
	[[ -f "$POSTED" ]] || : > "$POSTED"
	[[ -f "$SEEN_LOG" ]] || : > "$SEEN_LOG"
	validate_listen_opts
	local timeout_s="$TIMEOUT_S"
	resolve_token

	if [[ $DRY_RUN -eq 1 ]]; then
		local pid="" ts=""
		printf 'DRY RUN — no request made.\n'
		printf 'token:    %s\n' "$TOKEN_SOURCE"
		printf 'channel:  %s\n' "$CHANNEL"
		printf 'message:  %s\n' "$TARGET_TS"
		printf 'baseline: %s\n' "${SINCE:-auto (newest reply already delivered, else the parent)}"
		printf 'interval: %ss\n' "$INTERVAL"
		printf 'timeout:  %ss\n' "$timeout_s"
		printf 'state:    %s\n' "$PIDFILE"
		if [[ -f "$PIDFILE" ]]; then
			read -r pid ts < "$PIDFILE" || true
			is_our_listener "$pid" && printf 'would stop: listener pid %s on %s\n' "$pid" "$ts"
		fi
		exit 0
	fi

	trap listener_cleanup EXIT
	trap 'on_signal INT' INT
	trap 'on_signal TERM' TERM
	trap 'on_signal HUP' HUP

	auth_test
	lock_or_die
	stop_listener "superseded by a newer listener on $TARGET_TS."
	[[ -n "$STOPPED" ]] && printf '%s\n' "$STOPPED"
	printf '%s %s\n' "$$" "$TARGET_TS" > "$PIDFILE"
	OWN_PIDFILE=1
	release_lock

	local rc=0
	fetch_thread || rc=$?
	[[ $rc -eq 0 ]] || { [[ $rc -eq 2 ]] && die_api conversations.replies "$FETCH_ERR"; die "curl failed to reach Slack (network error) reading the thread."; }
	local baseline="$SINCE"
	[[ -n "$baseline" ]] || baseline="$(auto_baseline)"

	# Armed before the call: a signal during reactions.add is handled after the
	# call returns, and the ear it may have added must still come off.
	# Removing an ear that never went up answers the benign no_reaction.
	EAR_ADDED=1
	reaction add "$TARGET_TS" || die "Could not add :$EAR: to $TARGET_TS: $REACTION_ERR. $(hint_for "$REACTION_ERR")"

	local link; link="$(permalink "$TARGET_TS")"
	printf 'Listening on %s%s for human replies after %s (every %ss, up to %s).\n' \
		"$TARGET_TS" "${link:+ ($link)}" "$baseline" "$INTERVAL" "$TIMEOUT_ARG"

	local deadline now nap remaining replies count transient=0 first=1 retry
	deadline=$(( $(now_s) + timeout_s ))
	while :; do
		if [[ $first -eq 1 ]]; then
			first=0   # the baseline fetch already holds the current thread
		else
			rc=0; fetch_thread "$baseline" || rc=$?
			if [[ $rc -eq 2 && "$FETCH_ERR" == "ratelimited" ]]; then
				retry="$(header_value retry-after)"
				[[ "$retry" =~ ^[0-9]+$ ]] || retry="$INTERVAL"
				printf 'Rate limited; waiting %ss.\n' "$retry" >&2
				nap_for "$retry" "$deadline"
				[[ $(now_s) -lt $deadline ]] || timed_out
				continue
			elif [[ $rc -eq 2 ]]; then
				die_api conversations.replies "$FETCH_ERR"
			elif [[ $rc -eq 1 ]]; then
				transient=$((transient + 1))
				[[ $transient -lt $MAX_TRANSIENT ]] \
					|| die "Gave up after $MAX_TRANSIENT consecutive network/server failures reading the thread."
				printf 'Network/server error reading the thread (%s of %s); retrying.\n' "$transient" "$MAX_TRANSIENT" >&2
				nap_for "$INTERVAL" "$deadline"
				continue
			fi
			transient=0
		fi

		replies="$(new_replies "$baseline")"
		count="$(jq 'length' <<<"$replies")"
		if [[ "$count" -gt 0 ]]; then
			mark_seen "$replies"
			printf '%s new human repl%s in thread %s%s:\n' "$count" "$( [[ $count -eq 1 ]] && echo y || echo ies)" "$TARGET_TS" "${link:+ ($link)}"
			local m
			while IFS= read -r m; do
				printf '\n--- %s  [%s]  ts=%s\n' "$(jq -r '.user' <<<"$m")" "$(fmt_ts "$(jq -r '.ts' <<<"$m")")" "$(jq -r '.ts' <<<"$m")"
				jq -r '.text // ""' <<<"$m"
			done < <(jq -c '.[]' <<<"$replies")
			exit 0
		fi

		now=$(now_s)
		[[ $now -lt $deadline ]] || timed_out
		nap_for "$INTERVAL" "$deadline"
	done
}

# nap_for <seconds> <deadline> — sleep in the background so a signal's trap
# runs at once instead of after the sleep, and never past the deadline (the
# clock is re-read, so a machine that slept through the deadline exits on wake).
# SLACK_LISTEN_TEST_NAP (tests only) is a fake clock: each nap really sleeps
# that many seconds but advances the listener's clock by the full nap, so
# interval, Retry-After and --timeout all run as written, just faster.
# --interval stays whole seconds so real use cannot outpace Slack's rate limit.
CLOCK_SKEW=0
now_s() { printf '%s' $(( $(date +%s) + CLOCK_SKEW )); }
nap_for() {
	local n="$1" remaining
	remaining=$(( $2 - $(now_s) ))
	[[ $remaining -gt 0 ]] || return 0
	[[ $n -le $remaining ]] || n=$remaining
	if [[ -n "${SLACK_LISTEN_TEST_NAP:-}" ]]; then
		CLOCK_SKEW=$((CLOCK_SKEW + n))
		n="$SLACK_LISTEN_TEST_NAP"
	fi
	sleep "$n" & SLEEP_PID=$!
	wait "$SLEEP_PID" || true
	SLEEP_PID=""
}

# mark_seen <replies-json> — :eyes: on each reply so the human sees it landed,
# and a journal entry so a later listen never re-wakes on it. A failed reaction
# is reported but does not withhold the replies from the agent.
mark_seen() {
	local ts
	while IFS= read -r ts; do
		printf '%s\n' "$ts" >> "$SEEN_LOG"
		reaction add "$ts" "$SEEN" \
			|| printf 'Warning: could not add :%s: to reply %s: %s\n' "$SEEN" "$ts" "$REACTION_ERR" >&2
	done < <(jq -r '.[].ts' <<<"$1")
	tail -n 500 "$SEEN_LOG" > "$SEEN_LOG.tmp" && mv "$SEEN_LOG.tmp" "$SEEN_LOG"
}

timed_out() {
	printf 'Timed out: no human reply in thread %s within %s.\n' "$TARGET_TS" "$TIMEOUT_ARG"
	exit 3
}

case "$CMD" in
	check)  cmd_check;;
	post)   cmd_post;;
	listen) cmd_listen;;
	stop)   cmd_stop;;
esac
