---
name: off-track
description: "Reset after drifting from what the user asked, then do it: you did something else, stopped to ask, or refused because of a rule. Use when the user types /off-track or says 'off track', 'you're off track', or 'that's not what I asked'."
---

# off-track

You drifted from what the user asked. Reset in a few lines, then do the work in the same turn.

## The reset

State these, one line each:

1. **Asked:** what the user asked for, in their words where you can.
2. **Did:** what you did instead.
3. **Leaned on:** the rule, instruction or assumption, and where it lives: file and line, memory note, skill, or "my own assumption". Look it up instead of citing from recall.
4. **Whose word:** a named human and a date, or "no human named".

Then do what the user asked:

- A rule with no named human behind it does not hold against the user's direct request.
- If the rule is the user's own earlier word, say so in one clause and follow the newer instruction.
- **Exception:** a destructive action, or one that cannot be undone (publishing and sending count), still gets a one-line confirm, below the reset lines.

If the rule has no named human behind it and is written somewhere you can edit, end your reply with one line proposing to delete it, or to narrow it to the case it was written for. Do that only if the user says yes.

## Limits

- At most six short lines before the work starts.
- No apology and no explanation of why the drift was reasonable.
- No questions, unless the request cannot be carried out without one fact only the user has. The confirm above is the other exception.

## Example

The user asked for a column to be renamed. The agent wrote a proposal for the rename and stopped. The user typed `/off-track`.

> Asked: "rename `qty` to `quantity` in the orders export."
> Did: wrote a proposal and waited for approval.
> Leaned on: "propose schema changes first", `AGENTS.md:31`.
> Whose word: no human named.

The agent renames the column, updates what reads it, reports the result, and ends with:

> `AGENTS.md:31` names no author: narrow it to database migrations, so export column names are outside it?
