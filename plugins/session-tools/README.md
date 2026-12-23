# Session Tools

Tools for working with Claude Code session transcripts stored under `~/.claude/projects/`. The fork and catch-up reader also finds Codex rollouts under `$CODEX_HOME/sessions` (default `~/.codex/sessions`) or `$CODEX_SESSIONS_DIR`, and pi sessions under `$PI_CODING_AGENT_SESSION_DIR` (default `~/.pi/agent/sessions`). Codex output includes conversation text but omits tool calls and outputs; inspect the rollout for those. pi output includes tool calls, files touched and notable commands, labelled `**Pi:**`, and strips the skill bodies and `@file` attachments pi injects into user messages. Recap them, catch up on one you abandoned, clean up, retitle, or otherwise make sense of what your past sessions contain.

## Install

```bash
claude plugin marketplace add jtsternberg/claude-plugins
claude plugin install session-tools@jtsternberg
```

Or load a local checkout for one session:

```bash
claude --plugin-dir /path/to/claude-plugins/plugins/session-tools
```

---

## Skills

### 📅 sessions-weekly-recap

Generate daily or weekly recap markdown notes from your Claude Code session transcripts. Extracts user prompts, follow-ups, and commits — then synthesizes them into themed summaries grouped by topic (PR Reviews, Feature Work, Bug Investigation, etc.).

Forked from Fernando Duro's upstream `sessions-recap`. Adds weekly mode, `--output-dir` override, and a macOS launchd installer.

#### What's new vs. upstream

- **`--weekly` flag** — groups sessions by ISO week (Mon–Sun); defaults to the previous full week
- **`--output-dir PATH`** — override the default output location
- **`scripts/install_cron.sh`** — manages a weekly launchd job that fires `claude -p "/session-tools:sessions-weekly-recap --weekly ..."` headlessly
- **Renamed to `sessions-weekly-recap`** to avoid clobbering upstream `sessions-recap` if re-installed from its upstream source

#### Modes

- **Daily (default):** one `YYYY-MM-DD.md` per date
- **Weekly (`--weekly`):** one `Week-M.D.YY.md` per ISO week (unpadded Monday date, e.g. `Week-4.13.26.md`)

#### Usage

**Generate recaps:**

```
/session-tools:sessions-weekly-recap                                    # Daily, last 7 days
/session-tools:sessions-weekly-recap --since 2026-04-01                 # Daily, from a date
/session-tools:sessions-weekly-recap --weekly                           # Weekly, previous full week
/session-tools:sessions-weekly-recap --weekly --output-dir "~/notes"    # Weekly, custom output
```

**Manage the weekly cron (macOS launchd):**

```
/session-tools:sessions-weekly-recap --install-cron --output-dir "/absolute/path" [--day mon] [--time 09:00]
/session-tools:sessions-weekly-recap --cron-status
/session-tools:sessions-weekly-recap --cron-run-now
/session-tools:sessions-weekly-recap --cron-logs
/session-tools:sessions-weekly-recap --uninstall-cron
```

Default output:
- Daily → `~/.claude/daily-notes/`
- Weekly → `~/.claude/weekly-notes/`

#### Style anchor

Every invocation, Claude is shown a sample weekly recap as a style reference — headings, Summary section, theme organization, bullet density. By default the skill uses a bundled generic example (`skills/sessions-weekly-recap/references/EXAMPLE-WEEKLY.md`).

To override with a past recap you like, set `$SESSIONS_RECAP_EXAMPLE` to its absolute path:

```bash
# In ~/.claude/settings.json "env", or exported in your shell:
export SESSIONS_RECAP_EXAMPLE="/absolute/path/to/my-favorite-Week-X.Y.Z.md"
```

Override resolution:
- `$SESSIONS_RECAP_EXAMPLE` set + readable → use the user file
- else → use the bundled default

The bundled default contains placeholder content (no real work references); the override lets you anchor Claude's voice to your actual past recaps without committing your work details to this public plugin repo.

#### Scheduling details

Cron flags route through `scripts/install_cron.sh`. The installer writes a plist to `~/Library/LaunchAgents/` and loads it via `launchctl`.

If you prefer to bypass the skill and call the script directly (e.g. from a plain shell):

```bash
SCRIPTS=/path/to/claude-plugins/plugins/session-tools/skills/sessions-weekly-recap/scripts
bash $SCRIPTS/install_cron.sh install --output-dir "/absolute/path" --day mon --time 09:00
bash $SCRIPTS/install_cron.sh status
bash $SCRIPTS/install_cron.sh logs
bash $SCRIPTS/install_cron.sh run-now
bash $SCRIPTS/install_cron.sh uninstall
```

The installed plist:
- **Label:** `com.jtsternberg.sessions-weekly-recap`
- **Path:** `~/Library/LaunchAgents/com.jtsternberg.sessions-weekly-recap.plist`
- **Fires:** `claude -p "/session-tools:sessions-weekly-recap --weekly --output-dir \"<path>\"" --dangerously-skip-permissions`
- **Logs:** `~/.claude/logs/sessions-weekly-recap.{out,err}.log`

`--dangerously-skip-permissions` is required because there's no TTY to approve tool calls during the scheduled run. The job runs as your user with your existing Claude Code auth.

#### Requirements

- Python 3.10+
- Claude Code session transcripts under each config dir's `projects/`: `$CLAUDE_CONFIG_DIR` (default `~/.claude`), then each dir in `AGENT_CLAUDE_CONFIG_DIRS` (colon-separated, for a second account). A `projects/` symlinked to another dir's is read once; a session id found in two distinct dirs is refused as ambiguous.
- macOS for the launchd installer (the skill itself works on any OS)

#### Files

| File | Purpose |
|------|---------|
| `skills/sessions-weekly-recap/SKILL.md` | Skill definition — modes, merge rules, writing guidelines |
| `skills/sessions-weekly-recap/scripts/extract_sessions.py` | Scans `<config-dir>/projects/*/*.jsonl` across the config dirs and emits structured JSON |
| `skills/sessions-weekly-recap/scripts/install_cron.sh` | Installs/manages the weekly launchd job |

---

### 🛟 sessions-catch-up

Brief yourself on a **different** session without touching it. Point it at a session id (or prefix, or slug) and it reads that session's transcript off disk and tells you where the work landed and what's waiting on you.

Built for one specific moment: you come back after a couple of days to a stalled session and can't remember what you were doing. **Speed is the point** — you could scroll back and read the whole thing yourself, so if this isn't faster than that, it's worthless.

```
/session-tools:sessions-catch-up 5263bfb5                 # id prefix
/session-tools:sessions-catch-up eager-roaming-rose       # session slug
/session-tools:sessions-catch-up https://claude.ai/code/session_01ABC…   # claude.ai link
/session-tools:sessions-catch-up 5263bfb5 --deep          # also mine the long arc
```

#### Why not `/export`?

`/export` can't be driven from outside a session. `claude -p "/export <path>"` answers *"/export isn't available in this environment"* and writes nothing — it's a TUI-only local command, and there's no `claude export` subcommand. The only other way to reach it is typing into a live REPL, which needs the session running in a pane and **appends a turn to the session you're trying to read**.

So this reads the JSONL directly. That works on dead sessions, costs zero tokens, mutates nothing, and returns in ~100 ms. It also allows a better shape than a transcript dump:

- Tool-result bodies dropped entirely (they're ~70% of a transcript, and stored *twice*), tool calls collapsed to one-line labels
- Recent turns near-verbatim, older turns compressed to a timeline
- **Derived signals** a dump has no concept of: whether the session is blocked on *you*, the last todo state, referenced beads **re-resolved to their current status**, files touched, errors, subagents dispatched
- Compaction summaries surfaced (detection is `isCompactSummary`, not the long-gone `type: "summary"`)

Typical reduction is 200–800x. Measured: 5.4 MB → 6 KB in 117 ms.

A very large transcript is read back from the end only as far as the digest needs, so an 836 MB one takes about 0.3 s (bounds: `TAIL_MIN_BYTES` / `TAIL_MAX_BYTES` in `scripts/lib/transcript.mjs`). The digest then says how much it read, and labels its counts as covering that part. The other formats stream the whole file.

#### `export-session.mjs` — the `claude export` that doesn't exist

The digest is one format of a general-purpose transcript reader, usable on its own and by other tools:

```bash
SCRIPTS=plugins/session-tools/scripts
node $SCRIPTS/export-session.mjs <id|prefix|slug> --format digest   # catch-up briefing
node $SCRIPTS/export-session.mjs <id> --format md                   # full transcript (archive fidelity)
node $SCRIPTS/export-session.mjs <id> --format json                 # structured
node $SCRIPTS/export-session.mjs --list                             # id · idle · slug · cwd
```

Other flags: `--fast`, `--window N`, `--max-chars N` (a hard ceiling), `--truncate N`, `--compaction-full`, `--no-beads`, `--no-judge`, `--out PATH`, `--cwd PATH`.

When Ollama is serving `tev1:4b`, the digest asks it whether a closing message that no rule flagged is still waiting on you (a decision question to the local `/v1/systemone` endpoint: ~0.15s with the model loaded, up to ~40s to load it cold). It's used automatically when present, skipped silently when not, `--no-judge` turns it off, and `SESSION_TOOLS_JUDGE_MODEL` swaps the model.

Resolution order is exact id → id prefix → slug/title, disambiguated by proximity to your cwd. A claude.ai Remote Control link — `https://claude.ai/code/session_…`, a `…/cshk_…` share link, or bare `session_…`/`cshk_…`/`cse_…` — is matched first, against the `bridge-session` records in local transcripts, so it resolves only when that session's transcript is on this machine. When one remote session spans several local ones, the one with the highest remote sequence wins and the others are listed on stderr. **Ambiguity is reported, never guessed** — you get a candidate list, same posture as `graveyard peek`.

#### Optional shell wrapper

```bash
bash $SCRIPTS/install-wrapper.sh install      # → ~/.local/bin/claude-session-catchup
claude-session-catchup <id>
claude-session-catchup --yolo <id>            # or CLAUDE_CATCHUP_YOLO=1
```

`--dangerously-skip-permissions` is **never** assumed — it's opt-in via `--yolo` or the env var. (Bash rather than PHP/Node on purpose: it hands an interactive TTY to `claude`, and a wrapper that captured output would swallow the REPL.)

#### Progressive enhancements

If `hotline` is installed and the target session is blocked on a question, the skill offers to send your answer over. If `handoff` is installed, it can persist the caught-up state. Neither is required, and a small ledger (`~/.claude/sessions-catch-up.prefs.json`) makes sure a declined offer degrades to a one-line protip and then goes quiet permanently.

#### Requirements

Node 18+. (`sessions-weekly-recap` uses Python; this skill uses Node so its parser can be a direct port of the richest existing implementation rather than a third translation of it.)

---

### 🧭 self-recap

`sessions-catch-up` for the session you're **already in**. No id, no transcript, no script — the conversation is already in context, so it just summarizes what's there.

```
/session-tools:self-recap            # where are we, how did we get here, what's open
```

Built for the moment a long session's thread has slipped out of your head — an overnight run, or one you walked away from — and you want your bearings back without scrolling. Unlike catch-up (which reads a *different* session off disk), this reads nothing: it distills the in-context conversation into the arc, the loose ends, and the one next step. Orientation, not a replay.

---

### 🌱 sessions-fork

**The `handoff` skill, inverted.** Handoff pushes context *forward* to a future session;
this pulls it *back* from a past one — so the session you're in starts out knowing what it
needs to know.

```
/sessions-fork 5263bfb5
/sessions-fork eager-roaming-rose
```

It reads the session, reports what transferred, and **stops on a check-in.** It doesn't
plan, scaffold, or start work — because the work you're about to do may have nothing to do
with the session you just read. That's the whole point: catching up is what makes the
session useful for whatever comes next, related or not.

The exception is a fork called *for* a task. Words after the id, or work already under way
in this conversation, mean the forked session is evidence for that task — so it reports
what changes and keeps going, pausing only for a real blocker such as the source session
still editing the same repo:

```
/sessions-fork e3028c10 this session says otherwise
```

The most valuable thing it surfaces is **dead ends** — what was already tried and
abandoned, so it isn't retried. Since `thinking` blocks are empty on disk, it says "the
transcript doesn't say why" rather than inventing a rationale.

Same reader as `sessions-catch-up`, different question. Catch-up answers *"what's the
status of that session, and what's waiting on me in it?"* Fork answers *"what does this
session now know that it didn't before?"*

The source session is never resumed, forked, or written to.

---

### ⏸ note-to-self

Breadcrumbs for the conversation you're about to walk away from.

```
/note-to-self Waiting on final PR review, then will pick this up again
/note-to-self                 # no note of your own — the state snapshot is the note
```

When several conversations run in parallel, coming back to one means reconstructing both
*why you stopped* and *where the work stands*. So the skill records both, as two separate
lines: your sentence, verbatim, plus the agent's snapshot. Neither is paraphrased into the
other.

```
⏸  Paused — 2026-08-06 14:32
   Waiting on final PR review, then will pick this up again
   ↳ note-to-self-skill @ 9265612: SKILL.md written, plugin version bumped. Next: add the README section and commit.
```

It prints into the conversation — exactly where you'll be when you return, since resuming
puts it back in front of both of you. The timestamp and the sha are the load-bearing parts,
and they're for the *agent*: with no clock of its own it would answer a two-day-old thread
in the tense of ten minutes ago, and `git log <sha>..HEAD --oneline` is the exact list of
what moved while you were gone — still true across a rebase that a branch name would hide.

So the other half of the skill is what happens when you come back: check the gap, check
whether the state the block claims still holds, and surface only what's different. Nothing
moved, nothing extra said.

**Not a handoff.** `handoff` writes for a fresh agent inheriting the work; this writes for
*you*, returning to this same conversation. `sessions-catch-up` is the third neighbor —
it reconstructs a session you left no note in.

---

## Shared machinery (why it lives at the plugin root)

Three skills read transcripts — `sessions-catch-up`, `sessions-fork`, and
`sessions-weekly-recap` — so the reader lives **once**, at the plugin root, not inside any
one skill. It is also the only place that knows how a harness stores sessions, so pi and
Codex support arrive in every reading skill at once:

```
plugins/session-tools/
├── scripts/            ← shared: lib/, export-session.mjs, nudge.mjs, install-wrapper.sh
├── references/         ← shared prose: reading-a-digest.md
├── tests/              ← node --test suites
└── skills/             ← sessions-catch-up, self-recap, sessions-fork, sessions-weekly-recap, note-to-self
```

`note-to-self` and `self-recap` are the exceptions: they read no transcripts and
ship no scripts, just prose — `note-to-self` writes a breadcrumb for your return, and
`self-recap` summarizes the current conversation already in context.

Skills reach it with `${CLAUDE_PLUGIN_ROOT}` — the documented variable for a plugin's
install directory, which keeps working after a marketplace install:

```bash
node "${CLAUDE_PLUGIN_ROOT}/scripts/export-session.mjs" <target> --format digest
```

This matters because the parser has already drifted twice across this repo; a per-skill
copy would guarantee a third. `tests/parser-drift.test.mjs` guards the one remaining
duplicate (hotline's switchboard).

| File | Purpose |
|------|---------|
| `scripts/lib/transcript.mjs` | **Source of truth** for parsing + derived signals |
| `scripts/lib/jsonl.mjs` | Line-by-line JSONL reading, from either end |
| `scripts/lib/session-index.mjs` | id/prefix/slug/claude.ai-link resolution + cached index |
| `scripts/lib/format.mjs` | digest / md / text / json renderers |
| `scripts/export-session.mjs` | CLI entry |
| `scripts/nudge.mjs` | Offer-backoff ledger |
| `scripts/install-wrapper.sh` | Optional `claude-session-catchup` shim |
| `references/reading-a-digest.md` | How to read a digest; tail states; what to trust |

#### Tests

Covered by the repo-wide runner (`bash tests/run-all.sh`), or directly:

```bash
node --test plugins/session-tools/tests/transcript.test.mjs
node --test plugins/session-tools/tests/pi-session.test.mjs
node --test plugins/session-tools/tests/large-transcript.test.mjs
```

---

### 🔎 sessions-find

"Find the session where we X." Greps every transcript under each config dir's `projects/`, plus the pi and Codex `sessions/` stores, for the event, then answers with session id, date, cwd, and a resume command — `claude --resume <id>`, `codex resume <id>`, or `pi --session <id>`. One file, no script — exact events like a clone or a PR are what semantic search misses.

For a pi hit, `pi --session <id>` resumes it in place (writing to it) and `pi --fork <id>`
branches it into a new session file, leaving the original untouched.

---

## Harnesses

| Harness | Where sessions live | Resume |
|---|---|---|
| Claude Code | `<config-dir>/projects/<cwd-slug>/<session-id>.jsonl` | `claude --resume <id>` |
| Codex | `$CODEX_HOME/sessions` or `$CODEX_SESSIONS_DIR` | `codex resume <id>` |
| pi | `$PI_CODING_AGENT_SESSION_DIR` (default `~/.pi/agent/sessions`), `<cwd-slug>/<ISO-timestamp>_<id>.jsonl` | `pi --session <id>`; fork with `pi --fork <id>` |

All three resolve through the same reader, by id, id prefix, slug, or title. `self-recap`
and `note-to-self` read no transcripts, so they are harness-agnostic already and need no
per-harness work; `sessions-weekly-recap` is Claude Code only (it walks `<config-dir>/projects`
and schedules `claude -p`).

---

## Planned skills

Candidates for future inclusion (not built yet):

- **sessions-prune** — archive or delete old transcripts
- **sessions-retitle** — rename session files based on actual content

---

## Credits

`sessions-weekly-recap` is based on `sessions-recap` by Fernando Duro.
