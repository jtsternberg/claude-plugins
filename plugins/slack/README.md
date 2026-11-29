# slack

Slack from the terminal, exposed to Claude as three skills that stay deliberately separate:

| Skill | Direction | Grant |
|-------|-----------|-------|
| **`read-slack`** | Slack → Claude | A user token with read scopes. Sees what you see; cannot post, edit, or delete. |
| **`notify-slack`** | Claude → Slack | An incoming webhook URL. Posts to **one** channel; cannot read anything. |
| **`listen-slack`** | Claude ⇄ Slack | A bot token. Posts an update, reacts, and reads the threads of the messages it watches. |

They use different credentials on purpose, so a leak of any one is bounded — the read token can't write, the webhook URL can't read, and the listen bot sees only channels it was invited to.

All three need `curl` and `jq` on `PATH` (`listen-slack` also `flock` or `perl`, which macOS ships), and all three optionally read their credential from 1Password via the `op` CLI instead of an env var, each with an `…_OP_ACCOUNT…` variable naming the 1Password account when several are signed in.

---

## `read-slack` — pulling Slack into Claude

Fetch a full thread or message by URL, search messages across the workspace, or read a channel's recent history — printed as clean plain text, so Slack context reaches Claude without lossy copy/paste.

Read-only and scoped to the token owner's own visibility (channels/DMs they're already in).

### What you need

A Slack **user token** (`xoxp-…`) with read scopes, created via a small Slack app you own.

### Creating the Slack app + token

Slack's Web API needs a token tied to an app. A **user token** (not a bot token) is required because message search (`search.messages`) only works with user tokens. Here's the full flow:

1. **Create the app.** Go to <https://api.slack.com/apps> → **Create New App** → **From scratch**. Name it (e.g. "read-only") and pick your workspace.

2. **Add User Token Scopes.** In the app, open **OAuth & Permissions** → scroll to **User Token Scopes** (*not* Bot Token Scopes) and add:

   | Scope | Enables |
   |-------|---------|
   | `search:read` | `search.messages` — searching (user-token only) |
   | `channels:history` | read public-channel messages |
   | `groups:history` | read private-channel messages you're in |
   | `im:history` | read your DMs |
   | `mpim:history` | read group DMs |
   | `channels:read` | resolve public channel IDs ↔ names |
   | `groups:read` | resolve private channel IDs |
   | `users:read` | resolve user IDs → display names |

   Leave **Bot Token Scopes**, Event Subscriptions, Interactivity, Slash Commands, and Redirect URLs empty — this app never runs a server and never writes. Fewer scopes = easier approval.

   > **Get all scopes right before installing.** Adding a scope later forces a fresh install/approval and re-issues the token.

3. **Install to the workspace.** Still on **OAuth & Permissions**, click **Install to Workspace** (or **Request to Workspace Install** if your workspace requires admin approval — many do). On a workspace you administer (e.g. a personal one) this is instant; on a managed org an admin must approve the request. The **Reason** field is your pitch to the admin — describe it honestly as a personal, read-only tool.

4. **Copy the token.** After install, the **User OAuth Token** (`xoxp-…`) appears on that same page.

5. **Store it.** Either:
   - `export SLACK_USER_TOKEN=xoxp-…` in your shell profile, **or**
   - put it in 1Password and point the skill at it:
     `export SLACK_TOKEN_OP_REF="op://Employee/Slack read-only/token"`
     (the script resolves it via `op read` at call time, so the token never sits in your environment). Signed in to more than one 1Password account? Also set `SLACK_TOKEN_OP_ACCOUNT` to the account that holds the ref (passed as `op read --account`), or `OP_ACCOUNT`, which `op` reads itself.

> If you later add a scope, you must click **Reinstall** — Slack does not grant new scopes to an existing token automatically.

### Verify

```bash
bash skills/read-slack/scripts/slack.sh --check
```

Prints the authenticated user + workspace, or tells you exactly what's missing.

### Usage

```bash
# Full thread from a pasted Slack URL
skills/read-slack/scripts/slack.sh thread 'https://acme.slack.com/archives/C0…/p17665…?thread_ts=1763…&cid=C0…'

# Search (Slack search operators work inside the query)
skills/read-slack/scripts/slack.sh search 'in:#onboarding 503 error' 20

# A channel's recent messages
skills/read-slack/scripts/slack.sh history C08L6GH92R3 30
```

Once the plugin is installed you don't invoke the script by hand — just paste a Slack URL or ask Claude to pull/search a thread and the `read-slack` skill runs it for you.

---

## `notify-slack` — posting from Claude into Slack

Send a completion notification, a progress update, a result summary, or a Block Kit message into a Slack channel.

### Why a webhook and not a write scope

Adding `chat:write` to the read app would mean a fresh install and admin re-approval, a re-issued token (breaking the read path until you update it), and a credential that can post as you, anywhere you can. An **incoming webhook** is a far smaller grant: a single URL, bound at install time to one channel, that can do nothing but post there. It carries no account access and cannot read a thing.

The cost of that smallness is that the destination is fixed. `channel`, `username`, and `icon` in the payload are ignored — Slack always uses the app's own configuration. More channels means more webhooks.

### Creating the webhook

1. **Create a Slack app** (or reuse one) at <https://api.slack.com/apps> → **Create New App** → **From scratch**. A separate app from the read-only one is cleaner: it keeps the read app's zero-write-scopes property intact, and either credential can be revoked without touching the other.

2. **Activate Incoming Webhooks.** In the app, open **Incoming Webhooks** and toggle **Activate Incoming Webhooks** on.

3. **Add New Webhook to Workspace.** Click it, pick the destination channel, and **Authorize**. This is a self-contained mini install flow — no server, no OAuth redirect to build. To use a **private** channel you must already be a member of it.

4. **Copy the URL** from **Webhook URLs for Your Workspace**. It has the shape `https://hooks.slack.com/services/<team>/<hook>/<secret>`.

   While you're in the app settings, `assets/claude-notify.png` in this plugin is an app icon you can upload under **Display Information → App icon** (1254×1254, comfortably over Slack's 512 minimum) — a paper plane on `#2C2D30`, the background colour Slack defaults that page to, so the icon tile and the app banner read as one piece. `assets/claude-notify.svg` is the vector source if you want to recolour it or export another size.

5. **Store it under a name that says what the notifications are for.** Either:
   - `export SLACK_WEBHOOK_URL_AGENT_NOTIFICATIONS=https://hooks.slack.com/services/…`, **or**
   - `export SLACK_WEBHOOK_OP_REF_AGENT_NOTIFICATIONS="op://Employee/Slack notify/agent-notifications"` (resolved via `op read` at call time; with several 1Password accounts signed in, also set `SLACK_WEBHOOK_OP_ACCOUNT_AGENT_NOTIFICATIONS` to the account that holds it, or `OP_ACCOUNT`).

   Name it for the role the notifications play, not the channel behind it: a webhook URL reveals nothing about where it posts, and the channel can be re-pointed while the role stays put. `--to agent-notifications` reads `SLACK_WEBHOOK_URL_AGENT_NOTIFICATIONS` — uppercased, with `-` and `.` becoming `_`. The unsuffixed `SLACK_WEBHOOK_URL` works as a default when there is only one webhook, but it tells the next reader nothing.

> **The URL is the credential.** Anyone holding it can post to that channel. Never put it in a repo, an issue, a PR, or a transcript — Slack actively searches for leaked webhook URLs and revokes the ones it finds. If a send starts failing with `no_service` after previously working, assume that's what happened and regenerate it.

### Verify

```bash
bash skills/notify-slack/scripts/notify.sh --to agent-notifications --check
```

Validates deps and the URL **without sending anything**, and prints the endpoint with its secret tail withheld. Incoming webhooks have no auth-check endpoint, so a pass doesn't prove the URL is still live — send one real message to confirm that.

### Usage

```bash
# The default: message from a file, so it stays out of `ps`
skills/notify-slack/scripts/notify.sh --to agent-notifications --text-file /tmp/summary.md

# Or from stdin
printf 'Deploy finished: 4 services green.\n' | skills/notify-slack/scripts/notify.sh --to agent-notifications

# A short fixed literal may ride argv — nothing sensitive, nothing you didn't type
skills/notify-slack/scripts/notify.sh --to agent-notifications 'nightly run started'

# Inspect the exact payload and destination without sending
skills/notify-slack/scripts/notify.sh --to agent-notifications --dry-run --text-file /tmp/summary.md

# Reply in a thread (get the ts from read-slack, or from listen-slack's post output)
skills/notify-slack/scripts/notify.sh --to agent-notifications --thread-ts 1763502924.627409 'Fixed in 3ecbf8920.'

# Block Kit layout; --text is the notification fallback line
skills/notify-slack/scripts/notify.sh --to agent-notifications --text 'Nightly suite: 2 failures' --blocks-file /tmp/blocks.json
```

Slack's markup is not Markdown (`*bold*`, `<url|label>`, no headings or tables). The `collab-tools` plugin's `temp-draft` skill carries the full reference at `skills/temp-draft/references/slack-formatting.md`.

Text is capped at 40,000 bytes — Slack's limit for a message's `text`. The script refuses longer input rather than letting Slack truncate it.

From a Claude Code session with Remote Control on, each message ends with an `Open Claude session` link back to that session (read from `$CLAUDE_CODE_BRIDGE_SESSION_ID`). It is skipped when the variable is unset, when the text already links the same session, or with `--no-session-link`.

### More than one channel

One webhook, one channel — a second channel means a second webhook, named the same way:

```bash
export SLACK_WEBHOOK_URL_ALERTS=https://hooks.slack.com/services/…
export SLACK_WEBHOOK_URL_DEPLOYS=https://hooks.slack.com/services/…
```

```bash
skills/notify-slack/scripts/notify.sh --to alerts 'Disk at 91% on build-02.'
```

`--to` never falls back to another webhook — a typo'd name is an error, not a message in the wrong channel.

### No retries, no receipts

The script posts once. Webhook failures are reported synchronously and nearly all of them are permanent — a revoked URL, an archived channel, an admin restriction — so retrying either double-posts or fails twice. On the one genuinely ambiguous outcome, a network error mid-flight, it says nothing was confirmed sent; check the channel rather than resending. There is deliberately no dedup journal here.

Incoming webhooks also cannot delete a message once posted. Treat every send as final.

---

## `listen-slack` — posting an update and hearing back

Post a status update, then wait — with zero model tokens — for a human to reply in its thread. While a listener runs, the watched message carries an **:ear:**; when a reply lands, the listener puts **:eyes:** on it, takes the :ear: off, prints the reply and exits, which wakes an agent that ran it as a background task.

### Why a third credential

Neither existing credential can do this. The notify webhook returns no message `ts` and cannot react, and the `read-slack` user token is read-only by design. `listen-slack` needs to post (to learn the `ts`), react, and read the threads it watches — so it gets its own token, named by role.

### Setup: a bot token on the notify app

The simplest home for it is the Slack app that already owns your notify webhook: add a bot user to it.

1. **Add Bot Token Scopes.** In that app (<https://api.slack.com/apps>), open **OAuth & Permissions** → **Bot Token Scopes** and add:

   | Scope | Enables |
   |-------|---------|
   | `chat:write` | `chat.postMessage` — post the update and get its `ts` |
   | `reactions:write` | `reactions.add` / `reactions.remove` — the :ear: and :eyes: |
   | `channels:history` | `conversations.replies` — read the watched thread (public channel) |
   | `groups:history` | only if you listen in a **private** channel |

2. **Reinstall.** Adding scopes requires **Reinstall to Workspace** on the same page; Slack grants nothing new until you do. After a reinstall, send one `notify-slack` message to confirm the webhook still posts.

3. **Copy the Bot User OAuth Token** (`xoxb-…`) from **OAuth & Permissions**.

4. **Invite the bot to the channel**: `/invite @<app name>` in it. A bot reads and reacts only in channels it is a member of.

5. **Store it under a role name**, plus the channel id (from the channel's details, or any message link's `/archives/<id>/` segment):

   ```bash
   export SLACK_LISTEN_TOKEN_OP_REF_AGENT_NOTIFICATIONS="op://Employee/Slack notify/bot-token"   # or SLACK_LISTEN_TOKEN_AGENT_NOTIFICATIONS=xoxb-…
   export SLACK_LISTEN_CHANNEL_AGENT_NOTIFICATIONS=C0123456789
   ```

   `--to agent-notifications` reads those (uppercased, `-` and `.` become `_`). There is no unsuffixed default. If you are signed in to more than one 1Password account, a ref resolves only against the account that holds it: set `SLACK_LISTEN_TOKEN_OP_ACCOUNT_AGENT_NOTIFICATIONS` to that account (passed as `op read --account`), or `OP_ACCOUNT`, which `op` reads itself. The token is read once per command (a running listener reuses it); for unattended runs a plain `SLACK_LISTEN_TOKEN_<ROLE>` avoids 1Password approval timeouts.

> **User token instead?** The script accepts an `xoxp-` user token in the same variable — add `chat:write` and `reactions:write` under **User Token Scopes** and reinstall. Posts and reactions then appear as *you*, and the bot-vs-human distinction rests on the script's journal of what it posted. Don't widen the `read-slack` token for this: that token's promise is read-only.

### Verify

```bash
bash skills/listen-slack/scripts/listen.sh --check --to agent-notifications
```

Reports the identity, the scopes Slack grants the token (from the `x-oauth-scopes` header of `auth.test`), any missing required scope, and whether the channel is readable. It posts and reacts nothing.

### Usage

```bash
# Post and listen in one step (run as a background task; its exit is the wake-up)
skills/listen-slack/scripts/listen.sh post --to agent-notifications --listen --text-file /tmp/update.txt

# Listen on an earlier message by ts or permalink
skills/listen-slack/scripts/listen.sh listen --to agent-notifications 1763502924.627409 --timeout 2h

# Ack in the thread (never wakes the listener), then listen on the parent again —
# a reply sent while you acked is still delivered
skills/listen-slack/scripts/listen.sh post --to agent-notifications --thread-ts 1763502924.627409 'On it.'

# Stop listening and take the ear down
skills/listen-slack/scripts/listen.sh stop --to agent-notifications
```

Each `post` ends with the same `Open Claude session` link `notify-slack` adds, under the same rules (Remote Control on, the text doesn't already link the session, no `--no-session-link`).

Polling defaults: interval default `20` seconds, timeout default `8h`. `conversations.replies` is a Tier 3 method (roughly 50 calls a minute per workspace), so keep `--interval` at 10 or above when several listeners run.

Only one listener runs per role + channel, even when two start at the same moment: starting one stops the previous (its :ear: comes off first). Every exit removes the :ear: except SIGKILL, which no process can trap; the next `listen` or `stop` for that role + channel clears an :ear: a killed listener left behind, and retries any :ear: whose removal failed until it comes off. Exit codes: `0` reply, `3` timeout, `4` stopped or superseded, `1` error.

Listener state (pid file, a journal of posted and seen `ts`) lives in `$SLACK_LISTEN_STATE_DIR`, default `${XDG_STATE_HOME:-~/.local/state}/slack-listen`.

---

## Security notes

- **Credentials never touch argv.** All three scripts hand their secret to `curl` via stdin (`--config -`), so no token or webhook URL appears in `ps` or shell history.
- **`notify-slack` refuses any URL that isn't `https://hooks.slack.com/…`**, so a mistyped host can't be handed the secret.
- **The read app is read-only by construction** — no write scopes, no bot user. Even if that token leaked it could only *read* what its owner can already see. Rotate it anyway (Slack app → OAuth & Permissions → regenerate) if it's ever exposed.
- **The webhook is write-only by construction** — it cannot read, cannot list, cannot leave the channel it was installed into. Rotate it in the app's **Incoming Webhooks** settings if exposed.
- **The listen bot is bounded by channel membership** — it reads and reacts only where it was invited. Rotate its token under **OAuth & Permissions** if exposed.
