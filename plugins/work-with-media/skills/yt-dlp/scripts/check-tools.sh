#!/usr/bin/env bash
# Load-time tool check for the yt-dlp skill. Always exits 0: a non-zero exit from
# a load-time ! block replaces the whole skill with an error, and the inline
# fallbacks that would avoid that fail Claude Code's permission gate.
if command -v yt-dlp >/dev/null 2>&1; then
	echo "yt-dlp: $(yt-dlp --version 2>&1)"
else
	echo "yt-dlp: NOT INSTALLED — see references/setup.md"
fi
if command -v ffmpeg >/dev/null 2>&1; then
	echo "ffmpeg: $(ffmpeg -version 2>&1 | head -1)"
else
	echo "ffmpeg: NOT INSTALLED — needed only for audio-transcription fallback; see references/setup.md"
fi
exit 0
