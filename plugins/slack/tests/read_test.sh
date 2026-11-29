#!/usr/bin/env bash
# =============================================================================
# Tests for read-slack's slack.sh — token resolution.
#
# No test reaches Slack or 1Password: `curl` and `op` are stubbed via PATH, and
# every SLACK_* token variable is scrubbed so a real token in the developer's
# shell is never used.
#
# Usage: bash plugins/slack/tests/read_test.sh
# =============================================================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
READ="$SCRIPT_DIR/../skills/read-slack/scripts/slack.sh"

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
trap 'rm -rf "$SANDBOX"' EXIT
unset SLACK_USER_TOKEN SLACK_TOKEN_OP_REF SLACK_TOKEN_OP_ACCOUNT OP_ACCOUNT

STUB_DIR="$SANDBOX/bin"; mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/curl" <<'STUB'
#!/usr/bin/env bash
cat > "$STUB_SANDBOX/curl-config"
printf '{"ok":true,"user":"tester","team":"Test"}'
STUB
cat > "$STUB_DIR/op" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$STUB_SANDBOX/op-argv"
printf 'xoxp-from-op-sentinel\n'
STUB
chmod +x "$STUB_DIR/curl" "$STUB_DIR/op"
export STUB_SANDBOX="$SANDBOX"
export PATH="$STUB_DIR:$PATH"

run() { OUT="$("$@" 2>&1)"; STATUS=$?; }

run env SLACK_TOKEN_OP_REF='op://vault/item/field' SLACK_TOKEN_OP_ACCOUNT=ACCT123 bash "$READ" --check
if [[ $STATUS -eq 0 ]] && [[ "$(cat "$SANDBOX/op-argv")" == "read --account ACCT123 op://vault/item/field" ]] \
   && grep -q 'Bearer xoxp-from-op-sentinel' "$SANDBOX/curl-config" && grep -q "account ACCT123" <<<"$OUT"; then
  pass "an op ref is read with SLACK_TOKEN_OP_ACCOUNT as --account when set"
else fail "an op ref is read with SLACK_TOKEN_OP_ACCOUNT as --account when set ($STATUS: $OUT / $(cat "$SANDBOX/op-argv" 2>/dev/null))"; fi

run env SLACK_TOKEN_OP_REF='op://vault/item/field' bash "$READ" --check
if [[ $STATUS -eq 0 ]] && [[ "$(cat "$SANDBOX/op-argv")" == "read op://vault/item/field" ]]; then
  pass "without SLACK_TOKEN_OP_ACCOUNT the op ref is read plainly (op honours OP_ACCOUNT itself)"
else fail "without SLACK_TOKEN_OP_ACCOUNT the op ref is read plainly ($STATUS: $OUT)"; fi

printf '#!/usr/bin/env bash\nexit 1\n' > "$STUB_DIR/op"
rm -f "$SANDBOX/curl-config"
run env SLACK_TOKEN_OP_REF='op://vault/item/field' bash "$READ" --check
if [[ $STATUS -ne 0 ]] && grep -q "SLACK_TOKEN_OP_ACCOUNT" <<<"$OUT" && [[ ! -e "$SANDBOX/curl-config" ]]; then
  pass "a failed op read names SLACK_TOKEN_OP_ACCOUNT and makes no request"
else fail "a failed op read names SLACK_TOKEN_OP_ACCOUNT and makes no request ($STATUS: $OUT)"; fi

run env SLACK_USER_TOKEN=xoxp-plain-sentinel bash "$READ" --check
if [[ $STATUS -eq 0 ]] && grep -q 'Bearer xoxp-plain-sentinel' "$SANDBOX/curl-config"; then
  pass "a plain SLACK_USER_TOKEN needs no op"
else fail "a plain SLACK_USER_TOKEN needs no op ($STATUS: $OUT)"; fi

echo
echo "$PASS passed, $FAIL failed"
if [[ $FAIL -gt 0 ]]; then
  printf '  - %s\n' "${FAILED_CASES[@]}"
  exit 1
fi
