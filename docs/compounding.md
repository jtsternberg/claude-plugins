# Compounding Gotchas

The ledger of expensively-learned rules for this repo. Each unit of work should make
the next one easier: when a review round, correction, or cleanup teaches something
durable, it lands here — and from here it graduates into a mechanical guard.

**Read triggers (all mechanical):** the beads `compounding-ledger` memory
(injected by `bd prime`'s session hooks) points every session here; the
`compounding-preflight` skill scans a change-set against the rule headlines at
review/PR time; the `publish-release` runbook runs that scan at ship time.

**Write gate** (apply at write time — do not rely on authors re-reading this):
- The rule must be **repeatable**, not a one-time incident. One data point is an
  example; two is an entry.
- **Provenance is mandatory.** Every entry cites where it was learned (beads id,
  PR, or commit). No reference, no entry.
- Format is fixed: one **bold imperative headline** (greppable — this is what
  preflight matches), then at most three sentences: the failure it prevents and how
  to catch it. Nuance beyond that goes in the referenced record, not here.
- Write it as if it had always been true — no history, no narration, no past tense.
- **Graduate and prune.** When an entry becomes a test/canary/drift-check, replace
  its catch text with a pointer to the guard. At each release, sweep for entries the
  change-set made obsolete and delete them. This file must not only grow.

## Docs & skills

- **A doc must never describe a mechanism the code no longer has.** The hotline
  README taught a replaced transport 140 lines below the paragraph describing the
  real one. When a mechanism changes, grep the plugin's `*.md` and script
  headers/`--help` text for the old mechanism's nouns before closing the change-set.
  (claude-plugins-zrq1)
- **Script headers and `--help` output are documentation.** A header describing a
  dead mode misleads whoever runs the script, at README severity. Same grep as
  above — it's why the sweep includes `scripts/`. (claude-plugins-zrq1, b53cf1e)
- **Verify a load-time `!` block under `--permission-mode default`, never bypass.** A
  block the gate refuses, or one that exits non-zero, replaces the whole skill with an
  error, and bypass hides both: 13 of 19 such skills failed this way. Rule and recipe:
  CLAUDE.md "Load-time `!` blocks"; check with `scripts/probe-bang-blocks.sh`.
  (claude-plugins-6ri5)
- **Write rules as if they had always been true.** "No longer", "used to",
  "previously" force readers to learn the history before the rule. Grep changed
  docs for those phrases before committing. (claude-plugins-zrq1)
- **A published skill addresses whoever runs it, never a named person.** Every plugin
  here installs onto someone else's machine, so a name or a `he`/`his` sends the agent
  looking for a person who is not there — no-meat-proxy shipped to a public directory
  naming one operator five times, and three more skills still do. `tests/skill-voice.test.mjs`
  fails on any new one; say "the user" or "you", and they/them where a pronoun is
  unavoidable. (claude-plugins-dw67, cc6a3a4)
- **A doc's examples must pass the flags the mechanism requires.** The dial skill's
  only session-ID example omitted `--resume`, so every agent that copied it dialed a
  fresh callee into the right repo and relayed an answer invented by a brain that had
  never seen that conversation — with `status: connected` and empty `.fallbacks`,
  nothing looked wrong. When a flag is what makes an invocation mean what the prose
  says, grep the examples for it before closing the change-set.
  (claude-plugins-oqvt, hotline 0.34.1)
- **Pair every prohibition with its recovery action.** "Do NOT re-dial" without
  "read pending_paste.md, surface stage deliver" leaves the reader with nothing to
  do. (claude-plugins-zrq1)
- **An error hint must point at the doc section that handles that error.** Two
  deliver-stage hints pointed at the boot section, which never mentioned the
  surviving payload copy. When adding a hint, open the section it names and confirm
  it covers this failure. (claude-plugins-xick, round 2 #10)
- **A refusal names the missing capability, not a phase.** hotline refused herdr's
  side placement and its conference mode as "Phase 3 = attach" for two things herdr
  could already do, and the phase label made a wrong premise look scheduled rather
  than checkable, so two phases shipped without anyone re-testing it. When writing a
  refusal, name the feature nobody has built or the open question that gates it; a
  phase label is honest only when a phase actually gates the work.
  (claude-plugins-7wze.8, jtsternberg/claude-plugins#22, design doc §12)
- **A fix to one skill's step sweeps every skill with the same step shape, not the
  same text.** A walkthrough page drafted only in thinking reached `AskUserQuestion`
  with no text block, and qa-walkthrough-pr's explain-then-verdict step fails the same
  way while sharing none of its wording, so a grep for the fixed sentence finds nothing.
  A skill that follows another by reference (pr-merge-review) inherits the fix; one that
  copies the shape does not — name the shape ("content, then a question tool") and check
  each sibling for it. (9244788; the stance-lockstep set in AGENTS.md is the same failure)
- **Cleanup of a shared-namespace artifact belongs to code, never to the agent's
  prose steps.** The dial skill told callers `rm -rf "$CALL_DIR"`, but the variable
  dies between tool calls: callers either skipped it (296 abandoned dirs) or, holding
  a batch of random `mktemp` names, reached for `rm -rf /tmp/hotline-call-*`, which
  targets every session's in-flight calls. When an artifact lives in a machine-wide
  namespace, let the code that created it reap it behind a safety floor (age,
  owner stamp), and tell the agent to leave it. (claude-plugins-tlxg)

## Verification

- **Do not infer a Codex session's host from its tool-shell environment alone.**
  Codex tool-shell environment policy can filter host variables such as `HERDR_*`,
  making a hosted session appear unhosted; verify against an independent host record.
  (claude-plugins-c7dj)
- **Exit codes and RPC acks are not delivery proof.** A transport can report
  success past failed chunks; confirm from the receiving side (transcript,
  on-screen state). (claude-plugins-jtti, -gxar)
- **Every delivery-path change gets a live end-to-end smoke.** Stubs are necessary,
  not sufficient — live runs caught symlinked-cwd transcript encoding and stray
  CLI stdout corrupting captured JSON, both invisible to every stub.
  (claude-plugins-xick)
- **Verifiers enumerate every terminal shape, or match a nonce instead.** Counting
  only user turns reads a landed-but-queued paste as lost; a shape whitelist missed
  the third shape a live run produced. A per-delivery nonce matched anywhere in the
  *transcript* beats a whitelist — on a *screen* it is weaker, see the next entry.
  (claude-plugins-gxar, -xick)
- **On a rendered screen, a marker proves arrival; only its position proves
  submission.** The nonce or a `[Pasted text` placeholder on the live input-box line
  is a payload still WAITING for its Enter, and confirming delivery on it left work
  orders parked while the caller waited out a 30-minute budget. Scope screen-side
  acceptances to the text outside the input box, deriving the box from the one helper
  that owns it (`input_box_content`) — the sole exception being a marker the TUI draws
  as a PLACEHOLDER, which proves the input value is empty and so cannot be a parked
  payload. (claude-plugins-fkgv, -y4rl, -ff6g)
- **Order confirmation tiers so the negative reading is tested first.** When two
  tiers can read the same signal and reach opposite verdicts, whichever runs first
  wins — so a tier concluding "delivered" placed ahead of one concluding "arrived but
  never submitted" makes the second unreachable and its recovery dead code. Put the
  refusing/negative classifier first and let confirmation run only where it declines.
  (claude-plugins-fkgv, -y4rl)
- **Live smokes use real-sized payloads.** A smoke with a toy payload proves the
  toy: 300-byte test payloads sailed under Claude Code's 800-char/3-line paste
  collapse while every real work order crossed it, shipping a silent
  protocol-drop. Size smoke inputs like production inputs — or above.
  (claude-plugins-pmgb)
- **When two states are byte-identical in text, find a styled source before inventing
  a heuristic.** A plain-text terminal read erases the attribute distinguishing a
  placeholder from typed input, and shape-matching the placeholder covered one of its
  three strings; cmux's `terminal.replay` grid carries `faint`/`inverse` per span and
  answers it outright. Ask what the renderer knows that the text dropped — and gate
  the reader on the capability, failing closed to the text behavior.
  (claude-plugins-ff6g)
- **When one observation supports two opposite verdicts, open a window or write a
  resumable marker — never convert it to a terminal verdict on sight.** An
  intervening human prompt in a callee's session is either a reassignment or a
  redirect of the same order, and a waiter's expired budget is a fact about the
  waiter, not the call; verdict-on-sight reports failure on calls that then
  complete unheard. Wait (bounded) for the evidence only the other side can
  produce — e.g. the callee's next nonce-stamped STATUS — and let that decide.
  Apply it in every transport branch that reads the same observation: the window
  shipped for cmux only, and herdr (every `--remote` call) kept exiting on sight.
  (claude-plugins-mrpi, -tyaj, -hf8y)
- **A waiter gives each way a callee stops without answering its own exit, never the
  timeout.** A callee parked on a human prompt, or whose turn died on an API error,
  reads as a long turn, so the wait spends its whole budget and reports a timeout a
  resume could have fixed in seconds. Classify from what the callee's side shows —
  settled state, an error row read twice, transcript and subagent growth — and give
  each a distinct resumable exit (hotline's wait: 5 blocked, 6 stalled, 9 a STATUS
  word the dial never declared). (be408ca, claude-plugins-vw0f, #42, 9428d2a)
- **Accept/reject guards get one fixture per direction.** A recency check tested
  only against stale markers silently asserts the false-negative bug, and a
  parked-payload retry fixtured only where screen confirmation already failed let the
  screen confirm the parked payload for another two days. Every fixture in a suite
  sharing one precondition (a baseline that already carries the marker, say) is the
  tell that a direction is missing. (claude-plugins-xick round 2 #1, -y4rl)
- **cmux substitutes a target for a missing or unparseable one instead of failing, so
  hard-fail on an empty handle and echo-verify every RPC target.** Which target it
  substitutes depends on the path, and both readings are live: a CLI verb falls back to
  the `$CMUX_*_ID` env vars, so `cmux send --surface ""` types into **the caller's own
  surface** — four incidents, three into a bystander's live REPL and one into the
  operator's input box mid-conversation — while a malformed `cmux rpc` (camelCase param
  keys, silently dropped) resolves against the **focused** surface and returns `ok:true`
  carrying its grid. Refuse the call yourself before cmux can substitute anything
  (`cmux_handle_ok` in `plugins/hotline/scripts/repl-state.sh`), send snake_case params
  only, and compare the echoed `result.surface_id` against what you asked for — a wrong
  answer arrives as a successful one, and `surface.input_sent` carries that field for
  every `send`. (claude-plugins-r465.7, -r465.9, -99nu)
- **Pin the container on every cmux pane/surface call, and address the target by
  UUID.** `cmux` resolves a target *inside* a workspace context that defaults to the
  caller's inherited `$CMUX_WORKSPACE_ID`, and that scoping binds a UUID exactly as it
  binds a positional `pane:N`: an out-of-context ref answers `not_found: Workspace not
  found`, an out-of-context UUID `not_found: Pane not found`. `--workspace`/`--window`
  are what make the call resolve at all; the UUID is what keeps it pointed at the same
  thing, since refs renumber between the snapshot and the call. Enumerate with
  `--id-format both` — without it every `.id` is null, so you *cannot* target correctly
  — and take each container's `.id` from that same snapshot. It binds `close-surface`
  too, where three call sites passed `--surface` alone under `|| true`, so each reap
  silently no-op'd and leaked the surface with no trace anywhere: a cleanup close
  reports its failure into the call dir rather than swallowing it. Guarded by
  `plugins/cmux-cli/tests/side-surface-scope_test.sh` and, for the close verb,
  `cmux_close_surface_scoped`'s cases in `plugins/hotline/tests/`
  (`cmux-call-async_test.sh`, `wait-for-response_test.sh`).
  (claude-plugins-xysx, -qyj1, -5k43)
- **Read a cmux screen with `--scrollback --lines N`; a bare read may only measure
  the pane** (`cmux_screen_rows`), never feed a content decision — bare reads follow
  the user's scroll. Guards enforce this in `plugins/hotline/tests/`
  (`surface-placement_test.sh`, `wait-for-cmux_test.sh`,
  `cmux-reuse-surface_test.sh`) and `plugins/cmux-cli/tests/`
  (`surface-ready-hygiene_test.sh`). Two facts no guard can teach a new author:
  `terminal.replay` is scroll-immune only with `anchor:"screen"`, and its
  `scrolled_rows` is structurally always 0 — it can never detect scroll for you.
  (claude-plugins-r465.5, -r465.6, -r465.1)
- **Never attach a PTY by focusing it.** `cmux send` attaches a surface's PTY lazily
  on first send, so `cmux focus-pane` and `--focus true` buy ~0.1s and cost the user's
  input line: three of their keystrokes arriving ahead of a launch command made a
  callee's shell run `rkebash /tmp/…` and burned the caller's whole 60s boot budget.
  Create everything `--focus false`, probe with a send, and clear the shared input
  line with a raw Ctrl-U (`$'\025'`) before any command you need to arrive intact.
  (claude-plugins-r465.4, -r465.7, -r465.2, -r465.3)
- **A readiness wait must poll the thing its own first action makes possible.** A loop
  that waited for `read-screen` to return anything could never succeed under
  `--focus false`, because nothing had sent yet and there was no tty to read — it
  burned its full budget and proceeded blind on every call. When flipping a flag
  changes what attaches a resource, re-derive the wait's signal instead of keeping it.
  (claude-plugins-r465.4, -r465.2)
- **Gate a first write on the ready state being drawn, never on a blocking state being
  absent.** herdr reports an agent interactive-ready while a startup dialog takes
  keystrokes, and Codex draws its hooks-review dialog seconds after that report — so a
  one-shot "no dialog on screen" read passes and the opening Enter answers the
  dialog. Poll for the composer; refuse on a known dialog. (claude-plugins-59ry, 550f150)
- **A probe answers only about the one thing it varied.** Two trust-dialog verdicts
  came from probes that differed from the claim in a second way: a `git init` dir
  under a trusted parent read as "trust does not inherit from a *directory*", and a
  worktree of an already-trusted repo read as "`--dangerously-skip-permissions`
  bypasses the trust dialog". Run the negative arm — prove the environment can still
  produce the gate — before a "no gate" reading becomes a rule.
  (claude-plugins-2w55, -yzr6)
- **A sweep that reports zero matches is only clean once it is proved able to
  match.** On macOS `/tmp` is a symlink, so `find /tmp -maxdepth 1` descends nothing
  and answers "clean" over 291 real files — as does an unquoted `$FILES` list in a
  `for` loop under zsh, which is one word, not a list. Give every scan a positive
  control it must hit before reading a zero as a result; for a symlinked directory
  that control is the trailing slash, `find /tmp/`. Capture any diff you grep with
  `git diff --no-color` — the flag belongs AFTER the subcommand, and `-c color.ui=never`
  does not suppress it on a machine whose `~/.gitconfig` sets `color.diff=always`, which
  this one does — and quote every `--include` glob, since ANSI escapes in the captured
  text and zsh's expansion of a bare glob each silence a grep without failing it. A
  `grep` that is really `ugrep` ignores `--include` quoted or not, warning and then
  searching the whole tree. (claude-plugins-qq9f, claude-plugins-vagi, 050619c,
  claude-plugins-zaus)
- **A fact handed to an implementer carries whether it was verified in the code or
  only in a doc.** A SKILL.md read as the authority produced "there is no
  character-limit flag anywhere in session tools" while `--max-chars` sat in
  `scripts/export-session.mjs` and the plugin README, and the correction then
  overclaimed that flag's shedding behavior from the same doc-level reading rather
  than from `format.mjs`. Label each fact with the file that proves it, and read the
  implementation for any fact an implementer will build a bound or a guarantee on.
  (fe785d3, fac5f2b, 88461ff)
- **Check a local model is present before calling it, and size every timeout around
  it from a measured cold load on a busy machine.** Availability is a question the
  host answers outright (`ollama list`, `/api/tags`); inferring it from a timeout
  costs the whole wait when the model is absent, and a timeout tuned on an idle box
  fires on a loaded one. A silent fallback hides both, so probe with the model
  renamed to a missing one and again under load before trusting it. (698c6c2,
  c1791b3: a 500ms list read skipped the tev1 judge at load average 350; a cold
  tev1:4b load took 38.8s)

## Code shape

- **Compare lookup roots and their hits by resolved path, because aliased roots are the
  common case.** A second Claude account's `projects/` is routinely a symlink to the
  first's. So an ambiguity check that compares spellings refuses every real session, and
  a scan over both roots lists each item twice. Resolve with `cd -P` or `realpathSync`
  before comparing. `plugins/hotline/tests/claude-config-dirs_test.sh` pins both cases.
  (9a2101e, hotline 0.51.0)
- **Extract the helper the moment a second caller appears.** The repo contract for
  this is CLAUDE.md § "Sharing Code or Docs Between Sibling Skills" and § "The
  parser drift guard" — this entry adds only the evidence that it keeps happening:
  after both sections existed, nonce injection still grew three copies and a bug fix
  had to land in two of them. (claude-plugins-xick, 279f98e)
- **A recorded pid names our process only once its command line says so.** A pid
  file outlives reboots, crashes, and its own process, so `kill -0` alone lets a
  recycled pid read as live — and a later `kill` signals a bystander. Match
  `ps -p <pid> -o command=` against the expected script before trusting or
  signalling it. (1350ac7, claude-plugins-e3ix)
- **A signal carried by a file's ABSENCE can mean exactly one thing; the moment it
  must mean two, give it a name.** hotline's call dir inferred the cmux sub-mode from
  which host-handle file existed, so `no surface_ref.txt` meant "this degraded",
  "poll and close the workspace" AND "there is nothing for a follow-up to reuse" —
  and recording the one handle a detached callee needed would have silenced the other
  two, which is why every follow-up into a detached callee opened another tab. The
  backend signal one layer up had already outgrown the same inference and become
  `transport.txt`; when a second reader wants a different answer from one absence,
  write the fact to its own file and give both readers the same function to read it.
  (claude-plugins-zaus, -r6jj)
- **A locally-scoped resolver is wrong across a wire in both directions.**
  `resolve-workspace.sh` validates a path with `realpath`, reverse-looks-up the local
  session cache and consults the local dirmap — so given a `--remote` target it either
  refuses a good dial ("Path does not exist") or, when a same-named directory happens
  to exist here, resolves the LOCAL one and dials a callee into the wrong tree. The
  transcript reader is the same shape one layer down: Claude Code encodes the cwd it
  RESOLVED, so a `$HOME` or a realpath taken from here names a file the callee never
  wrote — and canonicalizing on the wrong side also stops the cache key matching the
  `cwd.txt` the launcher wrote, after which every follow-up starts a second callee.
  When a transport gains a remote mode, list every step that reads the filesystem, the
  environment or a local index, and re-ask each of them on the far side.
  (claude-plugins-7wze.8, claude-plugins-7wze.10, 2a4cc64)
- **Guard a `read` that consumes a lookup: under `set -e`, empty input is fatal.**
  `IFS=$'\t' read -r a b c < <(jq …)` returns 1 when the lookup matches nothing, and
  `set -euo pipefail` turns that into an exit before any output — so a script that
  meant to *degrade* to a fallback aborts the whole call instead, silently and with
  no diagnostic. Append `|| true` where the fallback must run, and make a missing
  required handle a loud non-zero exit rather than reporting success with null IDs.
  The opener now validates creation UUIDs directly; scoped close lookup coverage
  remains in `plugins/hotline/tests/`.
  **This entry named two sites and only one was fixed**, for months: cmux echoes an
  `OK surface:N` that a following `tree` does not resolve, so the unguarded read in
  `open-side-surface.sh` aborted with rc=1 and *both* output streams empty, taking
  every cmux-transport hotline dial with it and orphaning a surface per attempt. An
  entry that names N sites is a liability until all N are changed — fix them in the
  same change-set, or name the unfixed one as its own bead.
  (claude-plugins-h2et, -99nu, 238a67f)
- **A wrapped CLI's chatter stays out of every captured JSON.** `gws` prints
  "Using keyring backend" to stderr and hotline hit the same class from stdout, so
  a `2>&1` capture yields a file that looks fine and fails every parse downstream.
  Keep the streams separate and slice from the first `{` before parsing; save the
  raw response to a file rather than piping straight into `jq`, so a bad response
  is still readable. (claude-plugins-xick, 0affe5f)
- **Argv is a size limit, not just a leak surface — and the binding limit is
  per-argument.** `ARG_MAX` is the famous number (1,048,576 on macOS) but Linux caps
  a *single* argument at `MAX_ARG_STRLEN` = 32 pages = 131,072 however large
  `ARG_MAX` is, so a payload that passes locally at 445KB dies on the ubuntu runner;
  either way the kernel says only "argument list too long". Route any request body
  that scales with user input through a file upload, choose the threshold from the
  smaller limit, and gate on measured size rather than on the flag you think implies
  bigness. (0affe5f, claude-plugins-dekq)
- **Payloads ride files or stdin, never argv or env; a CLI with no such form gets
  its exposure narrowed, not excused.** argv is `ps`-visible to every local user for
  the process lifetime, and herdr 0.8.0 accepts a prompt only as
  `agent prompt <TEXT>` / `pane send-text <TEXT>` — so hotline's local herdr delivery
  confines the payload to that one short-lived process, and a hop to another box puts
  it back on stdin (a fixed remote `herdr agent prompt <name> "$(cat)"` with the file
  on ssh's stdin), because the LOCAL ssh's argv is one more place it must not appear.
  Guard: the hotline suites assert a sentinel never appears in recorded argv, and
  `herdr-transport-delivery_test.sh` pins the local exposure to that single
  invocation (§ 3) and `herdr-transport-remote_test.sh` the remote form to stdin
  (§ 9) — copy all three for new launchers.
  (claude-plugins-86ka, claude-plugins-bwu1)
- **Each constant has one source; docs point at it rather than restating it.** A
  box-wait "default 60" documented in two files was hardcoded 20 at both call
  sites. Where a doc must state a fact, a string canary asserts agreement — see
  `newline-submit-docs_test.sh`, `tests/inventory-counts.test.mjs` for the plugin
  counts README and the compatibility guide quote from the catalogs, and
  `plugins/codex/tests/compatibility.test.mjs` for the explicit-only policy doc's
  counts and per-skill rows against the auditor that derives them.
  (claude-plugins-xick, round 2 #6, f4c353e, 6477176)
- **A summary-line budget is not a detail budget.** `reason_of`'s 300-character cut
  belongs to a `fallbacks` line summarizing a call that SUCCEEDED, and reusing it for
  the `emit_error` detail severs the recovery half off refusals that run ~450
  characters, leaving the reader of a failed dial nothing to act on. `cmux-call.sh`
  had already split the two by hand (160 for the send-failure summary, 500 for the
  delivery detail) without sharing the split, which is how dial.sh's detail reader
  inherited the summary's bound. Give each reader its own bound, sized from the
  longest string its producer can emit — `reason_full` is dial.sh's unbounded one.
  (claude-plugins-e3xr, 07ca971)
- **Record state before the step that can fail — and unwind it on the failure
  path.** An undelivered conference left a live REPL no cache knew about, so the next
  dial opened a second one; the same record, written at boot-confirm and left in
  place through a refused delivery, names a callee that never received the opening
  prompt, so the re-dial the error asks for arrives as a follow-up into a dead agent.
  If a record's inputs exist before the risky step, write the record first, then give
  every failure path below it an explicit unwind (`session-cache.sh forget`) and
  check that a reshaped retry reaches it too.
  (claude-plugins-xick round 2 #4, claude-plugins-63om, 07ca971)
- **Publish what a consumer reads before the marker it polls, and acknowledge only
  what persisted.** hotline's waiter touched `done` before merging notes into
  `response.json`, so a caller that waits on `done` and then reads the file missed
  them. It also counted notes as relayed by array length, so a note it printed but
  failed to save marked a different, later note as shown. Write every artifact
  first, the completion marker last. Record acknowledgment by key, only for items
  the consumer could actually see. A "new since X" cursor follows the same rule:
  listen-slack's baseline moved to the agent's own ack and silently dropped a reply
  sent before it, so a cursor advances only on what was delivered, never on the
  reader's own writes. (claude-plugins-gnnt, jtsternberg/claude-plugins#59,
  jtsternberg/claude-plugins#61)
- **Every Drive v3 file call carries `supportsAllDrives=true`; `files.export` and
  the Docs API do not.** The gws rung of the gws skills omitted it on
  `files.create/get/update`, so shared-drive folders and docs 404'd as "File not
  found" while the ADC rung — which already had the flag — worked; the same gap, one
  rung apart. When adding a Drive v3 file call to these skills put the flag in its
  `--params`, but leave it off `files.export` and `documents.get/batchUpdate`, which
  resolve shared-drive docs without it (verified live). (claude-plugins-wxh2, ddbb035)
- **A timer that must reach a `cmuxOnly` socket wakes an in-pane agent turn, never
  an external process.** cmux's default `cmuxOnly` mode refuses any process without
  cmux ancestry, so a `launchd`/`cron`/`at` job or a cloud routine fires but cannot
  drive cmux — the launchctl-into-cmux attempt died exactly here. Schedule the
  delivery from the agent's own in-session wait so the send runs from a descendant of
  cmux; the `until` skill (`delayed-work`) owns that wait — background Bash on Claude,
  a capability-detected same-thread `codex queue` timer on Codex (see `until`);
  the detached timer only enqueues, and the resumed cmux-resident agent sends. Do not mistake an accepted persistence
  option for a guarantee: Claude Code 2.1.272 accepts `persistent: true` while retaining
  a 30-minute `Monitor` cap. (claude-plugins-o4us, claude-plugins-33ct, 0005347)
- **A Codex thread id is valid only inside the `CODEX_HOME` that owns its rollout; pin
  that home before anything acts on the thread later.** One machine runs several homes
  (`~/.codex`, `~/.codex-work`), each with its own daemon and thread store, so a resume
  or queue that inherits the wrong home fails with `no rollout found` (queue exits 1 in
  under half a second). Resolve the owning home from `sessions/**/rollout-*-<id>.jsonl`
  at arm/dial time, refuse on none or several, and pass it explicitly.
  (d3cb65b, delayed-work 0.3.1 `codex_timer.py`)
- **A wall-clock wait polls the clock; one long `sleep` fires late by however long the
  machine slept.** `sleep 11280` does not advance while the lid is shut, and it is the
  form an agent reaches for first — a baseline agent asked to fire at 9:05pm proposed
  `sleep $((target - now))` unprompted. Compare `date +%s` against a fixed epoch target
  in a loop; the guard is the string canary in
  `plugins/delayed-work/tests/skills-layout.test.mjs`, which pins that loop in `until`'s
  SKILL.md. (claude-plugins-erak, 0005347)
- **A frozen process is not a clock: offer wakefulness as an explicit opt-in, keep it in
  its own command, and say the lid stays open.** System sleep stops a poll loop exactly
  as it stops one long `sleep`, so a target crossed while the machine sleeps fires on
  wake rather than on time. Run a separate backgrounded
  `caffeinate -ims -t <seconds-to-target+margin>` only for an explicit invocation flag,
  never by wrapping the watcher in `caffeinate … sh -c '…'`; `caffeinate` cannot override
  a closed lid. (delayed-work 0.1.3, green-pass REFACTOR 1-2, claude-plugins-qxp7)

- **A list of live OS handles must shrink as they die, or cleanup broadcasts to bystanders.**
  `tests/run-all.sh`'s `ACTIVE_PIDS` only ever appended; its sole reset ran after the
  whole queue drained, so an interrupt sent `kill -TERM/-KILL -- "-$pid"` — process
  *groups*, by number — for every suite the run had ever launched. pids recycle inside
  one run: ~502/s measured here, ~70,000 over a 145s run against a 99,999 ceiling, with
  wrap observed directly, so a late Ctrl-C can kill a group now owned by a shell, an
  editor, or another agent session (proven against a `setsid`'d decoy, `rc=-15`). A
  batch scheduler hid this by holding <=4 pids at a time; a work queue holds every pid
  it ever launched. Track liveness per slot and drop the entry on reap.
  (claude-plugins-929u, 903b9fd)
- **A hand-maintained ordering hint can outgrow the queue it reorders, and the consumer
  hangs instead of complaining.** `build_run_order` appended one index per `SLOW_FIRST`
  match with no duplicate guard, so one duplicated word made the order longer than the
  task count; the launch loop stopped at `next < TASK_COUNT`, the tail index never
  launched, replay blocked on its missing status, and the runner `sleep 0.1`'d forever
  with no diagnostic — exit 124 in CI, a job burning its whole timeout after four lines
  of output. The comment above that list invites hand-editing it. When a producer builds
  an index list a consumer treats as a permutation, assert the lengths agree and fail
  loudly; a silent hang is the worst failure available. (claude-plugins-929u, 903b9fd)

## Testing

- **Call GNU `stat -c` before BSD `stat -f` — in tests and shipped scripts alike.**
  On Linux `stat -f` is `--file-system` and prints a filesystem dump whether or not
  it then exits non-zero, so `$(stat -f … || stat -c …)` captures that dump (alone,
  or ahead of the fallback's output) and mode checks or mtime arithmetic break.
  Grep for any `stat -f` ahead of its `stat -c`; an `if/else` that reassigns the
  variable in its fallback branch is safe. (289ef4a, fcad216)
- **An injectable delay keeps its shipped default under test, and patience is
  asserted on the exit path rather than the stopwatch.** Collapsing a poller's sleep
  for speed makes every wall-clock assertion vacuous and hides a `0` default that
  would spin-loop in production. Give the env var one case that runs with it unset,
  and prove "waited the whole budget" from the timeout branch's own message, which
  the early-give-up branch cannot produce. (claude-plugins-fhn3)
- **A case that expects a failure asserts the failure it means, not just that one
  happened.** A refused setup or a patient timeout satisfies "delivered:false" or a
  bare `grep "input box"` as well as the gate under test does: two stale-marker cases
  passed on a stub socket that never bound, and a fast-fail case passed by waiting out
  its whole budget. Match the text only the intended branch writes, and treat a case
  that is suddenly slow as one that may be taking the wrong exit. (claude-plugins-yd0z,
  jtsternberg/claude-plugins#60)
- **A count guard is derived from the tree, or it is a mask.** A hardcoded
  expected-count check the tree has outgrown fails before every check behind it: the
  50-skill guard in `compare-skill-descriptions.mjs` hid a 21-skill-stale proposals
  file, and the 60-skill guard in `measure-skill-descriptions.sh` suppressed the
  report it was protecting. Derive the count, or drop the guard and let the report
  state the number. (claude-plugins-nwtk, -lvj0)
- **A leak check matches its own artifact, not a count of a shared namespace.**
  `dial_wrapper-delivery_test.sh` compared `ls /tmp/hotline-prompt-* | wc -l` before and after
  a dial, and `/tmp` is machine-global, so any other hotline session dialing inside
  that window pushed the count up and failed the assertion — three times over. Stamp
  the artifact with something only this run can produce (`$$` in the payload) and
  grep for that, so a survivor bearing it is a real leak and nothing else can be
  mistaken for one. This is the count guard above one layer out: a count standing in
  for the thing you actually mean. (claude-plugins-iyau, claude-plugins-nwtk,
  07ca971)
- **Every path a suite writes resolves under a per-run dir; a fixed machine-global
  path races the sibling shards the runner executes concurrently.** Splitting one
  suite into shards made `/tmp/claude-session-<pid>` a shared file, and a pid
  collision between two dial_wrapper shards failed CI. When a script hardcodes such a
  path, give it a dir knob defaulting to the production path and point every harness
  at its own `mktemp -d` (`HOTLINE_SESSION_CACHE_DIR`). (#27 CI run 36729320619,
  5162c06)
- **A suite never reads or writes the developer's real HOME, account dirs or
  settings; it gets them from the scratch env run-all builds.** Suites run inside live
  sessions, so an inherited `CLAUDE_CONFIG_DIR` both failed hotline suites on a
  second-account box and let a runway case write hooks into the real settings, which
  blocked every prompt once its tmp dir was gone. `run_task` gives every suite a fresh
  HOME (opt out only with a reported `run-all: real-home` line), and the run fails if
  any real `~/.claude*`/`~/.codex*` config changed. (PR #55)
- **A suite is not green until it is green on Linux.** The ubuntu runner is the
  only Linux check, and a macOS-green suite hid a red CI for the entire
  terminal.paste rework — portability bugs (BSD-only `stat`, `getppid` reparenting
  under command substitution) surface only there. Read the CI conclusion for a
  change, not just local output. (289ef4a, ad10bbf)
  It cuts the other way too, with its own mechanism: macOS hands a suite a 48-byte
  `$TMPDIR` against AF_UNIX's 104-byte cap, so a descriptive sandbox or case name
  makes a socket-stub suite fail on macOS while CI's `/tmp` stays green. Keep those
  names short; `socket_stub_start` says so out loud when a path is over.
  (claude-plugins-ai7s, cmux-reuse-surface_test.sh:1068)
  The same root surprises path comparisons: macOS hands back a *symlinked*
  `$TMPDIR` while git reports worktree paths physically, so a fixture that compares
  a `mktemp -d` path against `git worktree list` matches nothing, and its assertions
  read as absent rather than wrong — on macOS only, where CI cannot see it. Take the
  physical path once: `TMP="$(cd "$(mktemp -d)" && pwd -P)"`.
  (5768623, git-tree/tests/repo_cleanup_triage_test.sh)
- **Derive a stub's payload shapes from a real capture, never from the doc or from
  imagination.** Invented shapes make a suite agree with itself: three bugs in the
  cmux-events reader survived 30 green stub-driven cases and a full set of positive
  controls, and all three were found by the first read-only call against real cmux —
  `--snapshot --no-ack` returns nothing because the ack is the whole output, and
  `payload.session_id` is a `cmux-feed-v1:<base64>:<base64>` composite that no
  equality test against a bare uuid can match and that must never be passed on to a
  caller. Capture a replay (`cmux events --after 0 … | jq`), build the fixtures from
  those frames, and re-check any field a doc calls "exact" AT and ABOVE its stated
  cap — before cmux 0.65.0 `message_length` was capped at 240 and had been
  generalized as character-exact from two samples of 119 and 43. (claude-plugins-056z)
- **A fixture has to model the state the bug destroys, not a milder version of it.** A
  "user has scrolled up" screen that still rendered the input box left every
  box-shaped gate working, so no test could have caught the reads that followed the
  scroll; a stub that drew the box ABOVE the transcript instead of below it hid the
  same thing. Write the fixture from what the real surface looks like in that state,
  then check that at least one existing assertion changes verdict because of it.
  (claude-plugins-r465.8)
- **A stub screen may only draw frames the real program can render.** An impossible
  frame makes a whole class of bugs untestable: hotline's cmux stub echoed pasted
  bytes BELOW the input box, which claude never draws, so it hid every
  bottom-of-screen gate bug and broke 31 cases the moment a correct fix landed. Prove
  a fixture change is neutral by running the suite at the prior commit with only the
  fixture overlaid, in both orderings (180/180). (claude-plugins-r465, 8c04c1d)
  The same rule reaches a fixture's AMBIENT state, not only what it draws: a
  same-machine stub for a REMOTE transport shares `$HOME`, the filesystem and the
  caller's environment with the local side, so "ask the far box for its `$HOME`" and
  "assume the caller's" are indistinguishable and a mutation deleting the hop passes.
  Give the simulated far side its own value for every dimension under test, and
  withhold from the environment whatever the code is meant to read from a file.
  (claude-plugins-7wze.8, 2a4cc64)

  A fourth dimension is the fixture's TOPOLOGY — how the subject sits relative to
  everything else. A hotline callee in a DETACHED placement gets its own cmux
  workspace, so counting a callee's submitted turns by `workspace_id` and counting
  them by `session_id`+`surface_id` return the same answer there; on the DEFAULT
  side placement, where caller and callee share one workspace, the workspace-scoped
  count returns 2 for a clean single-turn delivery. Measured on two real dials, and
  the reason a smoke that exercises only the isolating topology can bless a scoping
  that is wrong everywhere else: put the subject in the CROWDED topology, and pin
  the disagreement between the right and the cheap implementation as its own case
  (`events-primitives_test.sh` § 7c). (claude-plugins-056z, f302a5c)

  The third dimension is the stub's LIFETIME. A stub that has already exited cannot
  exhibit a hazard that only exists while the real program is still running: one that
  `cat`s a finished file can never hold a reader up or take a SIGPIPE, and one that
  sleeps a fixed time instead of honouring `--timeout` turns its own nap into a fake
  overrun. Three cases guarding the cmux-events reader passed with every guard removed
  until the stub streamed and stayed open for its window.
  (claude-plugins-056z, a5c775b)
- **SIGINT to a backgrounded process is a no-op, so "test the Ctrl-C path" needs job
  control and a group signal.** A background job of a shell without job control inherits
  SIGINT *ignored*, and a later `trap ... INT` cannot reclaim it — a probe that
  `kill -INT`'d a runner started with `&` left it and both grandchildren alive for
  minutes, reading as "interrupt cleanup is broken". A terminal Ctrl-C signals the
  foreground process *group* of a shell where job control is in effect, so reproduce it
  with `set -m` (or `os.setsid`) plus `kill -INT -$pgid`. The pre-existing termination
  test used SIGTERM to sidestep exactly this, which is why nothing caught the real
  interrupt defect. (claude-plugins-929u, 903b9fd)
- **When a script grows a new harness-detection env marker, every suite asserting
  its branches scrubs that marker from the caller's live harness.** A live session
  exports its markers (`CLAUDE_CODE_SESSION_ID`, and now `PI_SESSION_ID`) into every
  bash call a suite spawns, so the caller's harness — not the fixture — decides the
  branch, and marker-driven cases pass on one machine and fail on another. Grep a
  changed suite for the new marker and `unset` it at the top (or in the suite's
  `run_clean`-style env scrubber) the moment the script learns to read it.
  (handoff Pi support, claude-plugins-okr8; the pre-existing `run_clean` in
  `plugins/handoff/tests/generate-command_test.sh` is the same leak, caught for
  the Claude/Codex markers)

## Process

- **A suite that can skip must be satisfiable, and skip counts get read.** Owned by
  CLAUDE.md § Testing — kept here as a headline only so the
  preflight scans for it; the rule text lives there, not here.
- **A refresh command that can no-op is not a version check — read the version
  back.** `claude plugin install <plugin>@<marketplace>` exits 0 with *"already
  installed"* on an installed plugin and leaves the previous version live: hotline's
  Claude-side install sat at 0.32.0 while `main` carried 0.32.1, and that install
  reported success without moving it. Refresh with `claude plugin update` and read
  the version `claude plugin list` reports; docs/release.md §4 has the sequence.
  **This has now happened twice to the same plugin**: hotline's install sat at 0.34.1
  while `main` carried 0.34.3, so the release's own bug fixes were absent from the
  transport every dial on that machine used. Read the version back from the INSTALL,
  never from the repo — a manifest bump is not a deployment.
  (228dd59, docs/release.md §4, claude-plugins-056z)
- **Flags become beads tasks at the moment of noticing.** "Worth fixing later" said
  in prose evaporates; `bd create` with `discovered-from` survives the session.
  (memory: feedback_flag_becomes_beads_task)
- **Park a bead only with its trigger planted where it fires.** Contingent
  knowledge ("if you ever touch X, this matters") has no discovery channel in the
  tracker — `bd ready` fires when someone asks for work, never at edit time. So a
  parked bead declares where its knowledge bites in a `tripwire-paths:` line, and
  the guard fires it two ways: the `beads-workflow:tripwire-scan` skill matches it
  at review/PR time (preflight step 5 calls the same matcher) and the plugin's
  PostToolUse hook fires it at edit time. Prefer the comment anchor
  (`# tripwire: <bead-id>` at the site; ladder: `path#name` / `path:"string"` /
  git-ref-pinned `path@<ref>:Lstart-end` / whole `path`) — it is precise,
  self-announcing, and drift-proof. Knowledge with no plantable trigger lives in
  the code or this ledger instead, its bead closed pointing there. (worked example
  claude-plugins-7u9g; mechanism claude-plugins-pnc8.)

## Known false positives — do not flag these

- **"Legacy fingerprint" language in hotline caller-id/wiretap/README is current,
  not archaeology.** The pre-2.1.132 fallback still ships and replay is its live
  observable. (claude-plugins-zrq1)
- **The U+00A0 box-detection requirement is load-bearing, not magic.** A bare `❯`
  match once pasted a work order into a shell, which executed it. It couples to one
  rendering detail on purpose — failure direction is refuse, not misfire.
  (claude-plugins-xick, round 1 #1)
- **The `cmux send` forensics in error-recovery.md stay.** The facts (typed-text
  chunking, `\n\r\t` rewriting, non-size-gated loss) are current and guard the
  "never hand-deliver with cmux send" rule; a doc canary pins them.
  (claude-plugins-zrq1, 9e0a09a)
