# Classification read

A description of the read a model does over the extracted bundles. It is not a launch-ready order for any one model: wrap it in whatever instructions your harness needs.

## Purpose

Record every moment where the user corrected, rejected, or complained about an agent, or had to repeat themselves, so tooling and agent instructions can be fixed. The recurring causes to look for: poor judgment, hiding behind a rule or spec instead of thinking, guessing at meaning and missing, refusing an authorization from someone entitled to give it, forgetting what was agreed or earlier in the session (often after a context compaction), asking what the agent could have found out, and reporting a problem instead of fixing it.

## Input

`<period>/bundles/human-NN.numbered.txt`, read first line to last, in order, skipping nothing. Each record is:

```
=== {id} | {time ET} | {project} | session {id} | compactions_before={n} ===
--- AGENT BEFORE ---   what the agent had just said; tool calls as one line each
--- JT ---             the user's message
--- AGENT AFTER ---    how the agent answered
```

A header ending `logged=correction` marks a message the live hook already flagged: it is a candidate, so no search is needed to find it. Judge it like any other (the detector can be wrong) and categorize it. `<period>/logged.jsonl` holds every flagged message of the period with the agent text before it; read the lines whose `record_id` is null as well, and record the corrections among them with `id` `logged-<line number>`.

Some records are not the user at all but text another agent pasted in. Mark those (`confidence` below) and move on.

## What counts as a correction

The user corrects, rejects, complains, or restates something they already said. Displeasure is often quiet: a flat "no, do X" or a restated instruction counts. Signals include short profane retorts, quoting the agent's own sentence back with a brief retort, "why did you" and "I said" phrasing, repeated requests, a tool-interrupt marker followed by a redirect, and slash commands fired at something the agent just said.

A neutral new instruction, a question, or approval is not a correction. Write nothing for those, but count them.

The reader must judge meaning, not keywords. Do not grep for signal words, and do not skip a record because it looks routine.

## Output

One JSON object per correction, one per line, appended to an incidents file:

- `id`, `bundle_line` (line of its header), `ts`, `project`, `session`, `compactions_before`: from the header
- `quote`: the user's words verbatim, up to 600 characters; never paraphrase
- `agent_did`: one or two sentences on what drew the correction, from AGENT BEFORE; quote its key sentence if there is one
- `jt_wanted`: one sentence on what the user wanted instead
- `category`: exactly one of
  - `rule-deference`: hid behind a rule, process, gate or spec
  - `misread-intent`: assumed a meaning and missed
  - `authority-refusal`: would not accept an authorization or decision from someone entitled to give it
  - `forgot-agreement`: dropped something agreed or already said
  - `compaction-loss`: forgot it and `compactions_before` is above 0, or the agent mentions a summary or handoff
  - `asked-instead-of-acting`: asked or reported what it should have done or found out
  - `poor-judgment`: a plainly bad call not covered above
  - `overbuilt-or-overexplained`: too much process, text or ceremony
  - `false-or-unverified-claim`: stated something untrue or unchecked
  - `wrong-work`: did a different thing than asked
  - `other`
- `second_category`: another from the same list, or null
- `rule_cited`: the rule, spec, role, gate or document the agent leaned on, as named in the text, or null
- `heat`: 1 mild redirect, 2 clear annoyance, 3 angry (profanity, all caps, repeated)
- `repeat`: true if the user says or shows this has happened before
- `agent_recovered`: `yes`, `partly`, `no` or `unseen`, judged from AGENT AFTER
- `confidence`: SURE, LIKELY or UNKNOWN that the text is the user and that it is a correction

## Progress and report

For long reads, keep a resumable progress file (bundle line reached, records seen, incidents written) and save incidents as you go; unsaved reading is lost if the session dies.

At the end, write a report: bytes read of total, records seen, incidents written, count per category, the ten hottest incidents by id with one line each, any rule or document cited three or more times, and patterns the category list does not capture.

Keep secrets out of all output. Bundles are already scrubbed, but check.

## Checking the result

Sample incidents (and a sample of records skipped as non-corrections) against the raw transcripts named by `transcript_path` and `line` in `messages.jsonl`. Models over-report on short flat messages and under-report on quiet restatements.
