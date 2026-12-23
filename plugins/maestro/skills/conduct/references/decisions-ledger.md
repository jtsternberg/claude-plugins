# The decisions ledger

A long orchestration asks the human a lot of binary questions. Each one is clear
in the message that asks it and meaningless a few hours later, because every
later reference is to the *answer tokens* — "fold" / "defer", "now" / "after
81", "3" / "keep 2" — and those carry no subject. The ledger is where the
subject lives, so `Next for you:` stays actionable without scrollback.

It holds every ask, not only decisions, because the maestro plugin's Stop hook
(`hooks/next-for-you.py`, not part of a skill installed on its own) reads it after each reply and shows
the human the first section under `Open`:

```
Next for you (2): Approve the 2.0 release #act-approve-release (asked 5h ago)
```

The number is how many asks are open. The age appears once an ask is three hours
old. An ask that is only in chat is never shown.

## Path

```
/tmp/maestro/decisions-<session-id>.md
```

One file per orchestrating session. `<session-id>` is this session's full id:
`$CLAUDE_CODE_SESSION_ID` in Claude Code, `$CODEX_THREAD_ID` in Codex, or what the `caller-id` skill in the
`hotline` plugin prints. The hook finds the ledger by that name, and a session
with no such file stays silent. It also accepts a file named with only the id's
first segment, which older ledgers use, except under Codex, where sessions
started within a minute of each other share that segment. No session id available →
`/tmp/maestro/decisions-<YYYY-MM-DD>-<short-slug>.md`; the hook cannot find
that one, so write `Next for you:` lines by hand.

`/tmp` on purpose: guessable, `code -r`-able, survives the session, and the
human can find it by `ls /tmp/maestro/` without asking. The harness scratchpad
is not a substitute — its path is unguessable, which defeats the point. `/tmp`
is world-readable and cleared on reboot, so the ledger is working context, not
storage: nothing secret, nothing you'd mind losing once the work lands.

## Shape

```markdown
# Decisions in play — <what this session is doing>

Plain-language context for everything the orchestrator has asked of <human>.
One section per open ask, most urgent first. Resolved ones collapse to a line at
the bottom.

## Open

### act-<slug> — <the action, in a few words>

**Next:** <the action, naming its subject>

**Asked:** <YYYY-MM-DD HH:MM -0500>

**Why it matters:** what is waiting on it, and where to do it (link or command).

### decide-<slug> — <the question as a question>

**Next:** answer "<token>" (<alias>) or "<token>" (<alias>) — <what the decision is about>

**Asked:** <YYYY-MM-DD HH:MM -0500>

**What happened:** the facts that produced the question, in words. Spell out
what an id refers to ("[acme/app#92](https://github.com/acme/app/pull/92) fixes
a bug where …"), never just the number.

**Why it matters:** the cost of getting it wrong, or of deciding later.

**Options:**
- "<exact token to type>" (<alias>) — what it does, what it costs, how long it takes.
- "<exact token to type>" (<alias>) — same.

**Recommendation:** one option, one sentence of why.

**What happens next either way:** what you do with the answer, so the human
knows what they're starting.

## Decided

- <YYYY-MM-DD> — decide-<slug> — <subject>: **<answer>**. (<one clause of why,
  if it wasn't the recommendation or if the reasoning binds future work>)
- <YYYY-MM-DD> — act-<slug> — <subject>: **done**.
```

An `act-` section is for anything the human must do that isn't a choice between
answers: approve, review, log in, run something. It needs only the three fields
shown.

Write it for a sharp reader who has never seen this repo: no jargon, no bare
issue numbers, no internal shorthand. If a sentence only parses for someone who
watched the session, rewrite it.

## Rules

- **`Next:` stands alone.** The human reads it without the reply or the file, so
  it names the action and its subject in about 15 words, in plain text. Write a
  PR or issue as its full URL (`https://github.com/acme/app/pull/92`): the
  terminal shows markdown as typed, so a markdown link there isn't clickable. Keep the `**Next:**` label exactly; without
  it the hook falls back to the heading.
- **`Asked:` is when you first asked**, from `date '+%Y-%m-%d %H:%M %z'`. Leave
  it alone when you reorder or reword the ask.
- **Order is priority.** The hook shows the first section, so when a more urgent
  ask arrives, put it on top, and check the top one is still right before you end
  a turn.
- **Write the section before the message that asks the question.** Never after,
  and never "when it comes up again" — the gap between asking and writing is
  exactly where the context is lost. It also means the asking message can link
  a section that already exists.
- **`decide-<slug>` names the subject**, not a counter: `decide-92-campaigns`,
  `decide-exit-code`, `act-approve-release`. Every section heading starts with
  `decide-` or `act-`; the hook skips any other. The anchor is a search token, never part of the path:
  `code /tmp/maestro/decisions-abc.md#decide-90` treats the whole string as a
  filename and offers to **create a new file**. So the path and the anchor are
  written as two things with a separator between them, the path stays a clean
  token the human can click or paste, and the anchor has to be greppable.
  Keep `## Open` above `## Decided` so opening the file lands on live
  questions.
- **Options are the literal strings you'll accept as an answer**, each with
  the same one-letter alias the asking message uses. The human should be able
  to reply with one token, or one letter, and nothing else. A decision that
  bundles numbered recommendations also accepts `N: <change>`, overriding
  item N alone.
- **Resolve in the same turn you act on the answer, as one edit:** delete the
  ask's section from `Open` and add its `Decided` bullet, keeping
  the same slug so a search from an old `Next for you:` line lands
  on the answer. Adding the bullet without deleting the section is the common
  miss: the file then shows every settled question as still open. A ledger
  whose `Open` list is stale is worse than none, because it re-asks settled
  questions. After resolving, `Open` holds exactly the asks still waiting.
  The hook skips a section whose slug already has a `Decided` bullet, so an ask
  raised a second time needs a new slug.
- **A decision split, superseded, or withdrawn is resolved too.** Its bullet
  says so and names the slug that replaces it, if any:
  `… — decide-agent-plugins — Plugins: **maestro + fable**; dotfiles split out
  to decide-dotfiles.`
- **Every GitHub ref outside a `Next:` line is a link labeled with the full `owner/repo#N`** — the
  same rule as every message to the human (see `SKILL.md`, "The human"):
  `[acme/app#92](https://github.com/acme/app/pull/92)` (`/issues/N` works too;
  GitHub redirects between them), never a bare `#92` or `app#92`. The human
  opens the ledger hours later from a `Next for you:` line with no scrollback,
  so every ref has to be one click.
- **One file, appended all session.** Don't start a second ledger for a second
  decision, and don't rewrite history in `Decided`.

## `Next for you:` lines

Write these by hand only where the hook isn't running; `SKILL.md`, "The human",
lists when. For a decision request, three parts: the answer tokens with their one-letter
aliases, a plain clause naming the subject, and the ledger path followed by the anchor as a
separate token.

Bad — tokens with no subject, and a path fused to its anchor, which opens
nothing:

```
Next for you: still owe "fold campaigns into 92" or "defer campaigns"
(/tmp/maestro/decisions-c54f524f.md#decide-92-campaigns)
```

Good:

```
Next for you: answer "fold campaigns into 92" (F) or "defer campaigns" (D) — whether
[acme/app#92](https://github.com/acme/app/pull/92) also fixes the wrong exit code
in the five campaigns commands
(/tmp/maestro/decisions-c54f524f.md - #decide-92-campaigns)
```

Numbered recommendations bundled into one decision, with per-item override:

```
Next for you: type `ok` (k) to take all 8 recommendations and file the 11 sub-issues
for [acme/frontend#2653](https://github.com/acme/frontend/issues/2653), or `N: <change>`
to override item N
(/tmp/maestro/decisions-c54f524f.md - #decide-2653-split)
```

The decision lives in another session, in a workspace the human isn't looking
at: name the sidebar mark and offer `jump` (j):

```
Next for you: answer "enough" (E) or "scan" (S) in the "Get cli browser login merged"
workspace (orange, 👉 pill) — whether the review-gating audit needs a full scan,
or `jump` (j) to go there
(/tmp/maestro/decisions-cf20f278.md - #decide-review-gating-scan)
```

Implementation is still active and nothing is owed now, but the next step is
already known — its token still carries its alias:

```
Next for you: nothing. After I confirm the edits, the next step is your `file` (F) on
[acme/frontend#2653](https://github.com/acme/frontend/issues/2653).
```

The clause stays short enough (≈15 words) that a human who was present never
needs the link, and concrete enough that a human who wasn't can decide from the
file alone.

## Handoffs

A handoff **points at the ledger path**; it does not restate it. Open decisions
belong in the handoff's next steps as one line each — tokens, clause, link —
and the `Decided` list is the decision history a fresh agent needs, already
written. Copying sections into the handoff forks them, and the copy is the one
that goes stale.

A completed handoff states the outcome, any scheduled pending job, and idle
readiness instead of implying work continues:

```text
The edits are committed. The midnight job remains scheduled; I am idle and ready
for your next instruction.
```
