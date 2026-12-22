# mac-caffeinate

Keep your Mac awake while a long agent session, build or command runs, using the `caffeinate` tool built into macOS. macOS only.

## Installation

Claude Code:

```bash
claude plugin marketplace add jtsternberg/claude-plugins
claude plugin install mac-caffeinate@jtsternberg
```

Codex:

```bash
codex plugin marketplace add jtsternberg/claude-plugins
codex plugin add mac-caffeinate@jtsternberg
```

## Usage

The [`caffeinate-computer`](skills/caffeinate-computer/SKILL.md) skill runs only when you invoke it:

```text
# Claude Code
/mac-caffeinate:caffeinate-computer until this session ends

# Codex
$mac-caffeinate:caffeinate-computer until this build finishes
```

It picks one of three patterns:

| Situation | Command |
|---|---|
| A process is already running | `caffeinate -i -w <PID> &` |
| You're about to start a command | `caffeinate -i <command>` |
| A fixed time window, plugged in | `caffeinate -dimsu -t <seconds>` |

`caffeinate` alone doesn't keep a MacBook awake on battery with the lid closed.
