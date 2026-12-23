# Claude Code and Codex compatibility

This is the maintained guide for installing and using this repository's
plugins in Claude Code and Codex. The harnesses deliberately publish different
catalogs, so install from the column that matches the client you are using.

**Last reviewed:** 2026-11-25 (Codex column; a GitHub-backed install re-verified on Codex CLI 0.172.0)

**Catalog probes:** Claude Code 2.1.226 and Codex CLI 0.147.0

Claude Code and Codex resolve separate catalogs. The Codex catalog is generated
from the Claude Code one and offers every plugin except those marked
`NOT_AVAILABLE` in `scripts/codex-catalog.config.json`; Codex-only plugins are
the reverse. The matrix below is the current inventory —
40 entries in the Claude Code catalog, 41 names across both. Recheck this guide
after a client upgrade or a catalog change.

## Install and invoke

### Claude Code

Add the marketplace, install an **Available** plugin from the matrix, and use
its skill's frontmatter `name`:

```bash
claude plugin marketplace add jtsternberg/claude-plugins
claude plugin install qa-walkthrough-pr@jtsternberg
```

```text
/qa-walkthrough-pr:qa-walkthrough-pr
```

The invocation form is `/<plugin>:<frontmatter-name>`; a skill directory name
is not necessarily its invocation name.

### Codex

Add the marketplace, then install any plugin marked **Available** in the
matrix's Codex column:

```bash
codex plugin marketplace add jtsternberg/claude-plugins
codex plugin add qa-walkthrough-pr@jtsternberg
```

Open `/plugins` in Codex to browse configured marketplaces. Start a new Codex
session after installing or updating a plugin, then invoke a skill with
`$<plugin>:<frontmatter-name>`:

```text
$qa-walkthrough-pr:qa-walkthrough-pr
```

For example, the `hotline-ringing` frontmatter name is invoked as
`$hotline:hotline-ringing`, not by its directory name alone.

### Update an installed plugin

Refresh the marketplace and plugin in Claude Code:

```bash
claude plugin marketplace update jtsternberg
claude plugin update pr-workflow@jtsternberg
```

Refresh the Git marketplace snapshot in Codex:

```bash
codex plugin marketplace upgrade jtsternberg
codex plugin list --available --json
```

Codex CLI 0.147.0 reconciled installed versioned caches during marketplace
upgrade in the repository's release probe. If the expected version is absent,
run `codex plugin add <plugin>@jtsternberg` again. Start a new session in either
harness before testing changed skills, hooks, or tools.

### One skill instead of a plugin

If you need a single self-contained skill rather than a whole plugin, follow
the [standalone skill guide](codex/standalone-skills.md). It covers the supported
`.agents/skills` locations, the installer, and the boundary for skills that
depend on plugin-root resources.

Plugin authors and maintainers should use the [release guide](release.md) for
versioning, catalog refresh, cache verification, and cross-harness checks; it
is deliberately not repeated here.

## Runtime boundaries

- Reusable workflows are shipped as `skills/<name>/SKILL.md`. Claude Code
  invokes them with `/`; Codex mentions them with `$`.
- Codex does not expose cached `commands/*.md` files as plugin commands. This
  repository has migrated its reusable command workflows to skills.
- Codex runs plugin hooks only after the user trusts them. Hook path resolution
  and skill-body shell path resolution are separate contracts.
- Explicit-only skills must declare both harness policies: Claude Code reads
  `disable-model-invocation: true` in `SKILL.md`, while Codex reads
  `policy.allow_implicit_invocation: false` in `agents/openai.yaml`.
- Skill-body commands must not assume Claude path variables exist in Codex.
  The repository's dual-harness authoring pattern keeps Claude's literal path
  token and gives Codex adjacent path-substitution instructions.

## Reading the matrix

- **Available** means that harness's catalog offers the plugin for install.
  Skills that only make sense in one harness (reading Claude Code transcripts,
  for example) say so in the last column; machine-specific prerequisites remain
  the user's responsibility.
- **Not offered** means that harness's catalog does not install it (absent, or
  `NOT_AVAILABLE` in the Codex catalog); it is not a claim that the underlying
  idea could never work there.
- **Redirect** means this repository's catalog entry is not the working plugin;
  it points users to a separately maintained distribution.
- **Manual setup** means no installable skill/plugin surface is supplied for
  that use case; follow the linked plugin documentation instead.

Availability is separate from prerequisites. An available plugin can still
require an operating system, a local executable, authentication, a project
state, or user configuration. Those constraints are noted in the last column.

## Plugin support matrix

| Plugin | Claude Code | Codex | Requirements and scope |
| --- | --- | --- | --- |
| [agentmail](../plugins/agentmail) | Available | Available | Requires the `agentmail` CLI and an `AGENTMAIL_API_KEY`. |
| [beads-workflow](../plugins/beads-workflow) | Available | Available | Both workflows support [standalone skill installation](codex/standalone-skills.md); requires the `bd` CLI for Beads work. |
| [agent-friction](../plugins/agent-friction) | Available | Available | Requires `python3`; reads local Claude Code and Codex transcripts. The correction-log and turn-end hooks are Claude Code only. |
| [bible](../plugins/bible) | Available | Available | Requires the configured Bible API access. |
| [cmux-cli](../plugins/cmux-cli) | Available | Available | macOS only; requires cmux.app and its `cmux` executable. |
| [codex](../plugins/codex) | Not offered | Available | Codex-native model-stance and delegation skills. |
| [collab-tools](../plugins/collab-tools) | Available | Available | No extra platform requirement documented. |
| [delayed-work](../plugins/delayed-work) | Available | Available | Zero-token waiting uses Claude Code's `Monitor`; Codex's only in-session wait blocks the turn, so it is honest there for short horizons only. Nothing here survives the session closing. |
| [export-presentation](../plugins/export-presentation) | Available | Available | Requires browser automation dependencies. |
| [fable](../plugins/fable) | Available | Available | Claude Code plugin; the Codex-native `codex` plugin carries its separate A/B skills. |
| [gauntlet](../plugins/gauntlet) | Available | Available | Requires `hotline` with its herdr transport, `herdr`, `git`, and Node. Either harness can lead a run; builders and critics are Claude Code callees on herdr. |
| [generating-blog-images](../plugins/generating-blog-images) | Available | Available | Produces prompts; use of an image provider is a separate choice. |
| [git-commits](../plugins/git-commits) | Available | Available | Both workflows support [standalone skill installation](codex/standalone-skills.md); requires a Git working tree. |
| [git-tree](../plugins/git-tree) | Available | Available | Requires Git and local worktree prerequisites. |
| [gws](../plugins/gws) | Available | Available | Requires the Google Workspace CLI and its authentication/setup. |
| [google-foresight](../plugins/google-foresight) | Available | Available | macOS only; reads the Foresight app's local SQLite database with `python3`. The schema is an app internal and is checked on every run. |
| [handoff](../plugins/handoff) | Available | Available | Uses local session/Beads context as described by the plugin. |
| [headline-refiner](../plugins/headline-refiner) | Available | Available | No extra platform requirement documented. |
| [hotline](../plugins/hotline) | Available | Available | Codex can place calls; the current launch transport starts Claude Code receivers. `cmux` is optional/preferred on macOS; calls need reachable local workspaces and a working Claude launcher. |
| [localwp-shell](../plugins/localwp-shell) | Available | Available | macOS only; requires LocalWP and its local shell tooling. |
| [mac-caffeinate](../plugins/mac-caffeinate) | Available | Available | macOS only; uses the system `caffeinate` utility. |
| [maestro](../plugins/maestro) | Available | Available | Orchestration and waiting stances; binds to `hotline` and `cmux-cli` when installed, otherwise falls back to subagents. In Codex, the hook that shows your top open ask runs once you trust it. |
| [obsidian-cli](../plugins/obsidian-cli) | Available | Available | Requires Obsidian CLI v1.12+ and a local vault. |
| [paperclip](../plugins/paperclip) | Available | Available | Requires a locally running Paperclip instance and CLI. |
| [address-pr-comments](../plugins/pr-workflow/address-pr-comments) | Available | Available | Requires an open PR and GitHub CLI authentication. |
| [pr-workflow](../plugins/pr-workflow/bundle) | Available | Not offered | Dependency-only bundle for the five PR plugins; Codex does not resolve `dependencies`, so install the children there instead. |
| [qa-walkthrough-pr](../plugins/pr-workflow/qa-walkthrough-pr) | Available | Available | Requires GitHub CLI authentication and the `bd` CLI for Beads work. |
| [update-pr-description](../plugins/pr-workflow/update-pr-description) | Available | Available | Requires an open PR and GitHub CLI authentication. |
| [walk-through-work-history](../plugins/pr-workflow/walk-through-work-history) | Available | Available | Requires GitHub CLI authentication for PR history. |
| [watch-pr-then-action](../plugins/pr-workflow/watch-pr-then-action) | Available | Available | Requires GitHub CLI authentication; schedules a polling cron job. |
| [publish-insights](../plugins/publish-insights) | Redirect | Not offered | Install from the separately maintained `jtsternberg/claude-usage-data` marketplace; it also requires Git, authenticated `gh`, and a Claude Code insights report. |
| [research-tools](../plugins/research-tools) | Available | Available | Requires network access for source retrieval. A self-contained skill can instead be installed through the standalone guide. |
| [runway](../plugins/runway) | Available | Not offered | Reads Claude Code quota and transcripts, and ships Claude Code session hooks; pairs with `delayed-work` for the 429 wake-up. |
| [session-tools](../plugins/session-tools) | Available | Available | Operates on Claude Code session transcripts. |
| [skill-tools](../plugins/skill-tools) | Available | Available | Some workflows require their documented local toolchain. |
| [slack](../plugins/slack) | Available | Available | Requires Slack Web API credentials/configuration. |
| [slides-presentation](../plugins/slides-presentation) | Available | Available | Requires its documented browser/image-generation tooling as needed. |
| [text-to-speech](../plugins/text-to-speech) | Available | Available | macOS playback via `afplay`; requires a running Ollama with a Phonon tag pulled, and `ffmpeg` for speed changes or MP3/M4A output. |
| [thinking-tools](../plugins/thinking-tools) | Available | Available | No extra platform requirement documented. |
| [work-with-media](../plugins/work-with-media) | Available | Available | macOS support is required for MacWhisper; `yt-dlp` covers supported URL workflows. |
| [workspace-status](../plugins/workspace-status) | Manual setup | Not offered | Configure Claude Code's `statusLine` manually as documented; requires PHP (and Git for repository status). |

The matrix describes what each marketplace offers, not a promise that every
skill can complete every workflow on every machine. For prior probes and
version-specific implementation evidence, see the [Codex documentation
index](codex/README.md).
