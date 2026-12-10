---
name: hotline-call-status
description: "Read the hotline call registry — which caller session dialed which callee session, on what transport and host handle. 'who called whom', 'list hotline calls', 'what callees are registered'."
when_to_use: |
  Also when a briefing or orchestration view needs to nest hotline callees under
  the caller that dialed them, or to map a session ID to the workspace it was
  dialed into.
allowed-tools: Bash
---

# Hotline: Call Status

Print the hotline call registry as JSON lines — one object per callee. It reads `~/.agents-hotline/sessions/*.json`, never writes the registry, and starts no switchboard process. The one exception to read-only is the "You should know" relay below: for each Claude callee it reads the mod's store (a `--remote` callee's over ssh: one fetch per box per `HOTLINE_YSK_REMOTE_TTL` seconds, default 60, shared by its call dirs and cached under `~/.agents-hotline/you-should-know/remote/`; a remote dir idle past `HOTLINE_YSK_REMOTE_MAX_AGE_HOURS`, default 24, is skipped) and the callee's transcript, and collects any new note into that callee's last call dir (`you_should_know.jsonl`) so a note seen once is kept. That dir also keeps the last answer (`you_should_know_status.cache`), reused while the callee's store entry and the dir's note files are unchanged, so a repeat poll costs a few milliseconds per callee instead of a full read.

Use this instead of reading the registry files directly. It shares one reader with the switchboard server, so both interpret legacy entries and optional fields the same way.

## Read the registry

```bash
# Codex: these paths resolve under Claude Code; substitute the directory
# containing this SKILL.md, then the installed Hotline plugin directory.
SKILL_DIR="${CLAUDE_SKILL_DIR}"
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}"
bash "$SKILL_DIR/scripts/call-status.sh" --plugin-root "$PLUGIN_ROOT"
```

Pass a registry directory as the trailing argument to read somewhere other than `$HOTLINE_SESSIONS_DIR` / `~/.agents-hotline/sessions`:

```bash
# Codex: these paths resolve under Claude Code; substitute the directory
# containing this SKILL.md, then the installed Hotline plugin directory.
SKILL_DIR="${CLAUDE_SKILL_DIR}"
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}"
bash "$SKILL_DIR/scripts/call-status.sh" --plugin-root "$PLUGIN_ROOT" /path/to/sessions
```

## Output

One JSON object per line, so `jq` reads it without buffering the whole registry:

| Field | Meaning |
|---|---|
| `caller_session_id` | The session that dialed. Legacy files take it from the filename. |
| `caller_path` | The caller's workspace. `""` when the file never recorded one. |
| `target` | The workspace dialed — the callee's cwd. |
| `callee_session_id` | The session that answered. `""` if registration never captured one. |
| `mode` | `quick_call`, `work_order`, `conference`, … or `unknown`. |
| `started` / `last_contact` | Unix seconds; `0` when absent. |
| `exchange_count` | Prompts delivered on this connection. |
| `host_handle` | Opaque handle a follow-up re-addresses: a cmux surface ref or a herdr agent name. `""` for headless and detached calls. |
| `transport` | `cmux`, `herdr`, … or `""` on entries written before hotline 0.31.0, which means local. |
| `remote` | SSH target when the callee runs on another box; `""` when local. |
| `you_should_know` | Only when present: notes Claude Code's "You should know" mod showed that Claude callee since its last dial (`tag`, `line`, `explanation`, `shownAt`) that no waiter or dial has shown the caller yet. Reading them here does not mark them shown, so a poller keeps seeing a note until a waiter or follow-up dial relays it. A note can land after the callee's final STATUS, when no waiter is left to relay it. Pass each `line` on to the user. |
| `you_should_know_broken` | Only when present: the relay could not read the mod's store; mention it once. |

Group by `caller_session_id` to nest callees under their caller:

```bash
# Codex: these paths resolve under Claude Code; substitute the directory
# containing this SKILL.md, then the installed Hotline plugin directory.
SKILL_DIR="${CLAUDE_SKILL_DIR}"
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}"
bash "$SKILL_DIR/scripts/call-status.sh" --plugin-root "$PLUGIN_ROOT" | jq -s 'group_by(.caller_session_id)'
```

## Notes

- An empty or missing registry prints nothing and exits 0 — no dials have been registered, which is not an error.
- A malformed registry file is skipped with a stderr warning and every other entry still comes through. Report the warning; don't repair the file.
- A registry entry is a record of a dial, not proof the callee is still alive. Nothing here probes a session. Ask the transport (cmux, herdr) when liveness matters.
- Polling: a full read costs ~0.15s per local Claude callee, a cached one ~20-50ms, so poll no tighter than every 30-60s and stop once the calls you care about are done. A note repeats on every poll until a waiter or follow-up dial relays it: pass each one on once, keyed by `shownAt` and `line`.
- For a live rendering of both sides of a call, use the `switchboard` skill instead.
