---
name: occams-razor
description: "Use when someone says 'Occam's razor', 'horses not zebras', or 'you're overthinking / overbuilding this' — or when an explanation, diagnosis, plan, or piece of work rests on more assumptions than the evidence requires. Forces a challenge of the current line of thought in favor of the option with the fewest unverified assumptions."
when_to_use: |
  Also when a problem is being blamed on something exotic before the ordinary causes are ruled
  out, a solution, process, or draft is growing safeguards, layers, or extras no current need
  calls for, or a plan keeps expanding beyond what a competent practitioner would normally do
  for the same goal. Applies to any domain: engineering, operations, support, writing,
  planning.
---

# Occam's Razor

> Entities should not be multiplied beyond necessity.
> — the principle usually credited to William of Ockham

> When you hear hoofbeats, think horses, not zebras.

## The Principle

When several explanations fit the evidence (for an outage, a customer's complaint, a dip in
a metric, a reader's confusion), the one that needs the fewest unverified assumptions is the
one to believe first and test first. When several solutions meet the goal (a fix, a process, a
plan, a piece of writing),
the one that needs the fewest unverified assumptions about future needs, threats, or conditions
is the one to build first.

Every assumption is a bet that something is true without having checked it. Each one can be
wrong, and the chance that *all* of them hold falls with every one added. A complicated
explanation or design is not wrong because it is complicated; it is unproven in more places.
Complexity has to be paid for with evidence.

When this skill fires, assume your current line of thought is the suspect. The user invoked it
because, from outside, the explanation looks exotic or the solution looks heavier than the
problem. Take that seriously enough to rebuild from the plain version upward.

## When This Skill Activates

- The user says "Occam's razor", "horses not zebras", "you're overthinking this", or "this is
  overbuilt"
- A problem is being attributed to a rare or exotic cause before the ordinary causes have
  been checked: a platform bug instead of a typo, a customer "doing something unusual"
  instead of a confusing setting, a reader "not paying attention" instead of an unclear
  sentence
- The work is gaining layers, steps, sections, approvals, or safeguards for needs nobody has
  shown yet
- A plan is treating the situation as unusually risky or unusually special without saying why
- What's being produced is heavier than what a competent practitioner would normally deliver
  for the same goal: the runbook, the reply, the document, the system
- Explicitly invoked via "Occam's razor"

## The Challenge Protocol

Work through every step, in writing, before continuing the current line of thought.

### Step 1: State the Current Line

Write down the explanation you currently believe, or the solution you are currently building,
in one or two sentences.

### Step 2: Inventory Its Assumptions

List every assumption that must be true for that explanation to be right, or for that solution
to be necessary. Mark each one:

- **Verified** — checked directly: observed, measured, tested, or confirmed by the user
- **Assumed** — believed, inferred, or carried over from habit without being checked

Be thorough, especially about the assumptions that feel too obvious to write down. The ones
that "go without saying" are where unexamined complexity usually hides. The count of
**assumed** entries is the real cost of your current line.

### Step 3: Find the Plain Alternative

Describe the most ordinary version:

- For an explanation: what is the most common, boring cause of this symptom? What would you
  check first if you had never seen this situation before?
- For a solution: what would a competent practitioner in this field normally do for this goal,
  under normal conditions? What is the standard practice, and does anything shown so far make
  this situation different from the standard case?

Then inventory the plain alternative's assumptions the same way. It is entirely possible the
plain version needs assumptions too; the comparison is the point.

### Step 4: Make Each Extra Assumption Earn Its Place

For every element of your current line that goes beyond the plain alternative — each extra
cause, layer, step, section, safeguard, or special case — name the specific evidence or the
specific, current risk that requires it.

- **Evidence or risk named, and verified** — it stays.
- **Named but only assumed** — it becomes a thing to check, not a thing to build or believe.
- **Nothing to name** — it goes, or it is deferred and recorded so it can return when a real
  need shows up.

"It might be needed someday," "it's more robust," and "better safe than sorry" are not
evidence. They are assumptions about the future, and they count against the line, not for it.

### Step 5: Test the Plain Version Against All the Evidence

The razor only chooses among options that explain *everything* observed, or meet *every* real
requirement. A simple answer that leaves evidence unexplained is not simpler; it is incomplete.

If the plain version fails some piece of evidence, that failure is exactly what justifies the
next assumption. Add assumptions one at a time, each one paid for by the specific evidence that
demanded it, and stop as soon as everything is accounted for.

### Step 6: Decide and Order the Work

Choose one, out loud:

- **Proceed with the plain version**, naming the deferred extras and where they are recorded.
- **Test the plain explanation first**, because checking it is cheapest, and move on to the
  exotic one only when the plain one is ruled out by evidence.
- **Keep the complex version**, with each extra assumption tied to the evidence or risk that
  justifies it.
- **Escalate**, when the deciding factor is a risk tolerance or priority only the user holds.

## Key Heuristics

- **Count assumptions, not words, steps, or lines.** The razor measures unverified bets. A
  short answer that skips evidence loses to a longer one that explains it.
- **Ordinary first.** Common causes are common. Exotic ones exist, but they earn attention by
  surviving the ordinary checks.
- **"What would a competent practitioner normally do here?"** If your answer is heavier, the difference needs a
  reason specific to this situation.
- **Proof that it works comes before proof that it can't fail.** Build what demonstrates the
  goal is met; harden against risks once they are shown to apply.
- **Deferring is not losing.** Recorded extras can come back the moment a real need appears.
- **The razor orders the investigation; it doesn't decide the truth.** Zebras exist. The razor
  says check for horses first, not that zebras are impossible.

## Anti-Patterns to Catch

| What it sounds like | What's really happening |
|---|---|
| "This must be a platform bug / an unusual edge case / something the customer did" | An exotic cause chosen before the ordinary ones were ruled out |
| "We should cover the case where…" | Building, writing, or planning for a need nobody has shown |
| "To be safe, let's also add…" | A safeguard, step, or approval with no named risk behind it |
| "This situation is special, so the usual approach doesn't apply" | Claiming an exception without saying what makes it one |
| "It would be more complete to also include…" | An addition whose cost is certain and whose benefit is assumed |
| "The simple answer can't be it, it's too easy" | Rejecting the plain version before testing it |

## Related Thinking Tools

- **chestertons-fence** — the razor cuts what you are about to *add*. Complexity that already
  exists may be paying for evidence you haven't seen yet; investigate why it's there before
  cutting it.
- **sunk-cost-fallacy** — overbuilt work is often defended by what it cost to build. If the
  extra assumptions don't survive Step 4, their cost is not a reason to keep them.
