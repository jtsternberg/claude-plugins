# agent-friction

Finds the moments a user corrected, rejected, or had to repeat themselves to a Claude Code or Codex agent in a date window, so the instructions and tooling behind those moments can be fixed.

- `extract.py`: stdlib Python, local only, no network. Reads Claude Code and Codex transcripts, writes the user's messages with the surrounding agent text into per-period bundles.
- `references/classify-spec.md`: how a model reads the bundles and records each correction.
- `friction-review` skill: runs a period end to end (extract, classify, check a sample, update `series.csv`).

## Data

`$AGENT_FRICTION_DIR` if set, else `~/.agent-friction/`. One folder per period: `<start>_<end>/`.

**Bundles hold private conversation text** (best-effort secret scrubbing only). Keep them under the data directory, never commit them, and decide each time whether any of it goes to an outside model API.

## Extract by hand

```bash
python3 extract.py --start 2026-12-15 --end 2026-12-20   # US Eastern dates, --end exclusive
```
