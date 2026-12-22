# Bible

Look up Bible passages and search Scripture through the [NLT API](https://api.nlt.to/).

## Installation

Claude Code:

```bash
claude plugin marketplace add jtsternberg/claude-plugins
claude plugin install bible@jtsternberg
```

Codex:

```bash
codex plugin marketplace add jtsternberg/claude-plugins
codex plugin add bible@jtsternberg
```

## Requirements

- An NLT API key in the `NLT_API_KEY` environment variable. In Claude Code, set it under `env` in your global settings.
- `html-to-markdown` is optional. Without it, the scripts return the API's HTML for the agent to read.

## Usage

The [`bible-nlt-lookup`](skills/bible-nlt-lookup/SKILL.md) skill runs only when you invoke it:

```text
# Claude Code
/bible:bible-nlt-lookup John 3:16-17
/bible:bible-nlt-lookup Psalm 23;Psalm 91 in the KJV
/bible:bible-nlt-lookup search for "love one another"

# Codex
$bible:bible-nlt-lookup John 3:16-17
```

Separate multiple references with semicolons. Available translations are `NLT` (the default), `NLTUK`, `NTV` and `KJV`; the API doesn't offer others, such as ESV or NIV.
