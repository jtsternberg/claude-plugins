#!/usr/bin/env bash
# Load-time context for the macwhisper-cli skill. Always exits 0: a non-zero exit
# from a load-time ! block replaces the whole skill with an error, and the inline
# fallbacks that would avoid that fail Claude Code's permission gate.
#
# Usage: mw-context.sh version | model | help [topic]
if ! command -v mw >/dev/null 2>&1; then
	echo "mw: NOT INSTALLED — open MacWhisper → Settings → Advanced → Install command-line tool"
	exit 0
fi
case "${1:-}" in
	version) echo "mw: $(mw version 2>&1)" ;;
	model)
		mw models list 2>/dev/null | awk '/▸/ {print $2; found=1} END {if (!found) print "(none active — run mw models select <id>, or see references/choosing-a-model.md)"}'
		;;
	help)
		if [ -n "${2:-}" ]; then mw help "$2" 2>&1; else mw --help 2>&1; fi
		;;
	*) echo "mw-context: usage: mw-context.sh version | model | help [topic]" ;;
esac
exit 0
