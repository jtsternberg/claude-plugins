# agent-friction

Finds the moments a user corrected, rejected, or had to repeat themselves to a Claude Code or Codex agent in a date window, so the instructions and tooling behind those moments can be fixed.

- `extract.py`: stdlib Python, local only, no network. Reads Claude Code and Codex transcripts, writes the user's messages with the surrounding agent text into per-period bundles.
- `references/classify-spec.md`: how a model reads the bundles and records each correction.
- `friction-review` skill: runs a period end to end (extract, classify, check a sample, update `series.csv`).
- `off-track` skill: say "off track" when an agent drifted from your request. It states what was asked, what it did, which rule it leaned on and whose word that is, then does the work. Invoke with `/agent-friction:off-track` (Codex: `$agent-friction:off-track`).
- `hooks/`: a [correction log](#correction-log) on every prompt, and two deterministic checks that keep memory notes (`~/.claude/projects/<project>/memory/*.md`) from being saved badly or going stale. See [Memory notes](#memory-notes).
- `eval/detector_ab.py`: compares the correction detectors on a labelled friction record.

## Data

`$AGENT_FRICTION_DIR` if set, else `~/.agent-friction/`. One folder per period: `<start>_<end>/`.

**Bundles hold private conversation text** (best-effort secret scrubbing only). Keep them under the data directory, never commit them, and decide each time whether any of it goes to an outside model API.

## Extract by hand

```bash
python3 extract.py --start 2026-12-15 --end 2026-12-20   # US Eastern dates, --end exclusive
```

## Correction log

`hooks/correction-log.py` (UserPromptSubmit) notices when your message corrects the agent and appends one JSON line: time (US Eastern), session id, cwd, your message, the detector and its verdict, the last 600 characters of the agent's previous turn, and the plugin version. It only logs. It prints nothing to the model and never blocks a prompt.

The log is `$AGENT_FRICTION_LOG`, else `${XDG_DATA_HOME:-~/.local/share}/agent-friction/corrections.jsonl`. It holds private conversation text (mode 0600, best-effort secret scrubbing). Errors go to `errors.log` beside it.

By default the hook uses `text`, local patterns: no network, no cost. Pick another detector, or turn the hook off:

| Variable | Effect |
|---|---|
| `AGENT_FRICTION_DETECTOR` | `text` (default), `model:sonnet`, `model:<name>`, or `jev` |
| `AGENT_FRICTION_CORRECTIONS=off` | disable the hook |
| `AGENT_FRICTION_RESET=1` | on a `text` hit, also tell the agent to run `off-track` (off by default) |

Measured on 285 hand-labelled messages from one person (precision / recall / median latency): `text` 0.59 / 0.25 / 0.05 s, free, and the message stays on your machine. `model:sonnet` 0.81 / 0.79 / 2.0 s, and `model:haiku` 0.81 / 0.57 / 2.8 s: each message goes to Anthropic in a separate `claude -p` call under the account `claude` is logged in to, using about $3.44 (sonnet) or $0.18 (haiku) of API-priced usage per 1,000 messages. `jev` 0.53 / 0.81 / 0.3 s: each message goes through the `decide` CLI, and **with its `typesafe` backend to api.typesafe.ai**, a third party, at about 325,000 input and 20,000 output tokens per 1,000 messages on that account. For accuracy, set `model:sonnet` and accept the usage. The slower three run detached, so the prompt never waits.

If the CLI is missing or the call fails, the hook uses `text`. A message that looks like it holds a secret or webhook URL is only ever checked with `text`.

Ignored: slash commands without arguments, task notifications, hook and system text, agent-to-agent messages, headless (`claude -p`) sessions, pastes over 4,000 characters, and Codex sessions (Codex loads the same `hooks.json`, and the hook exits there).

To rerun the detector comparison on a later record, see `python3 eval/detector_ab.py --help`. Keep the output directory private.

## Memory notes

Claude Code keeps one markdown file per note in a project's memory folder. Three failures recur: a one-time correction saved as a blanket rule with no record of whose word it is; a fact about the world that is still read as true months later; a temporary state with no end. Both hooks read only frontmatter and make no model calls. Fields live under `metadata:`, next to `type:`.

```yaml
metadata:
  type: project
  kind: fact              # stance (how to work; lasts) | fact (true when checked) | temporary (true until something ends)
  source: 'agent: read the deploy config'   # the person's words in quotes with a date, or "agent: <what it was inferred from>"
  checked: 2026-12-20     # fact: date last verified
  recheck_after: 2027-01-19   # fact: optional, default checked + 30 days
  check: run the status command   # fact: optional, how to verify
  until: launch; look again 2027-01-03   # temporary: a date, or the ending condition plus a date to look again
  harm: an unreviewed change ships   # agent-sourced never / must not / always ask rules only
```

**Write check** (`hooks/memory-note-check.py`, PreToolUse on `Write|Edit`). Rebuilds the note as the call would leave it and denies, with a reason that says what to add, when `kind` or `source` is missing or invalid, a `fact` has no `checked` date, a `temporary` has no dated `until`, or a note with `source: agent` (other than a fact) states an absolute prohibition without `harm`. `MEMORY.md` and files outside a `projects/<project>/memory/` folder are ignored. Editing a note that already existed is allowed whenever the edit adds no problem the note did not already have, so a small fix to an old note passes and a half-fixed note keeps passing. Set `AGENT_FRICTION_MEMORY_CHECK=off` to disable it. It fails open on any error.

**Due sweep** (`hooks/memory-due-sweep.py`, SessionStart on `startup|resume`). Lists notes whose `recheck_after` (or `checked` + 30 days for a fact, or the earliest date in a temporary's `until`) is past, oldest first, in at most ten lines. Prints nothing when none are due and never fails a session start. By hand: `python3 hooks/memory-due-sweep.py --dir <memory folder> [--today YYYY-MM-DD]`.

Enable by installing the plugin; its `hooks/hooks.json` registers them. They are written for Claude Code.
