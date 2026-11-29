#!/usr/bin/env bash
# =============================================================================
# Tests for hotline call-status: the shared call-registry reader and the
# read-only skill script that prints its records as JSON lines.
#
# Every case runs against a COPY of tests/fixtures/call-registry in a temp dir
# pointed at by HOTLINE_SESSIONS_DIR, so the real ~/.agents-hotline registry is
# never read or touched.
#
# Usage: bash plugins/hotline/tests/call-status_test.sh
# Exit 0 on success; exit 1 with failing case names on any failure.
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES="$SCRIPT_DIR/fixtures/call-registry"
SHAPES="$SCRIPT_DIR/fixtures/call-registry-shapes"
CALL_STATUS="$SCRIPT_DIR/../skills/call-status/scripts/call-status.sh"

PASS=0
FAIL=0
FAILED_CASES=()

pass() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL + 1)); FAILED_CASES+=("$1"); echo "  ✗ $1"; }

if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not available"
  exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
  echo "SKIP: jq not available"
  exit 0
fi

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

REGISTRY="$SANDBOX/sessions"
mkdir -p "$REGISTRY"
cp "$FIXTURES"/*.json "$REGISTRY/"

CALLER_SID="aaaaaaaa-1111-2222-3333-444444444444"
CALLEE_ONE="bbbbbbbb-5555-6666-7777-888888888888"
CALLEE_TWO="cccccccc-9999-aaaa-bbbb-cccccccccccc"
LEGACY_CALLER="dddddddd-0000-1111-2222-333333333333"
LEGACY_CALLEE="eeeeeeee-4444-5555-6666-777777777777"

# ---- run once against the full fixture registry -----------------------------

OUT="$SANDBOX/out.jsonl"
ERR="$SANDBOX/out.err"
HOTLINE_SESSIONS_DIR="$REGISTRY" bash "$CALL_STATUS" > "$OUT" 2> "$ERR"
STATUS=$?

if [[ $STATUS -eq 0 ]]; then
  pass "malformed file alongside valid ones is not fatal (exit 0)"
else
  fail "malformed file alongside valid ones is not fatal (exit 0, got: $STATUS)"
fi

if [[ $(wc -l < "$OUT" | tr -d ' ') == "3" ]]; then
  pass "every valid entry survives the malformed one (3 records)"
else
  fail "every valid entry survives the malformed one (3 records, got: $(wc -l < "$OUT" | tr -d ' '))"
fi

if grep -q "ffffffff-8888-9999-aaaa-bbbbbbbbbbbb.json" "$ERR"; then
  pass "malformed file is named in a stderr warning"
else
  fail "malformed file is named in a stderr warning (stderr: $(cat "$ERR"))"
fi

if ! jq -e . "$OUT" >/dev/null 2>&1; then
  fail "every line is valid JSON"
else
  pass "every line is valid JSON"
fi

# ---- case: one caller with multiple callees ---------------------------------

MULTI=$(jq -r --arg c "$CALLER_SID" 'select(.caller_session_id==$c) | .callee_session_id' "$OUT" | sort | tr '\n' ' ')
EXPECTED_MULTI=$(printf '%s\n%s\n' "$CALLEE_ONE" "$CALLEE_TWO" | sort | tr '\n' ' ')
if [[ "$MULTI" == "$EXPECTED_MULTI" ]]; then
  pass "one caller yields both of its callees"
else
  fail "one caller yields both of its callees (got: $MULTI)"
fi

ONE=$(jq -c --arg s "$CALLEE_ONE" 'select(.callee_session_id==$s)' "$OUT")
if [[ $(jq -r '.target' <<<"$ONE") == "/tmp/callee-one" \
   && $(jq -r '.caller_path' <<<"$ONE") == "/tmp/boss-ws" \
   && $(jq -r '.host_handle' <<<"$ONE") == "surface-uuid-one" \
   && $(jq -r '.transport' <<<"$ONE") == "cmux" \
   && $(jq -r '.mode' <<<"$ONE") == "work_order" \
   && $(jq -r '.last_contact' <<<"$ONE") == "1750000300" ]]; then
  pass "first callee record carries exact target, host handle, transport, mode, last contact"
else
  fail "first callee record carries exact target, host handle, transport, mode, last contact (got: $ONE)"
fi

TWO=$(jq -c --arg s "$CALLEE_TWO" 'select(.callee_session_id==$s)' "$OUT")
if [[ $(jq -r '.host_handle' <<<"$TWO") == "herdr-agent-two" \
   && $(jq -r '.transport' <<<"$TWO") == "herdr" \
   && $(jq -r '.remote' <<<"$TWO") == "linuxbox" ]]; then
  pass "second callee record carries the herdr handle and remote box"
else
  fail "second callee record carries the herdr handle and remote box (got: $TWO)"
fi

# ---- case: legacy entry (no caller_session_id) ------------------------------
# Pre-0.31.0 files carry neither caller_session_id nor transport/surface_ref;
# the filename has always been the caller's session id.

LEGACY=$(jq -c --arg s "$LEGACY_CALLEE" 'select(.callee_session_id==$s)' "$OUT")
if [[ $(jq -r '.caller_session_id' <<<"$LEGACY") == "$LEGACY_CALLER" \
   && $(jq -r '.target' <<<"$LEGACY") == "/tmp/legacy-callee" \
   && $(jq -r '.host_handle' <<<"$LEGACY") == "" \
   && $(jq -r '.transport' <<<"$LEGACY") == "" ]]; then
  pass "legacy entry takes its caller session id from the filename"
else
  fail "legacy entry takes its caller session id from the filename (got: $LEGACY)"
fi

# ---- case: read-only --------------------------------------------------------

BEFORE=$(cd "$REGISTRY" && ls -1 | while read -r f; do printf '%s ' "$(cksum < "$f")"; done)
HOTLINE_SESSIONS_DIR="$REGISTRY" bash "$CALL_STATUS" >/dev/null 2>&1
AFTER=$(cd "$REGISTRY" && ls -1 | while read -r f; do printf '%s ' "$(cksum < "$f")"; done)
if [[ "$BEFORE" == "$AFTER" ]]; then
  pass "registry bytes are untouched"
else
  fail "registry bytes are untouched"
fi

# ---- case: empty registry ---------------------------------------------------

EMPTY_DIR="$SANDBOX/empty"
mkdir -p "$EMPTY_DIR"
EMPTY_OUT=$(HOTLINE_SESSIONS_DIR="$EMPTY_DIR" bash "$CALL_STATUS" 2>/dev/null)
EMPTY_STATUS=$?
if [[ $EMPTY_STATUS -eq 0 && -z "$EMPTY_OUT" ]]; then
  pass "empty registry gives empty output and exit 0"
else
  fail "empty registry gives empty output and exit 0 (status: $EMPTY_STATUS, out: $EMPTY_OUT)"
fi

# ---- case: missing registry -------------------------------------------------

GONE_OUT=$(HOTLINE_SESSIONS_DIR="$SANDBOX/never-existed" bash "$CALL_STATUS" 2>/dev/null)
GONE_STATUS=$?
if [[ $GONE_STATUS -eq 0 && -z "$GONE_OUT" ]]; then
  pass "missing registry gives empty output and exit 0"
else
  fail "missing registry gives empty output and exit 0 (status: $GONE_STATUS, out: $GONE_OUT)"
fi

# ---- case: skill script runs from any working directory ---------------------

CWD_OUT=$(cd / && HOTLINE_SESSIONS_DIR="$REGISTRY" bash "$CALL_STATUS" 2>/dev/null | wc -l | tr -d ' ')
if [[ "$CWD_OUT" == "3" ]]; then
  pass "skill script resolves the shared reader from any cwd"
else
  fail "skill script resolves the shared reader from any cwd (got: $CWD_OUT)"
fi

# ---- case: --plugin-root addresses the shared reader ------------------------
# How the skill invokes it: the plugin root is handed in rather than counted out
# in parent directories.

ROOT_OUT=$(cd / && HOTLINE_SESSIONS_DIR="$REGISTRY" bash "$CALL_STATUS" \
  --plugin-root "$SCRIPT_DIR/.." 2>/dev/null | wc -l | tr -d ' ')
if [[ "$ROOT_OUT" == "3" ]]; then
  pass "--plugin-root resolves the shared reader"
else
  fail "--plugin-root resolves the shared reader (got: $ROOT_OUT)"
fi

BOGUS_ERR=$(HOTLINE_SESSIONS_DIR="$REGISTRY" bash "$CALL_STATUS" \
  --plugin-root "$SANDBOX/no-such-plugin" 2>&1 >/dev/null)
BOGUS_STATUS=$?
if [[ $BOGUS_STATUS -eq 1 && "$BOGUS_ERR" == *"no-such-plugin/scripts/call-registry.mjs"* ]]; then
  pass "a wrong --plugin-root fails loudly instead of being ignored"
else
  fail "a wrong --plugin-root fails loudly instead of being ignored (status: $BOGUS_STATUS, err: $BOGUS_ERR)"
fi

# --plugin-root with no value used to leave the arg list untouched and spin
# forever (`shift 2 || true` with one arg left), so this case is bounded by a
# timeout on purpose: a regression hangs the suite rather than failing it. Base
# macOS ships neither `timeout` nor `gtimeout`, and running the case unbounded
# there would hang the whole run — so it self-skips instead.
TIMEOUT_BIN=""
for t in timeout gtimeout; do
  if command -v "$t" >/dev/null 2>&1; then TIMEOUT_BIN="$t"; break; fi
done
if [[ -z "$TIMEOUT_BIN" ]]; then
  echo "  ⚠ SKIP — neither timeout nor gtimeout available, so the hang case cannot be bounded"
else
  MISSING_ERR=$(HOTLINE_SESSIONS_DIR="$REGISTRY" "$TIMEOUT_BIN" 5 bash "$CALL_STATUS" --plugin-root 2>&1 >/dev/null)
  MISSING_STATUS=$?
  if [[ $MISSING_STATUS -eq 2 && "$MISSING_ERR" == *"--plugin-root needs a directory"* ]]; then
    pass "--plugin-root with no value exits 2 instead of looping"
  else
    fail "--plugin-root with no value exits 2 instead of looping (status: $MISSING_STATUS, err: $MISSING_ERR)"
  fi
fi

# ---- case: degenerate registry shapes ---------------------------------------
# A top-level `null` parses fine, so the reader's `reg &&` guards are what keep
# it from taking down the whole run; a connection that is not an object costs
# only itself.

SHAPES_DIR="$SANDBOX/shapes"
mkdir -p "$SHAPES_DIR"
cp "$SHAPES"/*.json "$SHAPES_DIR/"
SHAPES_OUT="$SANDBOX/shapes.jsonl"
SHAPES_ERR="$SANDBOX/shapes.err"
HOTLINE_SESSIONS_DIR="$SHAPES_DIR" bash "$CALL_STATUS" > "$SHAPES_OUT" 2> "$SHAPES_ERR"
SHAPES_STATUS=$?

if [[ $SHAPES_STATUS -eq 0 ]]; then
  pass "a null-bodied registry file does not take down the run (exit 0)"
else
  fail "a null-bodied registry file does not take down the run (exit 0, got: $SHAPES_STATUS, err: $(cat "$SHAPES_ERR"))"
fi

if [[ $(jq -r 'select(.callee_session_id=="99999999-aaaa-bbbb-cccc-dddddddddddd") | .target' "$SHAPES_OUT") == "/tmp/good-conn"    && $(wc -l < "$SHAPES_OUT" | tr -d ' ') == "1" ]]; then
  pass "the valid connection beside a non-object one survives (1 record)"
else
  fail "the valid connection beside a non-object one survives (1 record, got: $(cat "$SHAPES_OUT"))"
fi

if grep -q "connection /tmp/string-conn: not an object" "$SHAPES_ERR"; then
  pass "a non-object connection is named in a stderr warning"
else
  fail "a non-object connection is named in a stderr warning (stderr: $(cat "$SHAPES_ERR"))"
fi

# ---- case: "You should know" notes on a Claude callee ------------------------
# A note that landed after the callee's final STATUS, when its waiter had already
# returned, reaches whoever asks for status next. Scratch HOME + fixture store only.

YH="$SANDBOX/ysk-home"; mkdir -p "$YH/.claude/plugins/store"
YREG="$SANDBOX/ysk-sessions"; mkdir -p "$YREG"
YCD="$SANDBOX/ysk-call"; mkdir -p "$YCD"
YSID="ffffffff-1111-4222-8333-444444444444"
YNOW=$(( $(date +%s) * 1000 ))
printf '%s\n' "$((YNOW - 60000))" > "$YCD/you_should_know_since.txt"
touch "$YCD/done"
jq -n --arg cd "$YCD" --arg s "$YSID" '{caller_session_id:"caller-ysk", caller:"/tmp/caller",
  connections:{"/tmp/ysk-target":{session_id:$s, mode:"work_order", started:1, last_contact:2,
    exchange_count:1, last_call_dir:$cd}, "/tmp/other":{session_id:"other", mode:"quick_call"}}}' > "$YREG/caller-ysk.json"
call_status_ysk() { HOME="$YH" HOTLINE_SESSIONS_DIR="$YREG" bash "$CALL_STATUS" 2>/dev/null; }
plain_ysk() { HOTLINE_SESSIONS_DIR="$YREG" node "$SCRIPT_DIR/../scripts/call-registry.mjs"; }

YOUT=$(call_status_ysk); YRC=$?
if [[ $YRC -eq 0 && "$YOUT" == "$(plain_ysk)" ]]; then
  pass "no note → call-status output byte-identical to the registry reader's"
else
  fail "no note → call-status output byte-identical to the registry reader's (rc=$YRC out=$YOUT)"
fi

jq -nc --arg s "$YSID" --argjson at "$((YNOW - 1000))" '{looksToSkip:0, typedPastInARow:0,
  sessions:[{id:$s, tag:"Heads up", view:{kind:"offer", line:"late note", explanation:"why", shownAt:$at}}]}' \
  > "$YH/.claude/plugins/store/cc-plugin-you-should-know_builtin-a.json"
YOUT=$(call_status_ysk); YRC=$?
if [[ $YRC -eq 0 \
      && "$(jq -sc '[.[] | select(.target == "/tmp/ysk-target") | .you_should_know[].line]' <<<"$YOUT")" == '["late note"]' \
      && "$(jq -sc '[.[] | select(.target == "/tmp/other") | has("you_should_know")]' <<<"$YOUT")" == '[false]' \
      && "$(jq -r '.line' "$YCD/you_should_know.jsonl" 2>/dev/null)" == "late note" ]]; then
  pass "a late note rides that callee's record (only that one) and is collected into its call dir"
else
  fail "a late note rides that callee's record (rc=$YRC out=$YOUT notes=$(cat "$YCD/you_should_know.jsonl" 2>/dev/null))"
fi

# The store keeps only the latest note: once it moves on, the collected one stays.
jq -nc --arg s "$YSID" '{sessions:[{id:$s, view:{kind:"explained"}}]}' \
  > "$YH/.claude/plugins/store/cc-plugin-you-should-know_builtin-a.json"
YOUT=$(call_status_ysk)
if [[ "$(jq -sc '[.[] | select(.target == "/tmp/ysk-target") | .you_should_know[].line]' <<<"$YOUT")" == '["late note"]' ]]; then
  pass "a note already collected is still shown after the store moved on"
else
  fail "a note already collected is still shown after the store moved on (out=$YOUT)"
fi

YOUT=$(call_status_ysk)
if [[ "$(jq -sc '[.[] | select(.target == "/tmp/ysk-target") | .you_should_know[].line]' <<<"$YOUT")" == '["late note"]' \
      && ! -e "$YCD/you_should_know_shown.jsonl" ]]; then
  pass "call-status does not mark a note shown: it stays until a waiter or dial relays it"
else
  fail "call-status does not mark a note shown (out=$YOUT relayed=$(cat "$YCD/you_should_know_shown.jsonl" 2>/dev/null))"
fi

# Once a waiter (or a follow-up dial) has relayed it, a poller no longer sees it.
jq -nc --argjson at "$((YNOW - 1000))" '{shownAt:$at, line:"late note"}' > "$YCD/you_should_know_shown.jsonl"
YOUT=$(call_status_ysk)
if [[ "$YOUT" == "$(plain_ysk)" ]]; then
  pass "a note the caller was already shown is not repeated: output byte-identical"
else
  fail "a note the caller was already shown is not repeated (out=$YOUT)"
fi
rm -f "$YCD/you_should_know_shown.jsonl"

echo codex > "$YCD/agent_kind.txt"
YOUT=$(call_status_ysk)
if [[ "$YOUT" == "$(plain_ysk)" ]]; then
  pass "a Codex callee is never read: output byte-identical"
else
  fail "a Codex callee is never read: output byte-identical (out=$YOUT)"
fi

# ---- case: seeded dirs reuse their last answer while nothing moved -----------
# A real registry holds dozens of seeded Claude dirs, most idle; each poll used to
# run the full reader per dir. Counted through a jq PATH stub: an unchanged poll
# spends one jq per dir (its store-entry key), plus one merge per record with notes.
CREG="$SANDBOX/cache-sessions"; mkdir -p "$CREG"
CH="$SANDBOX/cache-home"; mkdir -p "$CH/.claude/plugins/store"
CSTORE="$CH/.claude/plugins/store/cc-plugin-you-should-know_builtin-a.json"
CNOW=$(( $(date +%s) * 1000 ))
cstore_sessions='[]' cconns='{}'
for i in 1 2 3 4 5; do
  csid="cccccccc-0000-4000-8000-00000000000$i"; ccd="$SANDBOX/cache-call-$i"; mkdir -p "$ccd"
  printf '%s\n' "$((CNOW - 60000))" > "$ccd/you_should_know_since.txt"
  if [[ $i == 1 ]]; then view='{"kind":"offer","line":"note one","explanation":"","shownAt":'$((CNOW - 1000))'}'
  else view='{"kind":"explained"}'; fi
  cstore_sessions=$(jq -c --arg s "$csid" --argjson v "$view" '. + [{id:$s, view:$v}]' <<<"$cstore_sessions")
  cconns=$(jq -c --arg t "/tmp/cache-$i" --arg s "$csid" --arg cd "$ccd" '. + {($t): {session_id:$s, mode:"work_order", last_call_dir:$cd}}' <<<"$cconns")
done
jq -nc --argjson s "$cstore_sessions" '{looksToSkip:0, typedPastInARow:0, sessions:$s}' > "$CSTORE"
jq -nc --argjson c "$cconns" '{caller_session_id:"caller-cache", connections:$c}' > "$CREG/caller-cache.json"
cache_poll() {
  : > "$SANDBOX/jq-spawns"
  COUT=$(env -u CLAUDE_CONFIG_DIR -u HOTLINE_CLAUDE_CONFIG_DIR -u HOTLINE_CLAUDE_CONFIG_DIRS -u AGENT_CLAUDE_CONFIG_DIRS \
    PATH="$JQ_BIN:$PATH" HOME="$CH" HOTLINE_SESSIONS_DIR="$CREG" bash "$CALL_STATUS" 2>/dev/null)
  CSPAWNS=$(wc -l < "$SANDBOX/jq-spawns" | tr -d ' ')
}
cache_lines() { jq -sc '[.[] | select(has("you_should_know")) | .you_should_know[].line]' <<<"$COUT"; }
JQ_BIN="$SANDBOX/jq-count"; mkdir -p "$JQ_BIN"
printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$SANDBOX/jq-spawns" "$(command -v jq)" > "$JQ_BIN/jq"; chmod +x "$JQ_BIN/jq"

cache_poll; COLD=$CSPAWNS; COLD_OUT=$COUT
cache_poll
if [[ "$COUT" == "$COLD_OUT" && "$(cache_lines)" == '["note one"]' && "$CSPAWNS" -le 6 ]]; then
  pass "an unchanged poll reuses each dir's answer: same output, $CSPAWNS jq spawns (cold: $COLD)"
else
  fail "an unchanged poll reuses each dir's answer (spawns=$CSPAWNS cold=$COLD out=$COUT)"
fi

# Another session's activity rewrites the shared store file without touching this
# callee's entry; a change to one callee's entry re-reads that dir only.
jq -c '.typedPastInARow = 0 | .sessions += [{id:"someone-else", askedTurn:"t"}]' "$CSTORE" > "$CSTORE.tmp" && mv "$CSTORE.tmp" "$CSTORE"
cache_poll
OTHER_SPAWNS=$CSPAWNS
jq -c --argjson at "$CNOW" '(.sessions[] | select(.id | endswith("03")) | .view) = {kind:"offer", line:"note three", explanation:"", shownAt:$at}' \
  "$CSTORE" > "$CSTORE.tmp" && mv "$CSTORE.tmp" "$CSTORE"
cache_poll
if [[ "$OTHER_SPAWNS" -le 6 && "$(cache_lines)" == '["note one","note three"]' ]]; then
  pass "another session's store write keeps the cache ($OTHER_SPAWNS spawns); this callee's new note shows on the next poll"
else
  fail "store writes invalidate per callee entry (other=$OTHER_SPAWNS out=$COUT)"
fi

# A waiter marking a note shown changes the dir's side of the key.
jq -nc --argjson at "$((CNOW - 1000))" '{shownAt:$at, line:"note one"}' > "$SANDBOX/cache-call-1/you_should_know_shown.jsonl"
cache_poll
if [[ "$(cache_lines)" == '["note three"]' ]]; then
  pass "a note marked shown since the last poll drops out"
else
  fail "a note marked shown since the last poll drops out (out=$COUT)"
fi

# No entry for the callee: the canary counts check opportunities in its
# transcript, so transcript growth must invalidate the cached quiet answer.
NSID="cccccccc-0000-4000-8000-000000000009"; NCD="$SANDBOX/cache-call-9"; mkdir -p "$NCD"
printf '%s\n' "$((CNOW - 60000))" > "$NCD/you_should_know_since.txt"; echo "/fake/cache-canary" > "$NCD/cwd.txt"
NTP="$CH/.claude/projects/-fake-cache-canary/$NSID.jsonl"; mkdir -p "$(dirname "$NTP")"
printf '{"type":"user","message":{"content":"hi"}}\n' > "$NTP"
jq -c --arg cd "$NCD" --arg s "$NSID" '.connections["/tmp/cache-9"] = {session_id:$s, mode:"work_order", last_call_dir:$cd}' \
  "$CREG/caller-cache.json" > "$CREG/c.tmp" && mv "$CREG/c.tmp" "$CREG/caller-cache.json"
cache_poll
NQUIET=$(jq -sc '[.[] | select(.target == "/tmp/cache-9") | has("you_should_know_broken")]' <<<"$COUT")
for k in 1 2 3 4 5 6 7; do printf '{"type":"assistant","message":{"id":"m%s"}}\n' "$k" >> "$NTP"; done
cache_poll
if [[ "$NQUIET" == '[false]' && "$(jq -r 'select(.target == "/tmp/cache-9") | .you_should_know_broken' <<<"$COUT")" == "maybe the you-should-know relay is broken"* ]]; then
  pass "with no store entry, a grown transcript re-reads the dir (the canary fires)"
else
  fail "with no store entry, a grown transcript re-reads the dir (before=$NQUIET out=$COUT)"
fi

# A full store with no entry for the callee (evicted): the canary fires only for a
# store written long before the callee's first check. Once the store is written
# after that, it reads quiet for good, so later writes by any session keep the
# cache.
FSID="cccccccc-0000-4000-8000-000000000008"; FCD="$SANDBOX/cache-call-8"; mkdir -p "$FCD"
printf '%s\n' "$((CNOW - 60000))" > "$FCD/you_should_know_since.txt"; echo "/fake/cache-full" > "$FCD/cwd.txt"
FTP="$CH/.claude/projects/-fake-cache-full/$FSID.jsonl"; mkdir -p "$(dirname "$FTP")"
{ printf '{"type":"user","message":{"content":"hi"}}\n'
  for k in 1 2 3 4 5 6 7; do printf '{"type":"assistant","timestamp":"%s","message":{"id":"f%s"}}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$k"; done; } > "$FTP"
rm -rf "$NCD"   # the no-entry case above is done; keep this one's store full and alone
jq -c --arg cd "$FCD" --arg s "$FSID" 'del(.connections["/tmp/cache-9"]) | .connections["/tmp/cache-8"] = {session_id:$s, mode:"work_order", last_call_dir:$cd}' \
  "$CREG/caller-cache.json" > "$CREG/c.tmp" && mv "$CREG/c.tmp" "$CREG/caller-cache.json"
jq -c '.sessions = ([range(0; 32) | {id: "filler-\(.)", askedTurn: "t"}])' "$CSTORE" > "$CSTORE.tmp" && mv "$CSTORE.tmp" "$CSTORE"
touch -t "$(date -r $(( $(date +%s) - 3600 )) +%Y%m%d%H%M.%S 2>/dev/null || date -d "@$(( $(date +%s) - 3600 ))" +%Y%m%d%H%M.%S)" "$CSTORE"
cache_poll
FULL_STALE=$(jq -r 'select(.target == "/tmp/cache-8") | .you_should_know_broken // "none"' <<<"$COUT")
jq -c '.sessions[0].askedTurn = "u"' "$CSTORE" > "$CSTORE.tmp" && mv "$CSTORE.tmp" "$CSTORE"
cache_poll
FULL_FRESH=$(jq -r 'select(.target == "/tmp/cache-8") | .you_should_know_broken // "none"' <<<"$COUT")
jq -c '.sessions[1].askedTurn = "v"' "$CSTORE" > "$CSTORE.tmp" && mv "$CSTORE.tmp" "$CSTORE"
cache_poll
if [[ "$FULL_STALE" == *"was last written"* && "$FULL_FRESH" == none \
      && "$(jq -r 'select(.target == "/tmp/cache-8") | .you_should_know_broken // "none"' <<<"$COUT")" == none && "$CSPAWNS" -le 7 ]]; then
  pass "an evicted callee: stale full store → canary; written since → quiet, and later writes keep the cache ($CSPAWNS spawns)"
else
  fail "an evicted callee in a full store (stale=$FULL_STALE fresh=$FULL_FRESH spawns=$CSPAWNS out=$COUT)"
fi

# A reader that crashes once must not be cached as "nothing new". A copy of the
# plugin whose reader exits 1 while a flag file exists, then reads normally.
CP="$SANDBOX/crash-plugin"; mkdir -p "$CP"
cp -R "$SCRIPT_DIR/../scripts" "$SCRIPT_DIR/../skills" "$CP/"
CRASH_FLAG="$SANDBOX/crash-once"
perl -0pi -e 's/(\n\[\[ "\$\{BASH_SOURCE\[0\]\}" == "\$0" \]\] \|\| return 0\n)/$1\[\[ -e "\$YSK_TEST_CRASH" \]\] && { rm -f "\$YSK_TEST_CRASH"; exit 1; }\n/' "$CP/scripts/you-should-know.sh"
grep -q YSK_TEST_CRASH "$CP/scripts/you-should-know.sh" || echo "  (setup: the crash was not wired into the reader)"
XH="$SANDBOX/crash-home"; mkdir -p "$XH/.claude/plugins/store"; XREG="$SANDBOX/crash-sessions"; mkdir -p "$XREG"
XCD="$SANDBOX/crash-call"; mkdir -p "$XCD"; XSID="dddddddd-0000-4000-8000-000000000001"
printf '%s\n' "$((CNOW - 60000))" > "$XCD/you_should_know_since.txt"
jq -nc --arg s "$XSID" --argjson at "$((CNOW - 1000))" '{looksToSkip:0, typedPastInARow:0,
  sessions:[{id:$s, view:{kind:"offer", line:"after the crash", explanation:"", shownAt:$at}}]}' > "$XH/.claude/plugins/store/cc-plugin-you-should-know_builtin-a.json"
jq -nc --arg cd "$XCD" --arg s "$XSID" '{caller_session_id:"caller-crash", connections:{"/tmp/crash":{session_id:$s, mode:"work_order", last_call_dir:$cd}}}' > "$XREG/caller-crash.json"
crash_poll() { env -u CLAUDE_CONFIG_DIR -u HOTLINE_CLAUDE_CONFIG_DIR -u HOTLINE_CLAUDE_CONFIG_DIRS -u AGENT_CLAUDE_CONFIG_DIRS \
  YSK_TEST_CRASH="$CRASH_FLAG" HOME="$XH" HOTLINE_SESSIONS_DIR="$XREG" bash "$CP/skills/call-status/scripts/call-status.sh" 2>>"$SANDBOX/crash.err"; }
touch "$CRASH_FLAG"
XOUT1=$(crash_poll); XOUT2=$(crash_poll)
if [[ ! -e "$CRASH_FLAG" ]] && ! jq -e 'has("you_should_know")' <<<"$XOUT1" >/dev/null \
      && [[ "$(jq -c '[.you_should_know[].line]' <<<"$XOUT2" 2>/dev/null)" == '["after the crash"]' ]]; then
  pass "a reader that crashed is not cached: the next poll shows the note"
else
  fail "a reader that crashed is not cached (err=$(cat "$SANDBOX/crash.err") flag=$([[ -e "$CRASH_FLAG" ]] && echo left) first=$XOUT1 second=$XOUT2)"
fi

# ---- case: the registry reader through a symlinked plugin dir ---------------
# An installed plugin can sit behind a symlink (and macOS's TMPDIR behind /var →
# /private/var); the reader's "run as CLI" check must still fire there.
LINKED="$SANDBOX/linked-plugin"
ln -s "$(cd "$SCRIPT_DIR/.." && pwd)" "$LINKED"
LOUT=$(HOTLINE_SESSIONS_DIR="$YREG" node "$LINKED/scripts/call-registry.mjs" 2>&1)
if [[ -n "$LOUT" && "$LOUT" == "$(plain_ysk)" ]] \
   && [[ -n "$(HOME="$YH" HOTLINE_SESSIONS_DIR="$YREG" bash "$LINKED/skills/call-status/scripts/call-status.sh" 2>/dev/null)" ]]; then
  pass "the registry reader and call-status print through a symlinked plugin dir"
else
  fail "the registry reader and call-status print through a symlinked plugin dir (out=$LOUT)"
fi

# ---- case: a large registry costs nothing per unseeded record ----------------
# A real registry holds thousands of connections, almost none with a seeded call
# dir. Counted through a PATH stub: those records must not spawn jq at all.

BIG="$SANDBOX/big-sessions"; mkdir -p "$BIG"
UNSEEDED="$SANDBOX/unseeded-call"; mkdir -p "$UNSEEDED"
node -e '
  const fs = require("fs"), [dir, cd] = process.argv.slice(1);
  for (let f = 0; f < 20; f++) {
    const connections = {};
    for (let c = 0; c < 100; c++) connections[`/tmp/t-${f}-${c}`] = { session_id: `s-${f}-${c}`, mode: "work_order",
      ...(c % 2 ? { last_call_dir: cd } : { last_call_dir: `/nonexistent/call-${c}` }) };
    fs.writeFileSync(`${dir}/caller-${f}.json`, JSON.stringify({ caller_session_id: `caller-${f}`, connections }));
  }' "$BIG" "$UNSEEDED"
JQ_BIN="$SANDBOX/jq-count"; mkdir -p "$JQ_BIN"
REAL_JQ=$(command -v jq)
printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$SANDBOX/jq-spawns" "$REAL_JQ" > "$JQ_BIN/jq"; chmod +x "$JQ_BIN/jq"
: > "$SANDBOX/jq-spawns"
BIG_OUT=$(PATH="$JQ_BIN:$PATH" HOME="$YH" HOTLINE_SESSIONS_DIR="$BIG" bash "$CALL_STATUS" 2>/dev/null); BIG_RC=$?
SPAWNS=$(wc -l < "$SANDBOX/jq-spawns" | tr -d ' ')
if [[ $BIG_RC -eq 0 && "$SPAWNS" == 0 && "$(wc -l <<<"$BIG_OUT" | tr -d ' ')" == 2000 \
      && "$BIG_OUT" == "$(HOTLINE_SESSIONS_DIR="$BIG" node "$SCRIPT_DIR/../scripts/call-registry.mjs")" ]]; then
  pass "2000 records with no seeded dir → 0 jq spawns, output byte-identical"
else
  fail "2000 records with no seeded dir → 0 jq spawns (rc=$BIG_RC spawns=$SPAWNS lines=$(wc -l <<<"$BIG_OUT"))"
fi

# ---- summary ----------------------------------------------------------------

echo ""
echo "$PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  printf 'Failed: %s\n' "${FAILED_CASES[@]}"
  exit 1
fi
exit 0
