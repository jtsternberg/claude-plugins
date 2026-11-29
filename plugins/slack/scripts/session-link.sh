#!/usr/bin/env bash
# =============================================================================
# session-link.sh — the "Open Claude session" link slack posts end with.
#
# Sourced by notify-slack and listen-slack, never run. From a Claude Code
# session with Remote Control on, $CLAUDE_CODE_BRIDGE_SESSION_ID names the
# session, and a post that links back to it lets the reader jump in.
# =============================================================================

# slack_session_link [file…] — print "<https://claude.ai/code/<id>|Open Claude
# session>" (no newline), or nothing when there is no Remote Control session or
# one of the files already links it. Always returns 0.
#
# The id is spliced into mrkdwn, so anything outside the shape Claude Code
# issues (session_<alnum>) is dropped rather than escaped. Callers that already
# link the session themselves (the overseer, with its own label) are left alone.
slack_session_link() {
	local id="${CLAUDE_CODE_BRIDGE_SESSION_ID:-}"
	[[ "$id" =~ ^session_[A-Za-z0-9]+$ ]] || return 0
	local url="https://claude.ai/code/$id"
	grep -qF "$url" "$@" && return 0
	printf '<%s|Open Claude session>' "$url"
}
