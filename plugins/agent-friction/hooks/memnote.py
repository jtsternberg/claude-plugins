"""Shared reader for Claude Code memory notes (frontmatter with a `metadata:` block).

Stdlib only. A deliberately small parser: the notes use one top-level level of
keys plus one indented `metadata:` mapping, and nothing here needs more. It
never raises on malformed input; `parse_note` returns None when there is no
frontmatter block.
"""
import json
import re
from datetime import date, timedelta

KINDS = ("stance", "fact", "temporary")
RECHECK_DAYS = 30
_DATE = re.compile(r"\b(\d{4})-(\d{2})-(\d{2})\b")
_TOP = re.compile(r"^([A-Za-z_][\w-]*):[ \t]*(.*)$")
_SUB = re.compile(r"^[ \t]+([A-Za-z_][\w-]*):[ \t]*(.*)$")


def _scalar(raw):
    raw = raw.strip()
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        try:
            return json.loads(raw)
        except ValueError:
            return raw[1:-1]
    if len(raw) >= 2 and raw[0] == "'" and raw[-1] == "'":
        return raw[1:-1].replace("''", "'")
    return raw


def parse_note(text):
    """Return (top, meta, body) or None. `top` and `meta` map key -> str."""
    if not text.startswith("---"):
        return None
    lines = text.split("\n")
    if lines[0].strip() != "---":
        return None
    end = next((i for i in range(1, len(lines)) if lines[i].strip() == "---"), None)
    if end is None:
        return None
    top, meta, block = {}, {}, None
    for line in lines[1:end]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        m = _TOP.match(line)
        if m and not line[0].isspace():
            block = m.group(1)
            top[block] = _scalar(m.group(2))
            continue
        m = _SUB.match(line)
        if m and block == "metadata":
            meta[m.group(1)] = _scalar(m.group(2))
    return top, meta, "\n".join(lines[end + 1:])


def to_date(value):
    try:
        y, mo, d = (int(x) for x in _DATE.search(value or "").groups())
        return date(y, mo, d)
    except (AttributeError, ValueError):
        return None


def all_dates(value):
    out = []
    for m in _DATE.finditer(value or ""):
        try:
            out.append(date(*(int(x) for x in m.groups())))
        except ValueError:
            pass
    return out


def due_date(meta):
    """Date a note must be looked at again, or None.

    `recheck_after` wins; a fact without one falls back to checked + 30 days;
    a temporary note uses the earliest date in `until` (a condition plus a
    look-again date counts, and the earliest errs toward surfacing it).
    """
    d = to_date(meta.get("recheck_after"))
    if d:
        return d
    if meta.get("kind") == "fact":
        c = to_date(meta.get("checked"))
        return c + timedelta(days=RECHECK_DAYS) if c else None
    if meta.get("kind") == "temporary":
        ds = all_dates(meta.get("until"))
        return min(ds) if ds else None
    return None
