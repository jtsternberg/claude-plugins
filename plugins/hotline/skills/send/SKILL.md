---
name: hotline-send
description: Send a direct message to an already-running Claude Code, Codex, or T3 thread across harnesses without opening a pane.
argument-hint: "<session-id|claude.ai link|name|pid|thread_id> <message>"
---

# Hotline: Send

Send one message to a running session. Resolve the target from the user's supplied ID, name, or PID; a claude.ai session or share link (`https://claude.ai/code/session_…` / `cshk_…`) passed verbatim resolves to the local Claude session it was bridged to, and is refused when no transcript on this machine records it. Pass the message as one argument; do not send without a known sender ID. The script finds the sender ID from `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`, or `CODEX_THREAD_ID`. If the shell lacks it, pass the current session's known ID with `--sender-id`. Set `--sender-name` to your name or role. Claude arguments are $ARGUMENTS; in Codex use the user's request.

Codex: this path resolves under Claude Code; substitute the directory containing this `SKILL.md`.

```bash
SKILL_DIR="${CLAUDE_SKILL_DIR}"
python3 "$SKILL_DIR/scripts/send.py" <target> <message> --sender-name <name>
```

Native Claude targets are looked up in `$CLAUDE_CONFIG_DIR` (default `~/.claude`), then in each directory listed in `AGENT_CLAUDE_CONFIG_DIRS` (colon-separated, for example `~/.claude-alt` for a second account). Each directory's `sessions/` is its registry and its `projects/` holds the transcripts used for confirmation; the same target in two directories refuses as ambiguous. Dial and the switchboard read the same list (see the README's Configuration section).

T3-hosted sessions use T3 even when addressed by their native ID. Native Claude uses its inbox socket; native Codex uses the target account's `codex queue`. Ambiguous or missing matches refuse (exit 1, JSON `status: error`). A missing match says the session is not on this machine, because `hotline send` only reaches same-machine sessions; a callee on another host (dialed with `--remote`) reaches its caller through its terminal `STATUS:` line, not through send. A T3 schema error prevents native routing because ownership cannot be established. Each message includes a reply address and unique ID. A script sender with no session to reply to replaces the reply line with `--reply-line "<text>"` (or `HOTLINE_REPLY_LINE`; the flag wins); an empty value drops the line, and the `Message ID:` line stays either way. When the sender is a Claude session in a Claude registry, any "You should know" note its built-in mod showed it since its last delivered send is appended after the message body: one `<tag> (<age> ago): <note>` line per note (age in one unit: `s`, `m`, `h` or `d`) under one line naming the sender-side file with the full text (`~/.agents-hotline/you-should-know/<sender-id>.jsonl`), or one `Sender-side note relay:` line when the mod's store no longer reads as expected. A sender's first send carries the note still unread on its screen, if any (the mod keeps one per session), unless it is older than `HOTLINE_YSK_MAX_AGE_HOURS` (default 6), and a send with nothing new is unchanged; a note is carried again until a send reports `delivered` (or T3's `sent`, the most T3 reports). Output is one JSON object: `delivered` means receiver transcript evidence, `held` means Claude reported a held peer message, `unconfirmed` means no proof appeared within the default 20 seconds, and `sent` means T3 accepted the request. Do not describe acceptance as delivery.

Claude receivers bypassing permissions may hold unidentified peer messages unless launched with `--settings '{"crossSessionInbound":"accept"}'`; changing settings after launch does not release them. Do not automatically retry an unconfirmed message.

A sender can explicitly assert its permission class with `--attest-mode bypass` or `--attest-mode prompting` for a Claude socket target. A live test found that `bypass` was still held as unattested, so do not rely on this flag to bypass the hold. Use the truthful class only when the sender intends this trust assertion. Any process running as the same user can claim either class, so this is not strong authentication. The default sends no assertion.
