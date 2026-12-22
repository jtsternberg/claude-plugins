# Thinking Tools

Reasoning frameworks an agent can apply when a decision needs more care. Each is a separate skill.

## Installation

Claude Code:

```bash
claude plugin marketplace add jtsternberg/claude-plugins
claude plugin install thinking-tools@jtsternberg
```

Codex:

```bash
codex plugin marketplace add jtsternberg/claude-plugins
codex plugin add thinking-tools@jtsternberg
```

## Skills

| Skill | Use it when |
|---|---|
| [`chestertons-fence`](skills/chestertons-fence/SKILL.md) | You're about to remove or simplify something without knowing why it's there. |
| [`dont-lead-the-witness`](skills/dont-lead-the-witness/SKILL.md) | You want a genuine response from an agent, reviewer or user, with no hint of the answer you expect. |
| [`first-principles`](skills/first-principles/SKILL.md) | A rule nobody has verified is about to block or reroute a request. |
| [`interview-mode`](skills/interview-mode/SKILL.md) | Two drafts of the same thing have missed, and it's time to ask questions instead of guessing again. |
| [`no-meat-proxy`](skills/no-meat-proxy/SKILL.md) | A summary or draft has to be something you can relay to a teammate in your own words. |
| [`occams-razor`](skills/occams-razor/SKILL.md) | An explanation or design rests on more assumptions than the evidence requires. |
| [`pink-elephant`](skills/pink-elephant/SKILL.md) | An instruction says what not to do, and should say what to do. |
| [`sunk-cost-fallacy`](skills/sunk-cost-fallacy/SKILL.md) | Work keeps getting extended because of what it already cost. |

## Usage

Agents load these on their own when the situation matches, or you can name one: "use Occam's razor here". To invoke one directly:

```text
# Claude Code
/thinking-tools:occams-razor

# Codex
$thinking-tools:occams-razor
```
