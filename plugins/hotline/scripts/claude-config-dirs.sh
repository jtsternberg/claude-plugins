#!/usr/bin/env bash
# =============================================================================
# The Claude Code config dirs hotline looks in for sessions and transcripts —
# the ONE definition of that list. send.py and the switchboard execute this file
# to read it; shell scripts source it.
#
# Lookup order: $CLAUDE_CONFIG_DIR (default ~/.claude), then each entry of
# $AGENT_CLAUDE_CONFIG_DIRS (colon-separated; session-tools reads the same var),
# or of $HOTLINE_CLAUDE_CONFIG_DIRS when the neutral var is unset. Duplicates are
# dropped by resolved path. A second account is opted in by naming its dir; never glob ~/.claude-*.
#
# Usage:
#   source claude-config-dirs.sh; hotline_claude_config_dirs   # one dir per line
#   bash claude-config-dirs.sh                                  # same, executed
# =============================================================================

hotline_claude_config_dirs() {
  local d key seen=$'\n'
  local -a extra=()
  IFS=':' read -r -a extra <<< "${AGENT_CLAUDE_CONFIG_DIRS-${HOTLINE_CLAUDE_CONFIG_DIRS:-}}"
  for d in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" ${extra[@]+"${extra[@]}"}; do
    [[ -z "$d" ]] && continue
    # One dir reached by two spellings would otherwise refuse its own sessions
    # as ambiguous.
    key=$(cd -P "$d" 2>/dev/null && pwd -P) || key="${d%/}"
    [[ "$seen" == *$'\n'"$key"$'\n'* ]] && continue
    seen+="$key"$'\n'
    printf '%s\n' "$d"
  done
}

# hotline_claude_real_file <path> → the path with its directory symlinks resolved.
# A second account often symlinks projects/ to the first account's, so one
# transcript is reachable through two config dirs; comparing resolved paths is
# what keeps that from reading as two sessions.
hotline_claude_real_file() {
  local dir
  dir=$(cd -P "$(dirname "$1")" 2>/dev/null && pwd -P) || { printf '%s\n' "$1"; return; }
  printf '%s/%s\n' "$dir" "$(basename "$1")"
}

# hotline_claude_find_transcript <session-id> → the transcript path on stdout.
#   0 found · 1 in no config dir · 2 in more than one (ambiguous, named on stderr)
# Within one dir the first project match wins, as it always has; the ambiguity
# rule is about two config dirs holding two DIFFERENT files for one id.
hotline_claude_find_transcript() {
  local id="$1" d f real seen=$'\n'
  local -a hits=()
  [[ -z "$id" ]] && return 1
  while IFS= read -r d; do
    for f in "$d/projects"/*/"$id.jsonl"; do
      [[ -f "$f" ]] || continue
      real=$(hotline_claude_real_file "$f")
      [[ "$seen" != *$'\n'"$real"$'\n'* ]] && { seen+="$real"$'\n'; hits+=("$f"); }
      break
    done
  done < <(hotline_claude_config_dirs)
  case ${#hits[@]} in
    0) return 1 ;;
    1) printf '%s\n' "${hits[0]}" ;;
    *) printf 'ambiguous Claude transcripts for %s: %s\n' "$id" "${hits[*]}" >&2; return 2 ;;
  esac
}

# hotline_claude_link_id <ref> → the 24-char Remote Control id a claude.ai link
# names. Takes the full URL (query, fragment and trailing slash ignored) or a bare
# session_/cshk_/cse_ id. 1: not a link. 2: a claude.ai/code URL with no id it can
# read (truncated paste) — still a link, so callers must not treat it as a name.
#
# The 24-char cut is INFERRED, not documented: on every link checked, the first 24
# base62 chars after session_ (the whole id) and after cshk_ (a share key, longer)
# equal the 24 after cse_ in the transcript's bridge-session record. If claude.ai
# changes that layout, links stop resolving (exit 3), never resolve wrongly.
hotline_claude_link_id() {
  local ref="$1"
  ref="${ref#https://}"; ref="${ref#http://}"; ref="${ref#www.}"
  local miss=1
  if [[ "$ref" == claude.ai/code/* ]]; then
    ref="${ref#claude.ai/code/}"; ref="${ref%%[?#]*}"; ref="${ref%/}"; miss=2
  elif [[ "$ref" == */* ]]; then
    return 1
  fi
  [[ "$ref" =~ ^(session|cshk|cse)_([0-9A-Za-z]{24})[0-9A-Za-z]*$ ]] || return $miss
  printf '%s\n' "${BASH_REMATCH[2]}"
}

# hotline_claude_files_with <fixed-string> < NUL-separated paths → the paths that
# contain it. On a real projects tree (6 GB) macOS's BSD grep takes ~45s, ~13s run
# 4-wide; ripgrep takes ~1s, so it is used whenever it is installed.
hotline_claude_files_with() {
  if command -v rg >/dev/null 2>&1; then
    LC_ALL=C xargs -0 rg --no-config -a -lF -- "$1" 2>/dev/null
  else
    LC_ALL=C xargs -0 -P4 -n200 grep -lF -- "$1" 2>/dev/null
  fi
  return 0
}

# hotline_claude_resolve_link <ref> → the local Claude session UUID a claude.ai
# link (or bare session_/cshk_/cse_ id) belongs to, on stdout.
#   0 resolved · 1 not a link (stdout/stderr empty; treat <ref> as before)
#   3 a link, but no transcript on this machine records it, or a claude.ai/code
#     URL whose id is unreadable (reason on stderr)
# Remote Control writes {"type":"bridge-session","sessionId":…,"bridgeSessionId":
# "cse_<id>","lastSequenceNum":N} into the bridged session's transcript, repeatedly
# and often deep in the file, so files are found with one fixed-string grep rather
# than parsed. A record counts only when its sessionId is the file's own: a fork
# copies its parent's lines verbatim. One remote session can be bridged to several
# local ones over time; the highest lastSequenceNum wins (tie: newest file), and
# the rest are named on stderr.
hotline_claude_resolve_link() {
  local id d f real base seq best="" best_seq=-1 best_f="" others="" seen=$'\n' trees=$'\n' tree needle
  local rc=0
  id=$(hotline_claude_link_id "$1") || rc=$?
  if (( rc == 2 )); then
    printf 'not a readable claude.ai session link: %s (expected https://claude.ai/code/session_<id> or cshk_<id>; was it cut off?)\n' "$1" >&2
    return 3
  fi
  (( rc == 0 )) || return 1
  needle="\"bridgeSessionId\":\"cse_$id\""
  # A bridged transcript runs to hundreds of MB; see hotline_claude_files_with.
  local -a lines=(grep -F)
  command -v rg >/dev/null 2>&1 && lines=(rg --no-config -a --no-filename -F)
  while IFS= read -r d; do
    [[ -d "$d/projects" ]] || continue
    # A second account usually symlinks projects/ to the first's; scanning the same
    # multi-GB tree twice doubles the cost of every lookup.
    tree=$(cd -P "$d/projects" 2>/dev/null && pwd -P) || continue
    [[ "$trees" == *$'\n'"$tree"$'\n'* ]] && continue
    trees+="$tree"$'\n'
    # find, not a glob: the projects tree can hold tens of thousands of files.
    # Top level only; subagent transcripts nest deeper and are never the session.
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      real=$(hotline_claude_real_file "$f")
      [[ "$seen" == *$'\n'"$real"$'\n'* ]] && continue
      seen+="$real"$'\n'
      base=$(basename "$f" .jsonl)
      seq=$(LC_ALL=C "${lines[@]}" -- "$needle" "$f" | LC_ALL=C grep -F "\"sessionId\":\"$base\"" \
        | LC_ALL=C grep -o '"lastSequenceNum":[0-9]*' | cut -d: -f2 | sort -n | tail -1)
      [[ -n "$seq" ]] || continue
      if [[ -z "$best" ]] || (( seq > best_seq )) || { (( seq == best_seq )) && [[ "$f" -nt "$best_f" ]]; }; then
        [[ -n "$best" ]] && others+=" $best"
        best="$base"; best_seq=$seq; best_f="$f"
      else
        others+=" $base"
      fi
    done < <(find "$d/projects/" -mindepth 2 -maxdepth 2 -name '*.jsonl' -type f -print0 2>/dev/null \
               | hotline_claude_files_with "$needle")
  done < <(hotline_claude_config_dirs)
  if [[ -z "$best" ]]; then
    printf 'no local Claude transcript records %s: a claude.ai link resolves only for a session whose transcript is on this machine\n' "$1" >&2
    return 3
  fi
  [[ -n "$others" ]] && printf 'note: %s was also bridged to local session(s)%s; using %s (highest lastSequenceNum)\n' "$1" "$others" "$best" >&2
  printf '%s\n' "$best"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  hotline_claude_config_dirs
fi
