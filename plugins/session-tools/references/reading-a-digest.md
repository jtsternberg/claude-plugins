# Reading a digest

Shared by `sessions-catch-up` and `sessions-fork`. Both run the same command and read
the same output; they differ only in what they do with it.

```bash
# Codex: this path resolves under Claude Code; substitute the directory containing this plugin.
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}"
node "$PLUGIN_ROOT/scripts/export-session.mjs" "<target>" --format digest --fast
```

The digest is already 200–800x smaller than the transcript. **Read it directly from the
command result — do not pipe it through a subagent.** That adds a round-trip to the one
thing that has to be fast.

## Resolution and ambiguity

Resolution order: exact session id → id prefix → slug/title, disambiguated by proximity
to the current cwd. Ambiguity is **reported, never guessed**. On a non-zero exit:

- a candidate list → show it and ask which one
- `No session matches` → run `--list` and offer the nearest few by name

A claude.ai link (`session_…`, `cshk_…`, `cse_…`, bare or as a URL) resolves first, from the
transcript's `bridge-session` records. If it matches several local sessions, the furthest one
is read and a stderr `note:` lists the others; mention them. A no-match on a link means the
transcript is not on this machine; `--list` will not help.

## Tail state is the most important line

`## ⏳ Tail state` is the first thing to read and the first thing to report. The five
states mean different things and must not be blurred together:

| State | Meaning |
|---|---|
| `BLOCKED ON YOU` | It asked a question, or hit `AskUserQuestion`/`ExitPlanMode`, and stopped. Someone owes it an answer. |
| `YOUR MESSAGE MAY BE UNANSWERED` | The user's message was the last record. It may never have been picked up at all. |
| `MAY BE WAITING ON YOU` | A local model couldn't tell whether the closing message asks the user something. Read the quoted lines and decide. |
| `INTERRUPTED MID-TURN` | Stopped during a tool call. Work may be half-applied — check the repo, don't trust the narrative. |
| `Not blocked` | The agent spoke last and nothing is explicitly pending. |

`BLOCKED ON YOU` comes from the closing message: a trailing question, a question
followed by a list of options, or an ask/plan tool. When none of those match and
Ollama is serving `tev1:4b`, the digest also asks that local model whether the
message requests a decision; its detail line then names tev1 and the probability.
Nothing leaves the machine. `--no-judge` or `SESSION_TOOLS_JUDGE=off` skips it; `SESSION_TOOLS_JUDGE_MODEL`
names a different Ollama decision model.

## Other signals, and what to trust

- **Beads are re-resolved live** via `bd show`, so the digest reports each issue's
  *current* status, not what it was when the session ran. Trust the digest over the
  transcript here — a bead the session left open may since have closed.
- **Todo state** is the last `TodoWrite` in the transcript. `~/.claude/todos/` is empty
  in 2.1.x, so this is the only source.
- **Files touched** comes from `Edit`/`Write` tool calls. A file changed by `sed`, by a
  subagent, or by a shell redirect will **not** appear. Treat the list as a floor, and
  check `git status` / `git log` when it matters.
- **A compaction summary** means detail before that point exists *only* as that summary.
  Say so rather than implying full fidelity.
- **`thinking` blocks are empty on disk** (signature only). Reasoning is unrecoverable
  by any method — never imply you know why something was decided if only the decision
  was recorded.

## A partial read

On a transcript of tens of MB or more, the digest reads back from the end and stops once it
has the last compaction summary and a full window of turns, or at a byte cap if the session
never compacted (`TAIL_MIN_BYTES` and `TAIL_MAX_BYTES` in `scripts/lib/transcript.mjs`). It
then prints a `partial read` line saying how far back it went.

- Turn counts, files, beads, todos, commands, skills, errors and abandoned branches cover
  only that part, and their headings say `in the part read`. Report them that way, never as
  session totals. A missing section means none in that part.
- Tail state, recent turns, the compaction summary, start time, cwd and subagents are not
  affected. The title is the newest one in the part read, else the one from the start.
- `--format json` reads the whole session (about 12 s for 836 MB); its `signals` hold the totals.

## Do not fabricate

A thin transcript gets a thin answer. "The transcript doesn't show why" is a correct
and useful sentence. Inventing a rationale is worse than admitting the gap.

## Going deeper

The digest header names the transcript path. `Grep` it directly, or re-run with
`--format md` (full readable transcript), `--window 40`, or `--compaction-full`.

`claude --resume <id> --fork-session` is a last resort only: it replays the entire
transcript into a fresh context and costs a full prefill.

## Codex rollouts

Codex sessions are discovered under `$CODEX_SESSIONS_DIR` when set, otherwise `sessions/` in `$CODEX_HOME` (default `~/.codex`). Set the owning home for another account. Resolve Codex rollouts by ID or ID prefix; Codex thread titles are not indexed. Conversation text is shown, but compaction, tool calls, tool outputs, and lifecycle events are not fully represented; inspect the original rollout for those. An UNKNOWN tail is not evidence that a session is finished or blocked.

## pi sessions

pi sessions are discovered under `$PI_CODING_AGENT_SESSION_DIR` when set, otherwise
`~/.pi/agent/sessions/<cwd-slug>/<ISO-timestamp>_<session-id>.jsonl`. Resolve them by id or
id prefix like any other harness; the id is the part of the filename after the timestamp.
A pi digest labels its agent turns `**Pi:**`, which is how you know which harness you read.

pi stores entries as a tree and `/tree` branches in place, so only the **active branch** is
read — the path from the last entry back to the root. Branches the session left are not
mixed in; pi's own summaries of them appear under `## Abandoned branches`.

pi tool calls, their errors, files touched and notable commands come through the normal
signals. Two limits: thinking blocks are not rendered (and may be redacted), and a `!cmd`
the user ran themselves appears only under `--format md`. Skill bodies and `@file`
attachments pi injects as user messages are stripped — if a prompt looks shorter than the
session implies, that is why.

Resuming is `pi --session <id>` (interactive, in that session's own working directory).
Branching is `pi --fork <id>`, which writes a NEW session file and leaves the original
untouched — the safe move whenever work should continue from that context.
