# listen-slack live reply checklist

Exercises the paths the stubbed suite cannot: a real human reply, :eyes:, and
the ack/re-listen loop. The operator runs every command; the human's only job
is **reply twice in the thread when prompted**. Uses one clearly labelled
`*[TEST]*` post.

Setup, from the repo root:

```bash
export SLACK_LISTEN_STATE_DIR="$(mktemp -d)"   # keeps the real journal untouched
L=plugins/slack/skills/listen-slack/scripts/listen.sh
R=agent-notifications                          # a role whose token + channel are set
bash "$L" --check --to "$R"                    # must pass before going on
```

## 1. Reply wakes the listener

```bash
bash "$L" post --to "$R" --listen --timeout 30m '*[TEST]* listen-slack live check: reply here when asked' > /tmp/ll-1.out 2>&1 &
sleep 5; cat /tmp/ll-1.out                     # note ts=…; the post shows :ear:
TS=<ts from above>
```

- [ ] The post shows :ear:.
- [ ] **Human: reply once in the thread.**
- [ ] `wait` returns exit `0`; `/tmp/ll-1.out` prints that reply with its `ts`.
- [ ] The reply shows :eyes:; the post no longer shows :ear:.

## 2. A reply sent before the ack is delivered after it

- [ ] **Human: reply a second time in the thread now**, before the ack below.

```bash
bash "$L" post --to "$R" --thread-ts "$TS" '*[TEST]* ack'
bash "$L" listen --to "$R" "$TS" --timeout 5m; echo "exit=$?"
```

- [ ] Exits `0` on its first read, printing the second reply only (not the first, not the ack).
- [ ] The second reply shows :eyes:.

## 3. Losing the journal does not re-deliver

```bash
rm "$SLACK_LISTEN_STATE_DIR"/*.seen
bash "$L" listen --to "$R" "$TS" --timeout 90s; echo "exit=$?"
```

- [ ] Exits `3` (timed out): both replies carry the bot's :eyes:, so neither comes back.
- [ ] The post no longer shows :ear:.

## Cleanup

```bash
bash "$L" stop --to "$R"                       # expect "No listener …"
rm -rf "$SLACK_LISTEN_STATE_DIR"
```

Delete the `*[TEST]*` post and ack in Slack if the channel should stay clean.
