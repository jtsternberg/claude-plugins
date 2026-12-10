#!/usr/bin/env bash
# =============================================================================
# Every hotline script that reads Claude Code's own state looks in the same
# config dirs, in the same order: $CLAUDE_CONFIG_DIR (default ~/.claude), then
# $HOTLINE_CLAUDE_CONFIG_DIRS. Fake config dirs in a temp HOME; no live session.
#
# Each case runs under env -u for every config var and sets only what it is about: JT's
# shell exports HOTLINE_CLAUDE_CONFIG_DIRS pointing at the REAL dirs, so an
# unsanitized run would search the real ~/.claude-alt.
# =============================================================================
set -u
TMP_ROOT="${TMPDIR:-/tmp}"; TMP_ROOT=${TMP_ROOT%/}
HOTLINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$HOTLINE_DIR/scripts"
PASS=0; FAIL=0; FAILED_CASES=()
pass() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_CASES+=("$1"); echo "  ✗ $1"; [[ -n "${2:-}" ]] && echo "    $2"; return 0; }
eq() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1" "want [$3] got [$2]"; fi; }

T=$(mktemp -d "$TMP_ROOT"/hotline-cfgdirs-XXXXXX)
T=$(cd -P "$T" && pwd -P)
SERVER_PID=""
trap '[[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$T"' EXIT
H="$T/home"; ALT="$H/.claude-alt"; WS="$T/ws"
mkdir -p "$H/.claude/projects" "$ALT/projects" "$WS"
ENC=$(printf '%s' "$WS" | sed 's|[^a-zA-Z0-9]|-|g')
SID="deadbeef-1111-2222-3333-444444444444"

# Run with a clean config environment: run [VAR=value ...] -- cmd...
run() {
  local -a sets=()
  while [[ "$1" != "--" ]]; do sets+=("$1"); shift; done; shift
  env -u CLAUDE_CONFIG_DIR -u AGENT_CLAUDE_CONFIG_DIRS -u HOTLINE_CLAUDE_CONFIG_DIRS -u HOTLINE_CLAUDE_CONFIG_DIR \
    -u HOTLINE_PROJECTS_ROOT -u HOTLINE_CALLER_SESSION_ID -u CODEX_THREAD_ID \
    HOME="$H" ${sets[@]+"${sets[@]}"} "$@"
}

echo "claude-config-dirs.sh"
ln -s "$ALT" "$H/alt-link"
eq "default is ~/.claude alone" "$(run -- bash "$S/claude-config-dirs.sh")" "$H/.claude"
eq "CLAUDE_CONFIG_DIR replaces the default, extras follow in order, dupes and empties drop" \
  "$(run CLAUDE_CONFIG_DIR="$T/custom" HOTLINE_CLAUDE_CONFIG_DIRS="$ALT::$H/alt-link:$T/custom/:$H/.claude" -- bash "$S/claude-config-dirs.sh" | tr '\n' ' ')" \
  "$T/custom $ALT $H/.claude "

eq "AGENT_CLAUDE_CONFIG_DIRS is the extra-dir list" \
  "$(run AGENT_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$S/claude-config-dirs.sh" | tr '\n' ' ')" "$H/.claude $ALT "
eq "AGENT_CLAUDE_CONFIG_DIRS wins over the hotline-named fallback" \
  "$(run AGENT_CLAUDE_CONFIG_DIRS="$ALT" HOTLINE_CLAUDE_CONFIG_DIRS="$T/other" -- bash "$S/claude-config-dirs.sh" | tr '\n' ' ')" "$H/.claude $ALT "
eq "HOTLINE_CLAUDE_CONFIG_DIRS still works when the neutral var is unset" \
  "$(run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$S/claude-config-dirs.sh" | tr '\n' ' ')" "$H/.claude $ALT "

echo "transcript-path.sh"
TP=(bash "$S/transcript-path.sh" --cwd "$WS" --session "$SID")
eq "no transcript anywhere → primary dir" "$(run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- "${TP[@]}")" "$H/.claude/projects/$ENC/$SID.jsonl"
mkdir -p "$ALT/projects/$ENC"; echo '{"cwd":"'"$WS"'"}' > "$ALT/projects/$ENC/$SID.jsonl"
eq "transcript only in an extra dir → that dir" "$(run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- "${TP[@]}")" "$ALT/projects/$ENC/$SID.jsonl"
eq "extra dir not listed → primary" "$(run -- "${TP[@]}")" "$H/.claude/projects/$ENC/$SID.jsonl"
eq "HOTLINE_CLAUDE_CONFIG_DIR override still wins" "$(run HOTLINE_CLAUDE_CONFIG_DIR="$T/o" HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- "${TP[@]}")" "$T/o/projects/$ENC/$SID.jsonl"

echo "resolve-workspace.sh"
eq "session id whose transcript is in an extra dir resolves its workspace" \
  "$(cd "$T" && run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$HOTLINE_DIR/skills/dial/scripts/resolve-workspace.sh" "$SID" 2>/dev/null)" "$WS"

echo "session-init.sh"
OUT=$(cd "$WS" && run CLAUDE_CODE_SESSION_ID="$SID" HOTLINE_SESSION_CACHE_DIR="$T" HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$S/session-init.sh" --expanded)
eq "native identity finds its transcript in an extra dir" "$(jq -r .transcript_path <<<"$OUT")" "$ALT/projects/$ENC/$SID.jsonl"

echo "session-discover.sh"
FP="hotline-fp-$RANDOM$RANDOM"
SID2="deadbeef-5555-6666-7777-888888888888"
echo "{\"msg\":\"$FP\"}" > "$ALT/projects/$ENC/$SID2.jsonl"
eq "fingerprint planted in an extra dir's transcript is found" \
  "$(cd "$WS" && run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$S/session-discover.sh" "$FP" 2>/dev/null)" "$SID2"

echo "ambiguity"
mkdir -p "$H/.claude/projects/$ENC"; cp "$ALT/projects/$ENC/$SID.jsonl" "$H/.claude/projects/$ENC/"
run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- "${TP[@]}" >/dev/null 2>&1
eq "transcript-path.sh refuses an id in two config dirs" "$?" "1"
ERR=$(cd "$T" && run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" -- bash "$HOTLINE_DIR/skills/dial/scripts/resolve-workspace.sh" "$SID" 2>&1 >/dev/null)
if [[ "$ERR" == *ambiguous* ]]; then pass "resolve-workspace.sh refuses an id in two config dirs"; else fail "resolve-workspace.sh refuses an id in two config dirs" "$ERR"; fi
rm -rf "$H/.claude/projects/$ENC"

# A second account commonly symlinks projects/ to the first's, so one transcript
# is reachable through both dirs: that is one session, not two.
echo "shared projects/ (symlinked)"
SH="$T/shared"; mkdir -p "$SH/.claude/projects/$ENC" "$SH/.claude-alt"
ln -s "$SH/.claude/projects" "$SH/.claude-alt/projects"
echo '{"cwd":"'"$WS"'"}' > "$SH/.claude/projects/$ENC/$SID.jsonl"
eq "transcript-path.sh: one file through two dirs is not ambiguous" \
  "$(run HOME="$SH" HOTLINE_CLAUDE_CONFIG_DIRS="$SH/.claude-alt" -- "${TP[@]}" 2>&1)" "$SH/.claude/projects/$ENC/$SID.jsonl"
eq "resolve-workspace.sh: one file through two dirs is not ambiguous" \
  "$(cd "$T" && run HOME="$SH" HOTLINE_CLAUDE_CONFIG_DIRS="$SH/.claude-alt" -- bash "$HOTLINE_DIR/skills/dial/scripts/resolve-workspace.sh" "$SID" 2>&1)" "$WS"

# A claude.ai link names a Remote Control session (cse_<id>); the local transcript
# that session is bridged to records it in "bridge-session" lines.
echo "hotline_claude_resolve_link"
CSE="01ABCDEFGHJKMNPQRSTVWXYZ"
LA="aaaaaaaa-1111-4111-8111-111111111111"; LB="bbbbbbbb-2222-4222-8222-222222222222"
LC="cccccccc-3333-4333-8333-333333333333"; LD="dddddddd-4444-4444-8444-444444444444"
LP="$T/link"; mkdir -p "$LP/.claude/projects/$ENC" "$LP/.claude/projects/-other" "$LP/alt/projects/-x"
bridge() {  # bridge <file> <sessionId> <cse> <seq...>: noise first, so the record sits deep
  local f="$1" sid="$2" c="$3" s; shift 3
  printf '{"type":"user","sessionId":"%s","cwd":"%s","message":{"content":"hi"}}\n' "$sid" "$WS" >> "$f"
  for s in "$@"; do
    printf '{"type":"bridge-session","sessionId":"%s","bridgeSessionId":"cse_%s","lastSequenceNum":%s}\n' "$sid" "$c" "$s" >> "$f"
  done
}
bridge "$LP/.claude/projects/$ENC/$LA.jsonl" "$LA" "$CSE" 0 5 12
bridge "$LP/.claude/projects/-other/$LB.jsonl" "$LB" "$CSE" 0 40 230
# A fork copies its parent's lines, sessionId and all: a higher seq that is not its own.
bridge "$LP/.claude/projects/-other/$LC.jsonl" "$LA" "$CSE" 9999
# Mentioned only inside a message (escaped JSON), never as a record.
printf '{"type":"user","sessionId":"%s","message":{"content":"{\\"bridgeSessionId\\":\\"cse_%s\\"}"}}\n' "$LD" "$CSE" \
  > "$LP/.claude/projects/-other/$LD.jsonl"
rl() { run HOME="$LP" "$@" -- bash -c 'source "$1"; hotline_claude_resolve_link "$2"' _ "$S/claude-config-dirs.sh" "$REF"; }
for REF in "https://claude.ai/code/session_$CSE" "https://claude.ai/code/session_$CSE?tab=1" \
  "https://claude.ai/code/session_$CSE/" "https://claude.ai/code/session_$CSE#frag" \
  "claude.ai/code/session_$CSE" "https://claude.ai/code/cshk_${CSE}TailOfTheShareKey9" \
  "session_$CSE" "cse_$CSE" "cshk_${CSE}Zz"; do
  eq "resolves $REF to the session with the highest lastSequenceNum" "$(rl 2>/dev/null)" "$LB"
done
REF="session_$CSE"; ERR=$(rl 2>&1 >/dev/null)
if [[ "$ERR" == *"$LA"* && "$ERR" != *"$LC"* && "$ERR" != *"$LD"* ]]; then
  pass "the other real candidate is named on stderr; fork copy and message mention are not"
else fail "the other real candidate is named on stderr; fork copy and message mention are not" "$ERR"; fi
rl >/dev/null 2>&1; eq "resolved → 0" "$?" "0"

TIE="01TIETIETIETIETIETIETIE9"
bridge "$LP/.claude/projects/$ENC/$LA.jsonl" "$LA" "$TIE" 7
bridge "$LP/alt/projects/-x/$LD.jsonl" "$LD" "$TIE" 7
touch -t 202601010000 "$LP/.claude/projects/$ENC/$LA.jsonl"
REF="cse_$TIE"
eq "seq tie → newest mtime, across config dirs" "$(rl AGENT_CLAUDE_CONFIG_DIRS="$LP/alt" 2>/dev/null)" "$LD"
eq "an unlisted config dir is not searched" "$(rl 2>/dev/null)" "$LA"
ln -s "$LP/.claude/projects" "$LP/alt2"; mkdir -p "$LP/shared"; ln -s "$LP/.claude/projects" "$LP/shared/projects"
ERR=$(rl AGENT_CLAUDE_CONFIG_DIRS="$LP/shared" 2>&1 >/dev/null)
eq "one transcript through two config dirs is one candidate" "$ERR" ""

for REF in "$LA" "worker" "session_short" "cse_01ABC" "cshk_" "https://example.com/code/session_$CSE" ""; do
  OUT=$(rl 2>&1); RC=$?
  eq "not a link ($REF) → 1, silent" "$RC:$OUT" "1:"
done
for REF in "https://claude.ai/code/session_short" "https://claude.ai/code/cshk_01AB?x=1" "https://claude.ai/code/"; do
  OUT=$(rl 2>/dev/null); RC=$?; ERR=$(rl 2>&1 >/dev/null)
  eq "claude.ai URL with an unreadable id ($REF) → 3, reason on stderr" "$RC:$OUT:${ERR:+err}" "3::err"
done
REF="https://claude.ai/code/session_01NOPENOPENOPENOPENOPENO"
OUT=$(rl 2>/dev/null); RC=$?; ERR=$(rl 2>&1 >/dev/null)
eq "link with no local transcript → 3, nothing on stdout" "$RC:$OUT" "3:"
if [[ "$ERR" == *"on this machine"* ]]; then pass "no-match message says links resolve only for local transcripts"
else fail "no-match message says links resolve only for local transcripts" "$ERR"; fi

echo "resolve-workspace.sh (link)"
eq "a link resolves to its session's workspace" \
  "$(cd "$T" && run HOME="$LP" -- bash "$HOTLINE_DIR/skills/dial/scripts/resolve-workspace.sh" "https://claude.ai/code/session_$TIE" 2>/dev/null)" "$WS"
ERR=$(cd "$T" && run HOME="$LP" -- bash "$HOTLINE_DIR/skills/dial/scripts/resolve-workspace.sh" "session_01NOPENOPENOPENOPENOPENO" 2>&1 >/dev/null)
if [[ "$ERR" == *"on this machine"* ]]; then pass "resolve-workspace.sh refuses a link with no local transcript"
else fail "resolve-workspace.sh refuses a link with no local transcript" "$ERR"; fi

echo "switchboard server.js"
if command -v node >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  PORT=$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
  mkdir -p "$H/.agents-hotline/sessions"
  run HOTLINE_CLAUDE_CONFIG_DIRS="$ALT" HOTLINE_SESSIONS_DIR="$H/.agents-hotline/sessions" -- \
    node "$HOTLINE_DIR/skills/switchboard/scripts/server.js" --port="$PORT" > "$T/sb.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:$PORT/api/calls" >/dev/null 2>&1 && break; sleep 0.25; done
  CODE=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/api/transcript?session=$SID")
  eq "serves a transcript that lives in an extra dir" "$CODE" "200"
  kill "$SERVER_PID" 2>/dev/null; SERVER_PID=""

  # Shared projects/: discovery must list a traced call once, not once per dir.
  DSID="deadbeef-9999-aaaa-bbbb-cccccccccccc"
  echo '{"type":"user","cwd":"'"$WS"'","timestamp":"2026-07-02T11:00:00Z","message":{"role":"user","content":"/hotline:hotline-ringing [CALL_ID: abc123] [MODE: work_order] [CALLER: /tmp/caller-ws] [SESSION: aaaaaaaa-1111-2222-3333-444444444444] do it"}}' \
    > "$SH/.claude/projects/$ENC/$DSID.jsonl"
  mkdir -p "$SH/.agents-hotline/sessions"
  PORT=$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
  run HOME="$SH" HOTLINE_CLAUDE_CONFIG_DIRS="$SH/.claude-alt" HOTLINE_SESSIONS_DIR="$SH/.agents-hotline/sessions" -- \
    node "$HOTLINE_DIR/skills/switchboard/scripts/server.js" --port="$PORT" > "$T/sb2.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 40); do curl -sf "http://127.0.0.1:$PORT/api/calls" >/dev/null 2>&1 && break; sleep 0.25; done
  eq "shared projects/ lists a discovered call once" \
    "$(curl -sf "http://127.0.0.1:$PORT/api/calls" | jq --arg s "$DSID" '[.calls[] | select(.callee.session_id == $s)] | length')" "1"
else
  echo "  SKIP: node or curl not available"
fi

echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || { printf '  failed: %s\n' "${FAILED_CASES[@]}"; exit 1; }
