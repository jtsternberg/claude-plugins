---
name: first-principles
description: "Use when someone says 'first principles', 'who said that?', 'why did you assume that?', or 'I didn't ask for a workaround' — or when you are about to refuse, reroute, or complicate a request because of a rule you have not verified. Strips assumed constraints down to what is actually observed, then acts or escalates on that alone."
when_to_use: |
  Also when you are about to say "I can't do X because of Y", quietly do something other than
  what was asked (a draft instead of the change, a proposal instead of the action, a handoff
  instead of the work), defer to an inferred role, permission, or process boundary, or treat a
  habit or convention as an enforced requirement. Applies to any domain: engineering,
  operations, support, writing, planning.
---

# First Principles

> Reason from what is actually true, not from how things are supposed to work.

## The Principle

A rule you have not verified is an assumption, however official it sounds. When it overrides
an explicit request, the result looks like prudence (respecting a role, following process,
avoiding a mistake) but is really a guess deciding the outcome.

Assumed constraints rarely announce themselves as guesses. They arrive as confident
statements: "that has to go through the owner", "that system is locked", "that's outside my
role", "we don't change that directly". They sound reasonable enough that nobody checks
whether they are enforced, still true, or apply to this case.

When this skill fires, treat the constraint as the suspect, not the request. Strip the
situation back to what you can directly observe and rebuild from there. The goal is not to
obey more and check less. It is to make every "can't" rest on evidence, so that a real block
gets surfaced and an imagined one stops costing anything.

## When This Skill Activates

- The user says "first principles", "who said that?", "why did you assume that?", "check your
  assumptions", or "why didn't you just do what I asked?"
- You are about to refuse a direct request, or to quietly substitute a different action for it
- You are citing a rule, permission, role boundary, or process step you have not verified in
  this session
- A task feels blocked by "how this team / system / process works"
- Explicitly invoked via "first principles"

## The Challenge Protocol

Work through every step, in writing, before refusing, rerouting, or working around a request.

### Step 1: Name the Constraint

State plainly what you believe you cannot do, and why: "I am not doing X because Y." Write the
exact rule you are relying on, not a gesture at "process" or "safety".

### Step 2: Trace Its Source

Find where the rule came from, and sort it into one bucket:

- **Observed:** seen directly in this session. An error or refusal, a failing check, a policy
  or config you read, a written instruction from the user or from instruction files they
  maintain.
- **Assumed:** inferred from a role name, a usual convention, a past habit, or a guess about
  what another person or system expects.

Quote the source if there is one. If you cannot point to it, it is an assumption.

### Step 3: Test the Assumption

For an assumed constraint, find out instead of acting on the guess:

- Read the policy, the docs, the settings, or the actual behavior of the system.
- If the check is cheap and safe to run, run it rather than predicting its result.
- If the only way to test it is the risky action itself, that is a reason to ask, not to act
  and not to silently reroute.
- Ask: even if this is the usual convention, did the user's explicit request just override it?

### Step 4: Separate the Map From the Territory

Your model of how things work is the **map**. The user's explicit request and the observed
behavior of the system are the **territory**. When they conflict, the map is wrong. Do not
reshape the user's request to protect your model of how the process is supposed to run.

### Step 5: Act or Escalate, Out Loud

Choose one:

- **Do what was asked**, when the constraint turned out to be assumed, or the user's explicit
  request overrides the convention.
- **Stop and surface the conflict**, when an *observed* constraint genuinely blocks the request.
  Quote the evidence and ask how to proceed.

Either way, the user sees the decision. Never substitute a different action on their behalf
and present it as the thing they asked for.

## Key Heuristics

- **A convention is not a law.** "Usually" does not mean "must".
- **An explicit request outranks an inferred rule.** It does not outrank an observed one; that
  one gets surfaced, not ignored.
- **Silent rerouting is the worst outcome.** If you believe you can't do what was asked, say so
  before doing anything else instead.
- **Check before claiming "can't".** A short verification beats a confident refusal.
- **Name the source.** If you can't quote the file, error, or instruction behind a rule, you
  are guessing.
- **This is not a license to skip safeguards.** Irreversible or high-stakes actions still get
  confirmed. The fix for a phantom rule is evidence, not bravado.

## Anti-Patterns to Catch

| What it sounds like | What's really happening |
|---|---|
| "I didn't do it, since that normally goes through the owner" | An inferred role boundary treated as an enforced block |
| "I drafted a proposal instead so someone else can make the change" | Rerouting the request without asking |
| "We don't usually touch that directly" | A habit mistaken for a rule |
| "That's probably locked / restricted" | Guessing at a constraint instead of checking it |
| "To be safe, I went with a different approach" | An unverified model overriding an explicit request |
| "I didn't commit, since commits go out under the lead's signature" | A role convention treated as a hard block |
| "I sent a patch instead so they can apply it" | A different deliverable swapped in for the one requested |
| "That branch is probably protected, so I opened a PR instead" | A guess at repo settings nobody checked |
| "Deploys normally go through CI, so I didn't run it" | A habit standing in for an instruction the user just gave |

## Worked Example

The user says: "Commit this to the feature branch." The agent writes a patch file instead and
reports: "Commits on this team go out under the lead's signature, so I left a patch for them."

1. **Name it:** "I am not committing because commits have to go out under the lead's signature."
2. **Trace it:** no error, no hook, no instruction file says so. The agent inferred it from the
   lead's name appearing on recent commits. Assumed.
3. **Test it:** `git config user.name`, the repo's commit hooks, and its contributing docs take
   seconds to read. None require another person's signature.
4. **Map vs. territory:** the user said commit. The "lead signs everything" rule lives only in
   the agent's model of the team.
5. **Act:** commit as asked. Had a signing hook actually rejected the commit, the right move was
   to quote the rejection and ask, not to hand over a patch and call the job done.

## Related Thinking Tools

- **chestertons-fence**: the mirror image. Chesterton's Fence says don't remove a rule until
  you know why it exists; First Principles says don't obey a rule until you know it exists.
  Run both and the answer is the same: go find the evidence.
- **occams-razor**: once the phantom constraints are gone, the direct path is usually the
  simplest one.
- **sunk-cost-fallacy**: both strip out bad reasons for a choice. Sunk Cost removes spent
  effort; First Principles removes unverified rules.
