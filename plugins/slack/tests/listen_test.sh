#!/usr/bin/env bash
# =============================================================================
# Tests for listen-slack's listen.sh — config resolution, post, the listen loop
# (baseline, human-reply filter, :ear: / :eyes: reactions), one-listener-per-
# role takeover, signal cleanup, and error mapping.
#
# No test reaches Slack: `curl` is stubbed via PATH. The stub logs each call
# (method + form params) and answers from canned files keyed by method and ts,
# so the exact sequence of API calls can be asserted. Every SLACK_LISTEN_* var
# is scrubbed so a real token in the developer's shell is never used, and HOME
# and the state dir point into the sandbox.
#
# Usage: bash plugins/slack/tests/listen_test.sh
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LISTEN="$SCRIPT_DIR/../skills/listen-slack/scripts/listen.sh"

PASS=0
FAIL=0
FAILED_CASES=()
pass() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_CASES+=("$1"); echo "  ✗ $1"; }

if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

SANDBOX=$(mktemp -d)
BG_PIDS=()
cleanup_all() {
  local p
  for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do kill -KILL "$p" 2>/dev/null; done
  rm -rf "$SANDBOX"
}
trap cleanup_all EXIT

while IFS='=' read -r var _; do
  [[ -n "$var" ]] && unset "$var"
done < <(env | grep -E '^SLACK_LISTEN' || true)
export HOME="$SANDBOX/home"; mkdir -p "$HOME"
# Claude Code sessions set this; the session-link cases set it explicitly.
unset CLAUDE_CODE_BRIDGE_SESSION_ID
unset XDG_STATE_HOME

# Not shaped like a real token beyond the prefix the script checks.
FAKE_TOKEN="xoxb-EXAMPLE-token-sentinel"
CH="C0TESTCHAN1"
PARENT="1763500000.000100"

# ---- curl stub --------------------------------------------------------------
STUB_DIR="$SANDBOX/bin"; mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/curl" <<'STUB'
#!/usr/bin/env bash
# Parsed with builtins only: every listen run makes several calls, and forks
# here were most of the suite's runtime.
S="$STUB_SANDBOX"
config="" url="" out="" hdr="" json="" params="" ts=""
while IFS= read -r line; do
  config+="$line"$'\n'
  v="${line#*= \"}"; v="${v%\"}"
  case "$line" in
    'url = "'*)            url="$v";;
    'output = "'*)         out="$v";;
    'dump-header = "'*)    hdr="$v";;
    'data-binary = "@'*)   json="${v#@}";;
    'data-urlencode = "'*) params+="$v "
                           case "$v" in ts=*|timestamp=*) [[ -n "$ts" ]] || ts="${v#*=}";; esac;;
  esac
done
method="${url##*/}"
printf '%s\n' "$*" >> "$S/curl-argv"
printf '%s---\n' "$config" >> "$S/curl-configs"
[[ -n "$json" ]] && cp "$json" "$S/last-$method.json"
printf '%s %s\n' "$method" "$params" >> "$S/calls"
cnt_file="$S/count.$method@$ts"; n=0
[[ -f "$cnt_file" ]] && read -r n < "$cnt_file"
n=$((n + 1)); printf '%s\n' "$n" > "$cnt_file"
R="$S/resp"; body=""
for c in "$R/$method@$ts.$n" "$R/$method@$ts" "$R/$method.$n" "$R/$method"; do
  [[ -f "$c" ]] && { body="$c"; break; }
done
[[ -f "$R/$method.delay" ]] && { read -r d < "$R/$method.delay"; sleep "$d"; }
code=200
[[ -f "$body.code" ]] && read -r code < "$body.code"
if [[ -f "$body.fail" ]]; then exit 7; fi
[[ -n "$out" ]] && { if [[ -n "$body" ]]; then cp "$body" "$out"; else printf '{"ok":true}' > "$out"; fi; }
if [[ -n "$hdr" ]]; then
  if [[ -f "$body.headers" ]]; then cp "$body.headers" "$hdr"; else printf 'HTTP/2 %s\r\n' "$code" > "$hdr"; fi
fi
printf '%s' "$code"
STUB
chmod +x "$STUB_DIR/curl"
export STUB_SANDBOX="$SANDBOX"
export PATH="$STUB_DIR:$PATH"

reset_stub() {
  rm -rf "$SANDBOX/a.out" "$SANDBOX/resp" "$SANDBOX/calls" "$SANDBOX/count."* "$SANDBOX/curl-argv" "$SANDBOX/curl-configs" "$SANDBOX/last-"*
  mkdir -p "$SANDBOX/resp"
  rm -rf "$SANDBOX/state"; mkdir -p "$SANDBOX/state"
  printf '{"ok":true,"user_id":"UBOTSELF","user":"testbot","bot_id":"BSELF","url":"https://example.slack.com/","team":"Test"}' > "$SANDBOX/resp/auth.test"
  printf 'HTTP/2 200\r\nx-oauth-scopes: chat:write,reactions:write,channels:history,groups:history\r\n' > "$SANDBOX/resp/auth.test.headers"
}
replies() { # file-suffix json-messages-array
  printf '{"ok":true,"messages":%s,"has_more":false}' "$2" > "$SANDBOX/resp/conversations.replies$1"
}
PARENT_MSG="{\"ts\":\"$PARENT\",\"bot_id\":\"BSELF\",\"user\":\"UBOTSELF\",\"text\":\"status\"}"

export SLACK_LISTEN_STATE_DIR="$SANDBOX/state"
export SLACK_LISTEN_TOKEN_AGENT="$FAKE_TOKEN"
export SLACK_LISTEN_CHANNEL_AGENT="$CH"

# Every nap takes 50ms of real time on the listener's fake clock. Background
# listeners run without it: they wait for a signal, and a fake clock would run
# out their --timeout first. One foreground case also runs it unset so the
# real interval stays under test (docs/compounding.md, injectable delay).
export SLACK_LISTEN_TEST_NAP=0.05

run() { OUT="$("$@" 2>&1)"; STATUS=$?; }
calls() { cat "$SANDBOX/calls" 2>/dev/null; }

# ---- configuration ----------------------------------------------------------
reset_stub
run bash "$LISTEN" post 'hi'
if [[ $STATUS -ne 0 ]] && grep -q -- "--to" <<<"$OUT"; then pass "--to is required"; else fail "--to is required ($STATUS: $OUT)"; fi

run env -u SLACK_LISTEN_TOKEN_AGENT bash "$LISTEN" post --to agent 'hi'
if [[ $STATUS -ne 0 ]] && grep -q "SLACK_LISTEN_TOKEN_AGENT" <<<"$OUT" && [[ ! -s "$SANDBOX/calls" ]]; then
  pass "a missing role token is fatal, names the variable, and makes no request"
else fail "a missing role token is fatal, names the variable, and makes no request ($STATUS: $OUT)"; fi

run env SLACK_LISTEN_TOKEN_OTHER="$FAKE_TOKEN" bash "$LISTEN" post --to other 'hi'
if [[ $STATUS -ne 0 ]] && grep -q "SLACK_LISTEN_CHANNEL_OTHER" <<<"$OUT"; then
  pass "a role with no channel is refused, not defaulted"
else fail "a role with no channel is refused, not defaulted ($STATUS: $OUT)"; fi

run env SLACK_LISTEN_TOKEN_AGENT='xoxb-x"\nurl = "https://evil' bash "$LISTEN" post --to agent 'hi'
if [[ $STATUS -ne 0 ]] && [[ ! -s "$SANDBOX/calls" ]]; then
  pass "a token outside Slack's alphabet never reaches the curl config"
else fail "a token outside Slack's alphabet never reaches the curl config ($STATUS: $OUT)"; fi

# ---- 1Password ------------------------------------------------------------
cat > "$STUB_DIR/op" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$STUB_SANDBOX/op-argv"
printf 'xoxb-from-op-sentinel\n'
STUB
chmod +x "$STUB_DIR/op"
reset_stub
run env -u SLACK_LISTEN_TOKEN_AGENT SLACK_LISTEN_TOKEN_OP_REF_AGENT='op://vault/item/field' \
  SLACK_LISTEN_TOKEN_OP_ACCOUNT_AGENT=ACCT123 bash "$LISTEN" --check --to agent
if [[ $STATUS -eq 0 ]] && [[ "$(cat "$SANDBOX/op-argv")" == "read --account ACCT123 op://vault/item/field" ]] \
   && grep -q 'Bearer xoxb-from-op-sentinel' "$SANDBOX/curl-configs"; then
  pass "an op ref is read with the role's --account when one is set"
else fail "an op ref is read with the role's --account when one is set ($STATUS: $OUT / $(cat "$SANDBOX/op-argv" 2>/dev/null))"; fi
run env -u SLACK_LISTEN_TOKEN_AGENT SLACK_LISTEN_TOKEN_OP_REF_AGENT='op://vault/item/field' bash "$LISTEN" --check --to agent
if [[ $STATUS -eq 0 ]] && [[ "$(cat "$SANDBOX/op-argv")" == "read op://vault/item/field" ]]; then
  pass "without an account var the op ref is read plainly (op honours OP_ACCOUNT itself)"
else fail "without an account var the op ref is read plainly ($STATUS: $OUT)"; fi
reset_stub; rm -f "$SANDBOX/op-count"
cat > "$STUB_DIR/op" <<'STUB'
#!/usr/bin/env bash
echo x >> "$STUB_SANDBOX/op-count"
printf 'xoxb-from-op-sentinel\n'
STUB
chmod +x "$STUB_DIR/op"
printf '{"ok":true,"channel":"%s","ts":"%s"}' "$CH" "$PARENT" > "$SANDBOX/resp/chat.postMessage"
replies "" "[$PARENT_MSG,{\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"ok\"}]"
run env -u SLACK_LISTEN_TOKEN_AGENT SLACK_LISTEN_TOKEN_OP_REF_AGENT='op://vault/item/field' \
  bash "$LISTEN" post --to agent --listen --interval 10 --timeout 30 'update'
OP_N="$(wc -l < "$SANDBOX/op-count" 2>/dev/null | tr -d ' ')"
if [[ $STATUS -eq 0 && "$OP_N" == 1 ]]; then
  pass "post --listen reads the 1Password ref once"
else fail "post --listen reads the 1Password ref once ($STATUS, op calls: ${OP_N:-0}: $OUT)"; fi
rm -f "$STUB_DIR/op"

# ---- --check ----------------------------------------------------------------
reset_stub
run bash "$LISTEN" --check --to agent
if [[ $STATUS -eq 0 ]] && grep -q "bot token" <<<"$OUT" && grep -q "$CH readable" <<<"$OUT" && ! grep -q "sentinel" <<<"$OUT"; then
  pass "--check passes with every required scope and never prints the token"
else fail "--check passes with every required scope and never prints the token ($STATUS: $OUT)"; fi

printf 'HTTP/2 200\r\nX-OAuth-Scopes: chat:write,channels:history\r\n' > "$SANDBOX/resp/auth.test.headers"
run bash "$LISTEN" --check --to agent
if [[ $STATUS -ne 0 ]] && grep -q "MISSING: reactions:write" <<<"$OUT" && grep -q "Reinstall" <<<"$OUT"; then
  pass "--check names a missing scope from x-oauth-scopes and says to reinstall"
else fail "--check names a missing scope from x-oauth-scopes and says to reinstall ($STATUS: $OUT)"; fi

reset_stub
printf '{"ok":false,"error":"not_in_channel"}' > "$SANDBOX/resp/conversations.history"
run bash "$LISTEN" --check --to agent
if [[ $STATUS -ne 0 ]] && grep -q "/invite @testbot" <<<"$OUT"; then
  pass "--check reports an unreadable channel with the invite fix, naming the bot"
else fail "--check reports an unreadable channel with the invite fix ($STATUS: $OUT)"; fi

# ---- post -------------------------------------------------------------------
reset_stub
run bash "$LISTEN" post --to agent --dry-run 'plain text'
if [[ $STATUS -eq 0 ]] && grep -q '"channel": "C0TESTCHAN1"' <<<"$OUT" && [[ ! -s "$SANDBOX/calls" ]]; then
  pass "post --dry-run shows the payload and makes no request"
else fail "post --dry-run shows the payload and makes no request ($STATUS: $OUT)"; fi

reset_stub
printf '{"ok":true,"channel":"%s","ts":"%s"}' "$CH" "$PARENT" > "$SANDBOX/resp/chat.postMessage"
SENTINEL="body-sentinel-$$"
run bash "$LISTEN" post --to agent --text "$SENTINEL"
if [[ $STATUS -eq 0 ]] && grep -qx "ts=$PARENT" <<<"$OUT" \
   && grep -qx "permalink=https://example.slack.com/archives/$CH/p1763500000000100" <<<"$OUT"; then
  pass "post prints the ts and a permalink"
else fail "post prints the ts and a permalink ($STATUS: $OUT)"; fi
if [[ "$(jq -r .text "$SANDBOX/last-chat.postMessage.json")" == "$SENTINEL" ]] \
   && ! grep -q "$SENTINEL" "$SANDBOX/curl-argv" "$SANDBOX/curl-configs" \
   && ! grep -q "sentinel" "$SANDBOX/curl-argv"; then
  pass "message and token ride the stdin config and a file, never argv"
else fail "message and token ride the stdin config and a file, never argv"; fi
if grep -qx "$PARENT" "$SANDBOX/state/AGENT.$CH.posted"; then
  pass "post records its own ts so the listener never counts it"
else fail "post records its own ts so the listener never counts it"; fi

# The link logic is shared with notify-slack (plugins/slack/scripts/
# session-link.sh, edge cases pinned in notify_test.sh); these pin that `post`
# uses it.
LINK='<https://claude.ai/code/session_TEST01|Open Claude session>'
reset_stub
printf '{"ok":true,"channel":"%s","ts":"%s"}' "$CH" "$PARENT" > "$SANDBOX/resp/chat.postMessage"
run env CLAUDE_CODE_BRIDGE_SESSION_ID=session_TEST01 bash "$LISTEN" post --to agent 'done'
if [[ $STATUS -eq 0 ]] && [[ "$(jq -r .text "$SANDBOX/last-chat.postMessage.json")" == "done"$'\n'"$LINK" ]]; then
  pass "post from a Remote Control session ends with the session link"
else fail "post from a Remote Control session ends with the session link ($STATUS: $(jq -c .text "$SANDBOX/last-chat.postMessage.json" 2>/dev/null))"; fi
run env CLAUDE_CODE_BRIDGE_SESSION_ID=session_TEST01 bash "$LISTEN" post --to agent --no-session-link 'done'
if [[ $STATUS -eq 0 ]] && [[ "$(jq -r .text "$SANDBOX/last-chat.postMessage.json")" == "done" ]]; then
  pass "post --no-session-link suppresses the link"
else fail "post --no-session-link suppresses the link ($STATUS: $(jq -c .text "$SANDBOX/last-chat.postMessage.json" 2>/dev/null))"; fi
run env CLAUDE_CODE_BRIDGE_SESSION_ID=session_TEST01 bash "$LISTEN" post --to agent 'see <https://claude.ai/code/session_TEST01|mine>'
if [[ $STATUS -eq 0 ]] && [[ "$(jq -r .text "$SANDBOX/last-chat.postMessage.json")" == 'see <https://claude.ai/code/session_TEST01|mine>' ]]; then
  pass "post text that already links this session gets no second link"
else fail "post text that already links this session gets no second link ($STATUS: $(jq -c .text "$SANDBOX/last-chat.postMessage.json" 2>/dev/null))"; fi
run bash "$LISTEN" post --to agent 'done'
if [[ $STATUS -eq 0 ]] && [[ "$(jq -r .text "$SANDBOX/last-chat.postMessage.json")" == "done" ]]; then
  pass "post outside a Remote Control session adds no link"
else fail "post outside a Remote Control session adds no link ($STATUS)"; fi

reset_stub
printf '{"ok":false,"error":"not_in_channel"}' > "$SANDBOX/resp/chat.postMessage"
run bash "$LISTEN" post --to agent 'x'
if [[ $STATUS -ne 0 ]] && grep -q "not_in_channel" <<<"$OUT" && grep -q "/invite @testbot" <<<"$OUT"; then
  pass "a post into a channel the bot is not in fails with the invite fix"
else fail "a post into a channel the bot is not in fails with the invite fix ($STATUS: $OUT)"; fi

# ---- listen: dry run shows the shipped defaults -----------------------------
reset_stub
run bash "$LISTEN" listen --to agent "$PARENT" --dry-run
if [[ $STATUS -eq 0 ]] && grep -q "interval: 20s" <<<"$OUT" && grep -q "timeout:  28800s" <<<"$OUT" && [[ ! -s "$SANDBOX/calls" ]]; then
  pass "listen defaults to a 20s interval and an 8h timeout (dry run, no request)"
else fail "listen defaults to a 20s interval and an 8h timeout ($STATUS: $OUT)"; fi

# ---- listen: a reply that landed between post and listen counts --------------
reset_stub
replies "" "[$PARENT_MSG,{\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"ship it\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "ship it" <<<"$OUT" && grep -q "1 new human reply" <<<"$OUT"; then
  pass "a reply posted before listen started is picked up on the first read"
else fail "a reply posted before listen started is picked up on the first read ($STATUS: $OUT)"; fi
SEQ="$(calls | grep '^reactions' | sed -E 's/channel=[^ ]+ //; s/ +$//')"
EXPECT="reactions.add timestamp=$PARENT name=ear
reactions.add timestamp=1763500100.000200 name=eyes
reactions.remove timestamp=$PARENT name=ear"
if [[ "$SEQ" == "$EXPECT" ]]; then
  pass "ear on the parent, eyes on the reply, then the ear comes off"
else fail "ear on the parent, eyes on the reply, then the ear comes off (got: $SEQ)"; fi
if [[ ! -f "$SANDBOX/state/AGENT.$CH.pid" ]]; then pass "a finished listener removes its pid file"; else fail "a finished listener removes its pid file"; fi

# Re-listening without an ack must not wake on the reply it already saw.
run bash "$LISTEN" listen --to agent "$PARENT" --interval 10 --timeout 30
if [[ $STATUS -eq 3 ]] && grep -q "Timed out" <<<"$OUT"; then
  pass "a reply already marked seen does not wake the next listener"
else fail "a reply already marked seen does not wake the next listener ($STATUS: $OUT)"; fi

# ---- listen: the agent's own messages never count ----------------------------
reset_stub
ACK_TS="1763500300.000300"
printf '%s\n' "$ACK_TS" > "$SANDBOX/state/AGENT.$CH.posted"
replies "" "[$PARENT_MSG,
  {\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"old\",\"reactions\":[{\"name\":\"eyes\",\"users\":[\"UBOTSELF\"]}]},
  {\"ts\":\"1763500200.000250\",\"bot_id\":\"BWEBHOOK\",\"subtype\":\"bot_message\",\"text\":\"webhook ack\"},
  {\"ts\":\"$ACK_TS\",\"user\":\"UHUMAN\",\"text\":\"ack posted with a user token\"},
  {\"ts\":\"1763500350.000350\",\"user\":\"UBOTSELF\",\"bot_id\":\"BSELF\",\"text\":\"bot ack\"},
  {\"ts\":\"1763500360.000360\",\"user\":\"UHUMAN\",\"subtype\":\"channel_join\",\"text\":\"joined\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 10 --timeout 30
if [[ $STATUS -eq 3 ]] && grep -q "Timed out: no human reply" <<<"$OUT"; then
  pass "bot posts, journaled acks, seen replies and join events never wake the listener"
else fail "bot posts, journaled acks, seen replies and join events never wake the listener ($STATUS: $OUT)"; fi
if [[ "$(calls | grep -c '^conversations.replies')" -ge 2 ]]; then
  pass "the timeout waits its whole budget, polling more than once"
else fail "the timeout waits its whole budget, polling more than once"; fi
if calls | grep -q "^reactions.remove .*timestamp=$PARENT name=ear"; then pass "timeout removes the ear"; else fail "timeout removes the ear"; fi

# The human adds B while the agent acks the reply it was woken for (A): the ack
# is newer than B, so a baseline that advanced on the ack would lose B for good.
reset_stub
printf '%s\n' "$ACK_TS" > "$SANDBOX/state/AGENT.$CH.posted"
printf '%s\n' "1763500100.000200" > "$SANDBOX/state/AGENT.$CH.seen"
replies "" "[$PARENT_MSG,
  {\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"reply A\"},
  {\"ts\":\"1763500200.000250\",\"user\":\"UHUMAN\",\"text\":\"reply B during ack\"},
  {\"ts\":\"$ACK_TS\",\"bot_id\":\"BSELF\",\"user\":\"UBOTSELF\",\"text\":\"ack\"},
  {\"ts\":\"1763500400.000400\",\"user\":\"UHUMAN\",\"text\":\"reply C after ack\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "2 new human replies" <<<"$OUT" && grep -q "reply B during ack" <<<"$OUT" \
   && grep -q "reply C after ack" <<<"$OUT" && ! grep -q "reply A" <<<"$OUT" \
   && calls | grep -q "^reactions.add .*timestamp=1763500200.000250 name=eyes"; then
  pass "a reply sent while the agent acked is delivered; the ack never advances the baseline"
else fail "a reply sent while the agent acked is delivered; the ack never advances the baseline ($STATUS: $OUT)"; fi

# ---- post --listen: no gap between posting and listening --------------------
reset_stub
NEW="1763502000.000100"
printf '{"ok":true,"channel":"%s","ts":"%s"}' "$CH" "$NEW" > "$SANDBOX/resp/chat.postMessage"
# The human answers before the listener's first read: the stub's thread already
# holds a reply newer than the post.
replies "@$NEW" "[{\"ts\":\"$NEW\",\"bot_id\":\"BSELF\",\"user\":\"UBOTSELF\",\"text\":\"update\"},{\"ts\":\"1763502001.000100\",\"user\":\"UHUMAN\",\"text\":\"fast answer\"}]"
run bash "$LISTEN" post --to agent --listen --interval 1 --timeout 30 'update'
if [[ $STATUS -eq 0 ]] && grep -qx "ts=$NEW" <<<"$OUT" && grep -q "fast answer" <<<"$OUT" \
   && calls | grep -q "^reactions.add .*timestamp=$NEW name=ear" \
   && calls | grep -q "^reactions.add .*timestamp=1763502001.000100 name=eyes"; then
  pass "post --listen prints the ts and catches a reply that beat the listener"
else fail "post --listen prints the ts and catches a reply that beat the listener ($STATUS: $OUT)"; fi

reset_stub
run bash "$LISTEN" post --to agent --listen --timeout bogus 'update'
if [[ $STATUS -ne 0 ]] && ! calls | grep -q '^chat.postMessage'; then
  pass "post --listen with a bad listen flag refuses before posting"
else fail "post --listen with a bad listen flag refuses before posting ($STATUS: $OUT)"; fi

# With a user token the agent's ack carries the human's own user id; only the
# post journal tells them apart.
reset_stub
ACK2="1763502100.000100"
printf '{"ok":true,"channel":"%s","ts":"%s"}' "$CH" "$ACK2" > "$SANDBOX/resp/chat.postMessage"
printf '{"ok":true,"user_id":"UHUMAN","url":"https://example.slack.com/","team":"Test"}' > "$SANDBOX/resp/auth.test"
run bash "$LISTEN" post --to agent --thread-ts "$PARENT" 'on it'
replies "" "[{\"ts\":\"$PARENT\",\"user\":\"UHUMAN\",\"text\":\"update\"},
  {\"ts\":\"1763502050.000100\",\"user\":\"UHUMAN\",\"text\":\"answered\",\"reactions\":[{\"name\":\"eyes\",\"users\":[\"UHUMAN\"]}]},
  {\"ts\":\"$ACK2\",\"user\":\"UHUMAN\",\"text\":\"on it\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 10 --timeout 30
if [[ $STATUS -eq 3 ]]; then
  pass "with a user token, the agent's own ack does not wake it"
else fail "with a user token, the agent's own ack does not wake it ($STATUS: $OUT)"; fi

# With a user token the human's own :eyes: on a later reply carries the token's
# user id; it must not move the baseline past an earlier undelivered reply.
reset_stub
printf '{"ok":true,"user_id":"UHUMAN","url":"https://example.slack.com/","team":"Test"}' > "$SANDBOX/resp/auth.test"
replies "" "[{\"ts\":\"$PARENT\",\"user\":\"UHUMAN\",\"text\":\"update\"},
  {\"ts\":\"1763502050.000100\",\"user\":\"UHUMAN2\",\"text\":\"undelivered\"},
  {\"ts\":\"1763502060.000100\",\"user\":\"UHUMAN2\",\"text\":\"later\",\"reactions\":[{\"name\":\"eyes\",\"users\":[\"UHUMAN\"]}]}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 10 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "undelivered" <<<"$OUT"; then
  pass "a hand-added :eyes: under a user token never moves the baseline"
else fail "a hand-added :eyes: under a user token never moves the baseline ($STATUS: $OUT)"; fi

# The journal lost: the :eyes: still keeps a delivered reply from coming back.
reset_stub
replies "" "[$PARENT_MSG,{\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"old\",\"reactions\":[{\"name\":\"eyes\",\"users\":[\"UBOTSELF\"]}]}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 10 --timeout 30
if [[ $STATUS -eq 3 ]]; then
  pass "without the journal, a reply carrying our :eyes: is not re-delivered"
else fail "without the journal, a reply carrying our :eyes: is not re-delivered ($STATUS: $OUT)"; fi

# ---- listen: a reply arriving mid-wait ---------------------------------------
reset_stub
replies ".1" "[$PARENT_MSG]"
replies ".2" "[$PARENT_MSG]"
replies "" "[$PARENT_MSG,{\"ts\":\"1763500500.000500\",\"user\":\"UHUMAN\",\"text\":\"later reply\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "later reply" <<<"$OUT"; then
  pass "a reply that arrives while waiting ends the listen"
else fail "a reply that arrives while waiting ends the listen ($STATUS: $OUT)"; fi

# With the nap seam unset the listener sleeps its real interval: a 1s budget at
# --interval 1 allows two reads at most, where a collapsed nap allows dozens.
reset_stub
replies "" "[$PARENT_MSG]"
run env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 1
READS="$(calls | grep -c '^conversations.replies')"
if [[ $STATUS -eq 3 && "$READS" -ge 1 && "$READS" -le 2 ]]; then
  pass "unset, the nap is the real --interval (reads in a 1s budget: $READS)"
else fail "unset, the nap is the real --interval ($STATUS, reads: $READS: $OUT)"; fi

reset_stub
run env SLACK_LISTEN_TEST_NAP=0 bash "$LISTEN" listen --to agent "$PARENT" --timeout 1
if [[ $STATUS -eq 1 ]] && grep -q "positive number" <<<"$OUT" && [[ ! -s "$SANDBOX/calls" ]]; then
  pass "a zero test nap is refused rather than spinning"
else fail "a zero test nap is refused rather than spinning ($STATUS: $OUT)"; fi

# Rate limiting is waited out, not fatal.
reset_stub
replies ".1" "[$PARENT_MSG]"
printf '{"ok":false,"error":"ratelimited"}' > "$SANDBOX/resp/conversations.replies.2"
printf '429' > "$SANDBOX/resp/conversations.replies.2.code"
printf 'HTTP/2 429\r\nRetry-After: 1\r\n' > "$SANDBOX/resp/conversations.replies.2.headers"
replies "" "[$PARENT_MSG,{\"ts\":\"1763500500.000500\",\"user\":\"UHUMAN\",\"text\":\"after 429\"}]"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "after 429" <<<"$OUT" && grep -q "Rate limited" <<<"$OUT"; then
  pass "a 429 honours Retry-After and keeps listening"
else fail "a 429 honours Retry-After and keeps listening ($STATUS: $OUT)"; fi

# Permanent API errors stop at once with a mapped hint.
reset_stub
printf '{"ok":false,"error":"thread_not_found"}' > "$SANDBOX/resp/conversations.replies"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 1 ]] && grep -q "PARENT" <<<"$OUT" && ! calls | grep -q '^reactions.add'; then
  pass "a bad ts fails before the ear goes up, with a hint"
else fail "a bad ts fails before the ear goes up, with a hint ($STATUS: $OUT)"; fi

reset_stub
replies "" "[$PARENT_MSG]"
printf '{"ok":false,"error":"missing_scope","needed":"reactions:write"}' > "$SANDBOX/resp/reactions.add"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
if [[ $STATUS -eq 1 ]] && grep -q "missing_scope" <<<"$OUT"; then
  pass "listen refuses to run without the ear rather than listening invisibly"
else fail "listen refuses to run without the ear rather than listening invisibly ($STATUS: $OUT)"; fi

# ---- one listener per role + channel ----------------------------------------
# "Listening on" prints once the ear is up — the state every signal case needs.
wait_listening() { local i=0; while ! grep -q "^Listening on" "$SANDBOX/a.out" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done; }

reset_stub
OTHER="1763500900.000900"
replies "@$PARENT" "[$PARENT_MSG]"
replies "@$OTHER" "[{\"ts\":\"$OTHER\",\"bot_id\":\"BSELF\",\"text\":\"newer\"},{\"ts\":\"1763501000.000100\",\"user\":\"UHUMAN\",\"text\":\"on the newer one\"}]"
env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 60 > "$SANDBOX/a.out" 2>&1 &
A=$!; BG_PIDS+=("$A")
wait_listening
run bash "$LISTEN" listen --to agent "$OTHER" --interval 1 --timeout 30
wait "$A"; A_STATUS=$?
if [[ $A_STATUS -eq 4 ]] && grep -q "superseded" "$SANDBOX/a.out"; then
  pass "a newer listen stops the older listener (exit 4, says superseded)"
else fail "a newer listen stops the older listener ($A_STATUS: $(cat "$SANDBOX/a.out"))"; fi
if [[ $STATUS -eq 0 ]] && grep -q "on the newer one" <<<"$OUT"; then pass "the newer listener runs normally"; else fail "the newer listener runs normally ($STATUS: $OUT)"; fi
RM_LINE="$(calls | grep -n "^reactions.remove .*timestamp=$PARENT name=ear" | cut -d: -f1 | head -n1)"
ADD_LINE="$(calls | grep -n "^reactions.add .*timestamp=$OTHER name=ear" | cut -d: -f1 | head -n1)"
if [[ -n "$RM_LINE" && -n "$ADD_LINE" && "$RM_LINE" -lt "$ADD_LINE" ]]; then
  pass "the old ear comes off before the new ear goes up"
else fail "the old ear comes off before the new ear goes up (rm:$RM_LINE add:$ADD_LINE)"; fi

# Two listeners started at once: each would find only a dead listener's record
# (cleanup slowed so both are inside it together) and both run, one unrecorded.
reset_stub
printf '999999 %s\n' "1763500050.000050" > "$SANDBOX/state/AGENT.$CH.pid"
printf '0.3' > "$SANDBOX/resp/reactions.remove.delay"
replies "" "[$PARENT_MSG]"
env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 60 > "$SANDBOX/a.out" 2>&1 &
A=$!; BG_PIDS+=("$A")
env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$OTHER" --interval 1 --timeout 60 > "$SANDBOX/b.out" 2>&1 &
B=$!; BG_PIDS+=("$B")
SURVIVOR=""; i=0
while [[ $i -lt 150 ]]; do
  ALIVE=()
  kill -0 "$A" 2>/dev/null && ALIVE+=("$A:a")
  kill -0 "$B" 2>/dev/null && ALIVE+=("$B:b")
  if [[ ${#ALIVE[@]} -eq 1 ]] && grep -q "^Listening on" "$SANDBOX/${ALIVE[0]#*:}.out"; then SURVIVOR="${ALIVE[0]%%:*}"; break; fi
  sleep 0.1; i=$((i + 1))
done
read -r REC_PID _ < "$SANDBOX/state/AGENT.$CH.pid" 2>/dev/null || REC_PID=""
if [[ -n "$SURVIVOR" && "$REC_PID" == "$SURVIVOR" ]]; then
  pass "simultaneous starts leave exactly one listener, and it is the recorded one"
else
  fail "simultaneous starts leave exactly one listener, and it is the recorded one (alive: ${ALIVE[*]-}; recorded: $REC_PID)"
  kill -TERM "$A" "$B" 2>/dev/null   # an unrecorded listener would otherwise run out its timeout
fi
run bash "$LISTEN" stop --to agent
wait "$A"; A_STATUS=$?; wait "$B"; B_STATUS=$?
if [[ $A_STATUS -eq 4 && $B_STATUS -eq 4 ]] && grep -q "Stopped the listener" <<<"$OUT" && [[ ! -f "$SANDBOX/state/AGENT.$CH.pid" ]]; then
  pass "stop then stops the survivor; no listener is left running"
else fail "stop then stops the survivor; no listener is left running ($A_STATUS/$B_STATUS: $OUT)"; fi

# SIGTERM (what `stop` and a harness kill send) removes the ear.
reset_stub
replies "" "[$PARENT_MSG]"
env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 60 > "$SANDBOX/a.out" 2>&1 &
A=$!; BG_PIDS+=("$A")
wait_listening
run bash "$LISTEN" stop --to agent
wait "$A"; A_STATUS=$?
if [[ $A_STATUS -eq 4 ]] && grep -q "Stopped the listener" <<<"$OUT" && calls | grep -q "^reactions.remove .*timestamp=$PARENT name=ear" \
   && [[ ! -f "$SANDBOX/state/AGENT.$CH.pid" ]]; then
  pass "stop sends SIGTERM; the listener removes its ear and pid file"
else fail "stop sends SIGTERM; the listener removes its ear and pid file ($A_STATUS: $OUT / $(cat "$SANDBOX/a.out"))"; fi

# A terminal Ctrl-C signals the foreground process group; a plain `kill -INT`
# to a background job is ignored, so reproduce it with job control.
reset_stub
replies "" "[$PARENT_MSG]"
set -m
env -u SLACK_LISTEN_TEST_NAP bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 60 > "$SANDBOX/a.out" 2>&1 &
A=$!
set +m
BG_PIDS+=("$A")
wait_listening
kill -INT -- "-$A" 2>/dev/null
wait "$A"; A_STATUS=$?
if [[ $A_STATUS -eq 4 ]] && grep -q "SIGINT" "$SANDBOX/a.out" && calls | grep -q "^reactions.remove .*timestamp=$PARENT name=ear"; then
  pass "Ctrl-C (group SIGINT) removes the ear"
else fail "Ctrl-C (group SIGINT) removes the ear ($A_STATUS: $(cat "$SANDBOX/a.out"))"; fi

# SIGKILL skips the trap; the next listener clears the ear left behind.
reset_stub
printf '999999 %s\n' "$PARENT" > "$SANDBOX/state/AGENT.$CH.pid"
replies "@$OTHER" "[{\"ts\":\"$OTHER\",\"bot_id\":\"BSELF\",\"text\":\"newer\"},{\"ts\":\"1763501000.000100\",\"user\":\"UHUMAN\",\"text\":\"hi\"}]"
run bash "$LISTEN" listen --to agent "$OTHER" --interval 1 --timeout 30
if [[ $STATUS -eq 0 ]] && grep -q "dead listener" <<<"$OUT" && calls | grep -q "^reactions.remove .*timestamp=$PARENT name=ear"; then
  pass "a dead listener's stale ear is cleared by the next listen"
else fail "a dead listener's stale ear is cleared by the next listen ($STATUS: $OUT)"; fi

# A failed ear removal is kept on record until a later stop or listen manages it.
reset_stub
replies "" "[$PARENT_MSG,{\"ts\":\"1763500100.000200\",\"user\":\"UHUMAN\",\"text\":\"hi\"}]"
printf '{"ok":false,"error":"internal_error"}' > "$SANDBOX/resp/reactions.remove"
run bash "$LISTEN" listen --to agent "$PARENT" --interval 1 --timeout 30
run bash "$LISTEN" stop --to agent
if [[ $STATUS -eq 0 ]] && grep -q "still could not remove" <<<"$OUT"; then
  pass "a stop whose retry also fails says so and keeps the record"
else fail "a stop whose retry also fails says so and keeps the record ($STATUS: $OUT)"; fi
rm -f "$SANDBOX/resp/reactions.remove"; : > "$SANDBOX/calls"
run bash "$LISTEN" stop --to agent
if [[ $STATUS -eq 0 ]] && grep -q "Cleared the :ear: left on $PARENT" <<<"$OUT" \
   && calls | grep -q "^reactions.remove .*timestamp=$PARENT name=ear"; then
  pass "an ear whose removal failed at exit is removed by a later stop"
else fail "an ear whose removal failed at exit is removed by a later stop ($STATUS: $OUT)"; fi
: > "$SANDBOX/calls"
run bash "$LISTEN" stop --to agent
if grep -q "No listener" <<<"$OUT" && ! calls | grep -q "^reactions.remove"; then
  pass "once removed, the stale record is gone"
else fail "once removed, the stale record is gone ($STATUS: $OUT)"; fi

# A recycled pid in the pid file is never signalled.
reset_stub
sleep 30 & DECOY=$!; BG_PIDS+=("$DECOY")
printf '%s %s\n' "$DECOY" "$PARENT" > "$SANDBOX/state/AGENT.$CH.pid"
run bash "$LISTEN" stop --to agent
if kill -0 "$DECOY" 2>/dev/null; then pass "a pid that is not a listener is never signalled"; else fail "a pid that is not a listener is never signalled"; fi
kill "$DECOY" 2>/dev/null

# ---- documented defaults have one source ------------------------------------
# docs/compounding.md: the defaults live in listen.sh; SKILL.md and the README
# quote them in prose, so a canary asserts agreement.
SCRIPT_INTERVAL="$(sed -n 's/^DEFAULT_INTERVAL=\([0-9]*\)$/\1/p' "$LISTEN")"
SCRIPT_TIMEOUT="$(sed -n 's/^DEFAULT_TIMEOUT="\([0-9a-z]*\)"$/\1/p' "$LISTEN")"
for doc in "$SCRIPT_DIR/../skills/listen-slack/SKILL.md" "$SCRIPT_DIR/../README.md"; do
  label="$(basename "$doc")"
  if [[ -n "$SCRIPT_INTERVAL" ]] && grep -q "default \`$SCRIPT_INTERVAL\`" "$doc" \
     && [[ -n "$SCRIPT_TIMEOUT" ]] && grep -q "default \`$SCRIPT_TIMEOUT\`" "$doc"; then
    pass "$label quotes the shipped defaults (interval $SCRIPT_INTERVAL, timeout $SCRIPT_TIMEOUT)"
  else
    fail "$label quotes the shipped defaults (interval '$SCRIPT_INTERVAL', timeout '$SCRIPT_TIMEOUT' not both found)"
  fi
done

# ---- summary ----------------------------------------------------------------
echo ""
echo "$PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  printf 'Failed: %s\n' "${FAILED_CASES[@]}"
  exit 1
fi
exit 0
