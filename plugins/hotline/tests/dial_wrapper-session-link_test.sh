#!/usr/bin/env bash
# =============================================================================
# dial.sh wrapper regression tests — a claude.ai link (session_/cshk_ URL or bare
# id) in --target or --resume is the local session UUID its transcript's
# bridge-session record names, resolved before anything reads it as a session id.
#
# One shard of the dial_wrapper suite; the stubs live in lib/dial-wrapper-harness.sh.
# =============================================================================
set -u
FAKE_CLAUDE_PID=990008
# shellcheck source=lib/dial-wrapper-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/dial-wrapper-harness.sh"

echo "dial.sh claude.ai session links:"

CSE="01LINKLINKLINKLINKLINK42"
LSID="5bf84393-48ff-4352-8b52-eb5d05366066"

argv_claude() {   # argv_claude <bin-dir> <log>
  mkdir -p "$1"
  cat > "$1/claude" <<EOF
#!/usr/bin/env bash
{ printf '%s\n' "\$@"; printf -- '--END--\n'; } >> "$2"
SID="\${FAKE_CLAUDE_SESSION_ID:-aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee}"
printf '{"type":"system","session_id":"%s"}\n' "\$SID"
printf '{"type":"result","session_id":"%s","result":"ok","num_turns":1}\n' "\$SID"
EOF
  chmod +x "$1/claude"
}
link_env() {  # → scratch root whose ~/.claude holds LSID's transcript, bridged to CSE
  local t real f
  t=$(new_env); note_leak "$t"
  argv_claude "$t/bin" "$t/argv.log"; make_ps "$t/bin"
  real=$(cd "$t/target" && pwd -P)
  f="$t/home/.claude/projects/$(printf '%s' "$real" | sed 's|[^a-zA-Z0-9]|-|g')/$LSID.jsonl"
  mkdir -p "$(dirname "$f")"
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":{"content":"earlier"}}\n' "$LSID" "$real" > "$f"
  printf '{"type":"bridge-session","sessionId":"%s","bridgeSessionId":"cse_%s","lastSequenceNum":3}\n' "$LSID" "$CSE" >> "$f"
  echo "$t"
}
link_dial() {  # link_dial <scratch> <dial args...>
  local t="$1"; shift
  env PATH="$t/bin:$PATH" HOME="$t/home" CMUX_FAKE_STATE="$t" \
    HOTLINE_CALLER_SESSION_ID="caller-link-$RANDOM" HOTLINE_PENDING_DIR="$t/pending" \
    bash "$DIAL" --label "link probe" --mode quick --headless --prompt hi --boot-timeout 8 "$@" 2>"$t/err.txt"
}
resumed() { grep -A1 -x -- '--resume' "$1/argv.log" 2>/dev/null | tail -1; }

t=$(link_env)
out=$(link_dial "$t" --target "https://claude.ai/code/session_$CSE?from=share")
call_dir=$(jq -r '.call_dir // empty' <<<"$out" 2>/dev/null); [[ -n "$call_dir" ]] && note_leak "$call_dir"
[[ "$(resumed "$t")" == "$LSID" ]]
check "--target <session URL> resumes the bridged local session" $? "out=$out argv=$(cat "$t/argv.log" 2>/dev/null)"

t=$(link_env)
out=$(link_dial "$t" --resume "cshk_${CSE}ShareKeyTail")
call_dir=$(jq -r '.call_dir // empty' <<<"$out" 2>/dev/null); [[ -n "$call_dir" ]] && note_leak "$call_dir"
[[ "$(resumed "$t")" == "$LSID" ]]
check "--resume <bare share id> resumes the bridged local session" $? "out=$out argv=$(cat "$t/argv.log" 2>/dev/null)"

t=$(link_env)
out=$(link_dial "$t" --target "https://claude.ai/code/session_01NOPENOPENOPENOPENOPENO")
[[ "$(jq -r .stage <<<"$out")" == resolve && "$(jq -r .detail <<<"$out")" == *"on this machine"* && ! -s "$t/argv.log" ]]
check "a link with no local transcript is a resolve error, nothing launched" $? "out=$out"

t=$(link_env)
out=$(link_dial "$t" --target "https://claude.ai/code/session_short")
[[ "$(jq -r .stage <<<"$out")" == resolve && ! -s "$t/argv.log" ]]
check "a claude.ai URL with an unreadable id is a resolve error, not a workspace name" $? "out=$out"

t=$(link_env)
out=$(env PATH="$t/bin:$PATH" HOME="$t/home" HOTLINE_CALLER_SESSION_ID="caller-link-r" \
  bash "$DIAL" --label "link probe" --mode quick --prompt hi --remote somebox \
  --target "https://claude.ai/code/session_$CSE" 2>"$t/err.txt")
[[ "$(jq -r .stage <<<"$out")" == args && "$(jq -r .detail <<<"$out")" == *"this machine"* ]]
check "--remote refuses a link: it would resolve against this machine's transcripts" $? "out=$out"

dial_wrapper_finish
