# claude-plugins

Claude Code and Codex plugins, published to other people from this public repo. Plugins live under `plugins/`.

## Layout

- A plugin root is the nearest directory with a plugin manifest (`.claude-plugin/plugin.json` or `.codex-plugin/plugin.json`). Don't assume `plugins/<name>` is one: `plugins/pr-workflow/` is a **plugin group**, whose subdirectories are the plugins. A group's `bundle/` plugin has only metadata and `dependencies`, so one install brings in every child.
- Each skill lives at `<plugin-root>/skills/<skill>/SKILL.md`, with its scripts in `scripts/` beside it. Other locations don't show up in autocomplete.
- Claude Code invokes an installed skill as `/<plugin-name>:<frontmatter-name>`; Codex invokes it as `$<plugin-name>:<frontmatter-name>`. Use the bare name in prose.

## Dual-Harness Skill Contract

Every new or edited skill must preserve behavior under both Claude Code and Codex unless it is explicitly marked harness-specific. Write reusable workflows as skills, because Codex doesn't expose `commands/*.md`.

- **Routing:** put the trigger terms Codex needs in `description`. It ignores `when_to_use`.
- **Arguments:** keep the literal `$ARGUMENTS` where Claude must interpolate it, and add fallback prose next to it for Codex.
- **Explicit-only skills:** pair `disable-model-invocation: true` with `policy.allow_implicit_invocation: false` in `agents/openai.yaml`.
- **Claude-only features:** treat `argument-hint`, `when_to_use`, `effort`, dynamic `!` context and `allowed-tools` as having no effect in Codex unless current evidence says otherwise. Keep `allowed-tools` in step with the commands Claude actually runs.
- **Hooks:** hook variables are a separate runtime contract. Don't infer them from how skill shells behave.

### Paths in skills

Reference bundled files through a bare `${CLAUDE_SKILL_DIR}` or `${CLAUDE_PLUGIN_ROOT}` token. Claude Code substitutes these as text, so a shell-default wrapper breaks them. Codex doesn't set them, so tell it which directory to use in nearby prose, without repeating the token there. Repeat the assignment in every code block, because Codex shells keep no state between blocks.

Codex: substitute the directory containing this `SKILL.md`.

```bash
SKILL_DIR="${CLAUDE_SKILL_DIR}"
bash "$SKILL_DIR/scripts/<script-name>" [args]
```

A bare relative path in prose (`see references/foo.md`) doesn't resolve for the model. `plugins/research-tools/skills/fetch-docs/SKILL.md` is a working example.

### Load-time `!` blocks

Claude Code runs a `!` block through its permission gate, and a block that fails the gate or exits non-zero replaces the whole skill with an error. `bypassPermissions` hides both. Make each block one command that `allowed-tools` covers, with the token inline and quoted, and put any logic, fallback or exit-code reporting inside the script, which exits 0:

```!
# Codex: this path resolves under Claude Code; substitute the directory containing this SKILL.md.
bash "${CLAUDE_SKILL_DIR}/scripts/<script-name>" [args]
```

with `allowed-tools: 'Bash(bash "*/scripts/<script-name>" *)'`. The gate refuses variable assignments, `if`, subshells and `$(…)` in the block. `check-skill.sh` catches assignments; `scripts/probe-bang-blocks.sh` loads every such skill under default permissions and is the real check.

### Checks for a skill change

Before committing, run `validate-dual-harness-skill` against the skill. It is explicit-only, so an agent can't invoke it: read `plugins/skill-tools/skills/validate-dual-harness-skill/SKILL.md` and follow it. Its mechanical checks are:

```bash
bash plugins/skill-tools/skills/validate-dual-harness-skill/scripts/check-skill.sh <skill-dir>
bash plugins/codex/tests/skill-paths_test.sh
node --test plugins/codex/tests/compatibility.test.mjs
```

If the change affects path resolution, invocation, hooks or permissions, also try the skill in both harnesses. To load a plugin from the working tree, use `claude --plugin-dir plugins/<plugin-name>`.

## Sharing Code or Docs Between Sibling Skills

When two skills in a plugin need the same script or doc, keep one copy in `scripts/` or `references/` at the plugin root and reach it through `${CLAUDE_PLUGIN_ROOT}`. Duplicated copies of the transcript parser have drifted apart twice. Don't use `${CLAUDE_SKILL_DIR}/../../`: traversing out of the skill directory is unsupported. `plugins/session-tools/` is the reference example.

## Stance Skills Travel in a Set

These three skills teach the same operating stance. When the stance changes, update all of them:

- `plugins/fable/skills/fable-mode/SKILL.md`: the canonical version, for Claude models
- `plugins/codex/skills/fable-mode/SKILL.md` and `plugins/codex/skills/sol-mode/SKILL.md`: two arms of a Codex A/B test

They share no text on purpose, so grepping for a phrase you changed won't find the others. Carry over the idea, not the wording. The Codex pair must never claim to be Fable or Sol. Change both of them or neither, because an edit to one arm makes the A/B test measure your edit. If you can't do both, say so.

Also update `plugins/fable/README.md` and `plugins/fable/skills/fable-mode/references/sonnet-guardrails.md`, which describe the same stance.

## Adding a Plugin

1. Create the manifest and skills in the layout above. For related but independent skills, prefer a plugin group with a bundle over one multi-skill plugin.
2. Add an entry to `.claude-plugin/marketplace.json`, the source of truth for what is published. Copy `description` verbatim from the manifest; a test compares them.
3. If the plugin doesn't work in Codex, add its name to `notAvailable` in `scripts/codex-catalog.config.json`.
4. Run `node scripts/gen-codex-catalog.mjs`. It generates `.agents/plugins/marketplace.json`, so don't edit that file by hand.
5. Document the plugin in `README.md`, update the plugin counts there and in `docs/compatibility.md`, and add a row to the support matrix in `docs/compatibility.md`. `tests/inventory-counts.test.mjs` checks them.

## Releasing

Marketplace users install from `main`. To ship a plugin change to them, use the `publish-release` skill. Its runbook is [`docs/release.md`](docs/release.md). Bump the version once per release, when the whole change-set is ready. Work in progress is pushed to `main` without a bump, and it's accepted that users can receive it before the release.

## Testing

```bash
bash tests/run-all.sh                   # every suite; CI runs this
RUN_ALL_JOBS=1 bash tests/run-all.sh    # serial, for debugging the runner
```

- **What to run:** only the suites that cover what you changed, called directly (`bash <file>`, `node --test <file>`, `python3 -m unittest discover -s <dir>`). Leave the full suite to CI, which runs it on every push to `main` and every PR. For a prose-only `SKILL.md` edit, run the skill checks above.
- **CI result:** work isn't complete until CI passes on the commit you pushed. Find its run with `gh run list --commit <full-sha>`, wait with `gh run watch <run-id> --exit-status` in the background, and fix any failure your change caused.
- **Skips:** a skipped suite isn't a pass. The runner prints each skip with its reason. Before gating a suite on a runtime, confirm that CI installs it, because a suite that always skips still leaves CI green.
- **Isolation:** a test never reads or writes the real HOME, `~/.claude*` or `~/.codex*`. `run-all.sh` enforces this, but a suite run directly gets no protection, so each harness sets its own scratch `HOME` and `CLAUDE_CONFIG_DIR`. A second account's `settings.json` can be a symlink to the main one.
- **Stubs:** stub databases, APIs and `cmux` through `PATH`. For real beads state, use [bd-fake](https://github.com/jtsternberg/bd-fake), which CI would need an install step for. Tests must never touch a real beads database.
- **Speed:** treat a new slow test as a defect. Put sleeps, servers, network calls and wide filesystem walks behind a stub or a fake clock. If a test has to be slow, say why in it.
- **Portability:** suites run in parallel, on macOS and on Linux in CI, so they can't depend on having the machine to themselves.

### Where suites go

`run-all.sh` finds suites by path, and one placed elsewhere never runs. Repo-wide node suites go in `tests/*.test.mjs`. The rest are relative to a plugin root:

| Language | Path |
|---|---|
| bash | `tests/<name>_test.sh` |
| node | `tests/<name>.test.mjs` or `skills/<skill>/tests/<name>.test.mjs` |
| python | `tests/test_*.py` or `skills/<skill>/tests/test_*.py` |

Python suites use stdlib `unittest`; pytest-style functions aren't collected. Bash suites print `N passed, M failed` and exit non-zero on failure. If a required tool is missing, they say so and exit 77, which the runner counts as a skip.

### The parser drift guard

`session-tools` and `hotline` install separately, so each has its own transcript parser and claude.ai link resolver. `tests/parser-drift.test.mjs` and `tests/session-link-drift.test.mjs` hold each pair to the same behavior. If you change one side, change the other. Read the parser test's header before adding another implementation to it, because the jq and Python readers are left out on purpose.

## Gotchas Ledger

[`docs/compounding.md`](docs/compounding.md) records rules this repo learned the hard way. Check its headlines before you build, and run the `compounding-preflight` skill when you review or open a PR. When work teaches a repeatable rule, add it through the doc's write gate, and remove entries your change makes obsolete. If this file already states a rule, point to it from the ledger instead of repeating it.

## Maintainer Docs

- Repo-wide analysis scripts: [`scripts/README.md`](scripts/README.md). Plugins don't depend on them at runtime.
- `docs/third-party/cached/` holds copies of upstream docs for the tools our skills wrap. When asked to check for updated third-party docs, use the `check-third-party-docs` skill.

## Issues and Git

- Track work in beads. `bd prime` has the commands. File follow-up work as you notice it, with `--deps discovered-from:<id>`.
- Beads data is public: `bd dolt push` sends it to this GitHub repo. Keep private details out of issues.
- `.beads/interactions.jsonl` is tracked by git, so commit it with your work.
- Commit as you go, and push without waiting to be asked. Before you end a session, run `git pull --rebase`, `bd dolt push` and `git push`, then confirm with `git status` that the branch is up to date with origin. Unpushed work is stranded on this machine. Then check the CI result, as described under Testing.
- Before you end a session, close finished issues, and remove only the branches, worktrees and stashes you created. Other agents work in this checkout.
- Never commit `HANDOFF*.md` files. They are session artifacts.
