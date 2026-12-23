---
name: friction-review
description: "Review a period of transcripts for the moments the user corrected, rejected, or repeated themselves to an agent: extract, classify, spot-check against raw transcripts, and compare the rate with earlier periods. 'friction review', 'how often did I correct my agents last week'."
when_to_use: |
  Use when the user asks for a friction review, agent-friction run, or
  "how many times did I have to correct my agents" for a period
  ("last 7 days", "2026-12-15 to 2026-12-20"). Default period: the last 7 days.
  Not for fixing the rules or instructions behind the corrections.
disable-model-invocation: true
argument-hint: "[period, e.g. 'last 14 days' or '2026-12-15 2026-12-20']"
allowed-tools: "Bash(python3 */extract.py *) Bash(date *) Bash(ls *) Read Write Grep"
---

# friction-review

Measures how often the user corrected their agents in a period, and why.

**Privacy first.** The bundles contain private conversation text, with secret scrubbing on a best-effort basis only. They stay under the data directory. Sending any of it to an outside model API is the user's decision, made each time: ask before using a model that runs off this machine's harness.

## Data directory

`$AGENT_FRICTION_DIR` if set, else `~/.agent-friction/`. Below, `DATA` is that directory. One folder per period: `DATA/<start>_<end>/`.

## 1. Pick the period

The user names it; default is the last 7 days. Dates are US Eastern, `--end` exclusive (so "last 7 days" ends tomorrow's date). Compute them with `date`.

## 2. Extract

Codex: this path resolves under Claude Code; substitute the installed plugin directory.

```bash
PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT}"
python3 "$PLUGIN_ROOT/extract.py" --start <YYYY-MM-DD> --end <YYYY-MM-DD>
```

Output lands in `DATA/<start>_<end>/`: `messages.jsonl`, `bundles/human-NN.numbered.txt`, `logged.jsonl`, `redactions.txt`, `extract-report.md`. Re-running a period rebuilds only that folder. Read `extract-report.md`: parse failures should be 0; its last section lists known gaps. `speaker: human` means likely, not certain.

The hooks' live logs for the period are an input too: flagged corrections land in `logged.jsonl` and mark their bundle records `logged=correction`, so they are candidates already found. The report's "Live logs" section counts the turn-end pushes and how many ended in work against a second question.

## 3. Classify

**Read `${CLAUDE_PLUGIN_ROOT}/references/classify-spec.md`** (Codex: substitute the installed plugin directory) and follow it over every `bundles/human-NN.numbered.txt`, first line to last. Write `incidents.jsonl` and a report into the period folder.

- **Model:** use the model your harness offers that is closest to Claude Sonnet. A larger-context model can take whole bundles; a smaller one needs them split. Do not skim: the spec requires reading every record.
- **A small model can find the corrections but is unproven on categories.** One test, one bundle of 133 messages: a Haiku-class model flagged 43 against a mid-tier model's 46 (40 in common), caught all 9 of the corrections a separate check had confirmed, and quoted every one verbatim. The two models agreed on the category for 25 of the 40. Use a small model to cut cost when only the count and the quotes matter; use the larger one when the category breakdown will drive a decision.
- **Progress file:** for long reads keep a resumable progress file (bundle line reached, records seen, incidents written) and append incidents as you go.
- **Measured on the first run** (one mid-tier model): about three quarters of its records were confirmed against raw transcripts; it caught about four in five corrections; categories were about 70% clean; it under-used `authority-refusal` about tenfold until the spec spelled out the distinction, which the spec now does. Expect the spot-check below to land near these numbers, not at 100%.

## 4. Check a sample

Use a different session from the one that classified. Open the raw transcripts (`transcript_path` and `line` in `messages.jsonl`) and check:

- **Precision:** a random sample of flagged incidents (aim for 30 or all, if fewer). Confirmed ÷ sampled.
- **Recall:** a random sample of records NOT flagged (aim for 50 human-speaker records; a `logged=correction` mark does not count as flagged until the classifier records it). Missed corrections found ÷ sampled gives the miss rate; estimated recall = flagged ÷ (flagged + miss rate × unflagged records).

Show the arithmetic, e.g. "22 of 30 confirmed = 73%; 3 of 50 unflagged were corrections = 6% × 400 unflagged ≈ 24 missed; recall ≈ 100 ÷ 124 = 81%". Models over-report on short flat messages and under-report on quiet restatements.

## 5. Update `series.csv`

`DATA/series.csv`, one row per period, header `period,messages,incidents,per_100,heat1,heat2,heat3,<one column per category>`. `messages` is the human+unknown record count from `extract-report.md`; `per_100` is incidents ÷ messages × 100. Replace the row if the period exists.

Report the comparison with earlier periods as a **rate per 100 messages**, never raw counts (message volume differs between periods), with the heat and category split alongside. State the precision and recall figures next to any rate so the user can weigh it.

## Done

Give the user the period folder path, the rate and its comparison, the precision/recall figures, the top recurring rules or documents cited, and the report's turn-end push counts. Fixing those rules is a separate task.
