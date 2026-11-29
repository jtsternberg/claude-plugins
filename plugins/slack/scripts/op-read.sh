#!/usr/bin/env bash
# =============================================================================
# op-read.sh — read a Slack secret (token or webhook URL) from a 1Password ref.
#
# Sourced by every slack skill script, never run. Each script names its own
# pair of variables — the one holding the op:// ref and the one holding the
# 1Password account that ref lives in — and passes their NAMES here.
#
# With several 1Password accounts signed in, a ref only resolves against the
# account that holds it ("… isn't an item"), so a set account var is passed as
# `op read --account`; unset, op falls back to OP_ACCOUNT itself.
# =============================================================================

# slack_op_read <ref_var> <account_var> <what> — print the secret on stdout.
# On failure prints an Error: line naming both variables and returns 1, so a
# caller under set -e writes: SECRET="$(slack_op_read …)" || exit 1
slack_op_read() {
	local ref_var="$1" account_var="$2" what="$3"
	local ref="${!ref_var}" account="${!account_var:-}"
	if ! command -v op >/dev/null 2>&1; then
		printf 'Error: %s is set but the 1Password CLI (op) is not installed.\n' "$ref_var" >&2
		return 1
	fi
	local args=(read)
	if [[ -n "$account" ]]; then args+=(--account "$account"); fi
	args+=("$ref")
	if op "${args[@]}"; then return 0; fi
	printf 'Error: Failed to read the %s from 1Password ref: %s. With several 1Password accounts, set %s (or OP_ACCOUNT) to the account that holds it.\n' \
		"$what" "$ref" "$account_var" >&2
	return 1
}

# slack_op_source <ref_var> <account_var> — the source line --check and
# --dry-run print, e.g. "SLACK_TOKEN_OP_REF (1Password, account X)".
slack_op_source() {
	local account="${!2:-}"
	printf '%s (1Password%s)' "$1" "${account:+, account $account}"
}
