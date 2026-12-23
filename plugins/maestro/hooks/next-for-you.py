#!/usr/bin/env python3
"""Stop hook: show the human the top open ask from this session's decisions ledger.

The ledger named for the session is the on-switch, so every session without one
stays silent. Its format is skills/conduct/references/decisions-ledger.md.
Prints {"systemMessage": ...}, which the model never sees, or nothing. Never
blocks, and exits 0 with no output on any error.

Environment:
  MAESTRO_LEDGER_DIR  folder holding decisions-<session-id>.md (default /tmp/maestro)
"""
import json
import os
import re
import signal
import sys
from datetime import datetime, timezone

# Under the 5 s in hooks.json, so a stall ends here quietly and not as a hook error.
TIMEOUT_S = 3
OLD_AFTER_H = 3
TEXT_MAX = 300
SLUG = r"(?:act|decide)-[\w.-]*\w"
FIELD = re.compile(r"^\*\*([^*:]+)(?::\*\*|\*\*:)\s*(.*)$")


def ledger_path(session):
    folder = os.environ.get("MAESTRO_LEDGER_DIR") or "/tmp/maestro"
    for name in (session, session.split("-")[0]):
        path = os.path.join(folder, f"decisions-{name}.md")
        if os.path.isfile(path):
            return path
    return None


def parse(text):
    """([open section, ...] in file order, {decided slug, ...})."""
    part, fenced, field, sections, decided = None, False, None, [], set()
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
            field = None
            continue
        if fenced:
            continue
        heading = re.match(r"^(#{1,3})\s+(.*)$", line)
        if heading:
            field = None
            if len(heading[1]) < 3:
                part = heading[2].split()[0].lower() if heading[2].split() else None
            elif part == "open":
                m = re.match(rf"`?({SLUG})`?\s*(?:[—–:-]+\s*)?(.*)$", heading[2])
                # A heading with no slug still ends the section above it.
                sections.append({"slug": m[1], "title": m[2]} if m else {})
        elif part == "decided":
            m = re.match(rf"^[-*]\s[^—]*—\s*`?({SLUG})", line)
            if m:
                decided.add(m[1])
        elif part == "open" and sections:
            m = FIELD.match(line)
            if m:
                field = m[1].strip().lower()
                sections[-1][field] = m[2].strip()
            elif not line.strip():
                field = None
            elif field:
                sections[-1][field] += " " + line.strip()
    return [s for s in sections if s], decided


def age(asked):
    m = re.search(r"(\d{4}-\d\d-\d\d)[ T](\d\d:\d\d)(?::\d\d)?\s*(Z|[+-]\d\d:?\d\d)?", asked)
    if not m:
        return ""
    if m[3]:
        offset = "+0000" if m[3] == "Z" else m[3].replace(":", "")
        when = datetime.strptime(f"{m[1]} {m[2]} {offset}", "%Y-%m-%d %H:%M %z")
    else:
        when = datetime.strptime(f"{m[1]} {m[2]}", "%Y-%m-%d %H:%M").astimezone()
    hours = int((datetime.now(timezone.utc) - when).total_seconds() // 3600)
    if hours < OLD_AFTER_H:
        return ""
    return f" (asked {hours}h ago)" if hours < 48 else f" (asked {hours // 24}d ago)"


def message(text):
    sections, decided = parse(text)
    # A section left in Open after its answer was recorded would nag about a settled ask.
    waiting = [s for s in sections if s["slug"] not in decided]
    if not waiting:
        return None
    top = waiting[0]
    ask = " ".join((top.get("next") or top["title"] or "see the ledger").split())
    if len(ask) > TEXT_MAX:
        ask = ask[:TEXT_MAX - 1].rstrip() + "…"
    try:
        old = age(top.get("asked", ""))
    except ValueError:
        old = ""
    return f"Next for you ({len(waiting)}): {ask} #{top['slug']}{old}"


def main():
    payload = json.load(sys.stdin)
    # Untested under Codex, which loads the same hooks.json; its payload carries turn_id and a
    # rollout transcript.
    if "turn_id" in payload or os.path.basename(payload.get("transcript_path") or "").startswith("rollout-"):
        return
    session = payload["session_id"]
    if not re.fullmatch(r"\w[\w-]*", session):
        return
    path = ledger_path(session)
    if not path:
        return
    with open(path, encoding="utf-8", errors="replace") as f:
        shown = message(f.read())
    if shown:
        print(json.dumps({"systemMessage": shown}))


def give_up(*_):
    raise TimeoutError


if __name__ == "__main__":
    try:
        signal.signal(signal.SIGALRM, give_up)
        signal.alarm(TIMEOUT_S)
        main()
    except BaseException:
        pass
    sys.exit(0)
