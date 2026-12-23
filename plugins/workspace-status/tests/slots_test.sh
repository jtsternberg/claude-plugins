#!/usr/bin/env bash
# Behavioral tests for status line slots: scripts in
# ~/.config/workspace-status/slots/{line1,line2,below}/ that add text to the line.
set -uo pipefail

if ! php -r 'exit(function_exists("pcntl_fork") && function_exists("posix_setsid") ? 0 : 1);' 2>/dev/null; then
	echo "php with pcntl and posix not installed: skipping"
	exit 77
fi

STATUS_LINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/workspace-status.php"
SANDBOX="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$SANDBOX"' EXIT
unset SSH_CONNECTION SSH_CLIENT SSH_TTY COLUMNS

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✓ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ✗ $1"; }
is()  { # name, expected, actual
	if [ "$2" = "$3" ]; then ok "$1"; else bad "$1"; printf '      want %q\n      got  %q\n' "$2" "$3"; fi
}

ESC=$'\e'; NL=$'\n'; RESET="${ESC}[0m"
ID=11111111-2222-3333-4444-555555555555
JSON='{"session_id":"'$ID'","model":{"display_name":"Opus"},"context_window":{"used_percentage":10,"context_window_size":200000}}'

CASE_N=0
fresh_case() {
	CASE_N=$((CASE_N+1))
	export HOME="$SANDBOX/home-$CASE_N"
	SLOTS="$HOME/.config/workspace-status/slots"
	mkdir -p "$HOME" "$SANDBOX/cwd"
}

# slot <slot>/<name>: writes an executable script from stdin.
slot() {
	mkdir -p "$SLOTS/$(dirname "$1")"
	{ echo '#!/bin/sh'; cat; } > "$SLOTS/$1"
	chmod +x "$SLOTS/$1"
}

# A loaded machine can take longer than the shipped limit to start a script, so
# cases about anything but the limit get a long one.
render_ms() { (cd "$SANDBOX/cwd" && printf '%s' "${2:-$JSON}" | WORKSPACE_STATUS_SLOT_MS=$1 php "$STATUS_LINE"); }
render() { render_ms 10000 "$@"; }
render_shipped_limit() { (cd "$SANDBOX/cwd" && printf '%s' "$JSON" | php "$STATUS_LINE"); }

is_dead() { # pid; waits up to 5s
	local i
	[ -n "$1" ] || return 1
	for i in $(seq 50); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done
	return 1
}

echo "== no slots =="
fresh_case
BASE="$(render)"
BASE1="${BASE%%$NL*}"; BASE2="${BASE#*$NL}"
is "two lines, ending in the session id" "2 | ${ESC}[90m$ID${RESET}" \
	"$(printf '%s\n' "$BASE" | wc -l | tr -d ' ') | ${BASE2##* | }"
mkdir -p "$SLOTS/line1" "$SLOTS/below"
is "empty slot folders change nothing" "$BASE" "$(render)"
mkdir -p "$SANDBOX/cwd/.config/workspace-status/slots/line1"
printf '#!/bin/sh\necho project\n' > "$SANDBOX/cwd/.config/workspace-status/slots/line1/x"
chmod +x "$SANDBOX/cwd/.config/workspace-status/slots/line1/x"
is "a slots folder in the project is not read" "$BASE" "$(render)"

echo "== placement and order =="
fresh_case
slot line1/20-b <<<'echo b'
slot line1/10-a <<<'sleep 0.2; echo a; echo second'
slot line2/x <<<'echo two; echo second'
slot below/20-y <<<'echo last'
slot below/10-x <<<'printf "1\n2\n3\n4\n"'
is "each slot lands in its place, by filename, within its line limit" \
	"$BASE1  a  b$NL$BASE2  two${NL}1${NL}2${NL}3${NL}last" "$(render)"

fresh_case
LONG="$(printf 'word %.0s' $(seq 60))$ID"
slot below/x <<<"echo '$LONG'"
is "a long line below is not truncated, and follows an id on its own line" \
	"${ESC}[90m$ID${RESET}$NL$LONG" "$(COLUMNS=40 render | tail -n +3)"

echo "== conditional output =="
fresh_case
slot line1/x <<<'grep -q "\"Opus\"" && echo "opus at $COLUMNS"; exit 0'
is "a script reads the payload and COLUMNS" "$BASE1  opus at 200" "$(COLUMNS=200 render | head -1)"
is "a script that prints nothing leaves no separator" "${BASE/Opus/Other}" "$(render "${JSON/Opus/Other}")"
fresh_case
slot below/x <<<'echo; printf "  \n"'
slot line1/x <<<'printf "\033[32m\033[0m\n"'
is "blank and color-only output count as empty" "$BASE" "$(render)"

echo "== skipped files =="
fresh_case
slot line1/failing <<<'echo broken; exit 3'
slot line1/.hidden <<<'echo hidden'
slot line1/plain <<<'echo plain'; chmod -x "$SLOTS/line1/plain"
slot line1/badshebang <<<'echo x'; printf '#!/no/such/interpreter\n' > "$SLOTS/line1/badshebang"
mkdir "$SLOTS/line1/dir"
ln -s /no/such/file "$SLOTS/line1/dangling"
is "failing, hidden, non-executable, unrunnable, folder, dangling link" "$BASE" "$(render)"
slot ../elsewhere/tool <<<'echo linked'
ln -s "$SLOTS/../elsewhere/tool" "$SLOTS/line1/link"
is "a symlink to an executable runs" "$BASE1  linked" "$(render | head -1)"

echo "== output that could break the line =="
fresh_case
slot line1/a <<<'printf "\033[31mred\nmore\033[0m\n"'
slot line1/b <<<'printf "\033[2J\033[1;1H\rclean\a\033]0;title\a\n"'
is "an unclosed color is closed, cursor and title codes are dropped" \
	"$BASE1  ${ESC}[31mred$RESET  clean" "$(render | head -1)"
fresh_case
slot line1/a <<<'yes | head -c 200000 | tr -d "\n"'
slot line1/b <<<'echo fine'
is "a flood of output is dropped" "$BASE1  fine" "$(render | head -1)"
BIG="${JSON%\}},\"pad\":\"$(head -c 300000 /dev/zero | tr '\0' x)\"}"
is "a payload bigger than a pipe reaches scripts that ignore stdin and ones that read it" \
	"$BASE1  fine  300" "$(slot line1/c <<<'n=$(wc -c); echo $((n / 1000))'; render "$BIG" | head -1)"

echo "== links =="
fresh_case
URL="https://example.com/$(printf 'x%.0s' $(seq 200))"
LINK="${ESC}]8;;$URL${ESC}\\build 42${ESC}]8;;${ESC}\\"
printf '%s\n' "$LINK" > "$HOME/link.txt"
slot line2/x <<<'cat "$HOME/link.txt"'
out="$(COLUMNS=200 render)"
case "$out" in *"$LINK"*) ok "a link is kept" ;; *) bad "a link is kept: $(printf %q "$out")" ;; esac
# 15 bar + " 10% of 200k" (12) + " | " (3) + id (36) + "  build 42" (10)
is "the session id stays on line 2 when the link's text just fits" 2 "$(COLUMNS=76 render | wc -l | tr -d ' ')"
is "and moves to its own line one column narrower" "${ESC}[90m$ID$RESET" "$(COLUMNS=75 render | sed -n 3p)"
case "$(COLUMNS=75 render | sed -n 2p)" in *"build 42"*) ok "with the slot still on line 2" ;; *) bad "with the slot still on line 2" ;; esac

fresh_case
OPEN="${ESC}]8;;https://example.com/a${ESC}\\"; CLOSE="${ESC}]8;;${ESC}\\"
printf '%s\n' "${OPEN}one$CLOSE ${OPEN}two" "$CLOSE" > "$HOME/link.txt"
slot line1/x <<<'cat "$HOME/link.txt"'
is "a link the line limit cut open is closed" "$BASE1  ${OPEN}one$CLOSE ${OPEN}two$CLOSE" "$(render | head -1)"

echo "== time limit =="
fresh_case
slot line1/hang <<<'echo partial; sleep 60'
start=$SECONDS
is "a script over the shipped limit shows nothing" "$BASE" "$(render_shipped_limit)"
[ $((SECONDS - start)) -lt 20 ] && ok "and does not hold the line" || bad "took $((SECONDS - start))s"

fresh_case
slot line1/quick <<<'echo quick'
slot line1/hang <<EOF2
sleep 60 &
echo \$! > "$HOME/child"
echo \$\$ > "$HOME/parent"
echo partial
wait
EOF2
is "a hanging script does not hide the others" "$BASE1  quick" "$(render_ms 2000 | head -1)"
is_dead "$(cat "$HOME/parent")" && ok "it is killed" || bad "it is still running"
is_dead "$(cat "$HOME/child")" && ok "its child is killed" || bad "its child is still running"

fresh_case
slot line1/hang <<<'echo $$ > "$HOME/pid"; exec sleep 60'
(cd "$SANDBOX/cwd" && printf '%s' "$JSON" > in.json && WORKSPACE_STATUS_SLOT_MS=2000 exec php "$STATUS_LINE" < in.json > /dev/null) &
line_pid=$!
for _ in $(seq 100); do [ -s "$HOME/pid" ] && break; sleep 0.05; done
kill -9 "$line_pid"; wait "$line_pid" 2>/dev/null
is_dead "$(cat "$HOME/pid")" && ok "a script dies on time even if the status line was killed first" || bad "orphan survived"

fresh_case
slot line1/refresh <<<'sleep 1.5 && touch "$HOME/refreshed" & echo cached'
is "a script that leaves a background job shows its text" "$BASE1  cached" "$(render | head -1)"
for _ in $(seq 100); do [ -e "$HOME/refreshed" ] && break; sleep 0.05; done
[ -e "$HOME/refreshed" ] && ok "and the job finishes" || bad "the background job was killed"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
