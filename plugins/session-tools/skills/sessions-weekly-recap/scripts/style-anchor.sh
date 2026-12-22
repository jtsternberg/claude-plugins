#!/usr/bin/env bash
# Print the weekly recap's style anchor: $SESSIONS_RECAP_EXAMPLE when it names a
# readable file, else the bundled example. Runs from a load-time ! block, which
# must hold one allowlisted command: an inline if/else fails Claude Code's
# permission gate and replaces the whole skill with an error.
SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -n "${SESSIONS_RECAP_EXAMPLE:-}" ] && [ -r "${SESSIONS_RECAP_EXAMPLE:-}" ]; then
	echo "<!-- style anchor: user override (\$SESSIONS_RECAP_EXAMPLE=$SESSIONS_RECAP_EXAMPLE) -->"
	cat "$SESSIONS_RECAP_EXAMPLE"
else
	echo "<!-- style anchor: bundled default -->"
	cat "$SKILL_DIR/references/EXAMPLE-WEEKLY.md"
fi
exit 0
