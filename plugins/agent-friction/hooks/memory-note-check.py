#!/usr/bin/env python3
"""PreToolUse hook (Write|Edit): refuse a memory note that lacks provenance.

Reads the hook JSON on stdin, rebuilds what the note will contain after the
call, and prints a `permissionDecision: deny` when it is missing `metadata.kind`
or `metadata.source`, or the field its kind needs. No model calls. Fails open:
any error means the write proceeds.

Switch off with AGENT_FRICTION_MEMORY_CHECK=off (also 0, false, no).

Legacy notes: if the file already exists, the call is allowed whenever the
note's set of problems after the call is a subset of the set before it. A small
fix to an old note passes; a note can only get better or stay as it was.
"""
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from memnote import KINDS, all_dates, parse_note  # noqa: E402

ABSOLUTE = re.compile(r"\b(never|must not|mustn't|always ask|do not ever|don't ever)\b", re.I)


def is_memory_note(path):
    p = os.path.normpath(path)
    parent = os.path.dirname(p)
    return (
        p.endswith(".md")
        and os.path.basename(p) != "MEMORY.md"
        and os.path.basename(parent) == "memory"
        and os.path.basename(os.path.dirname(os.path.dirname(parent))) == "projects"
    )


def problems(text):
    parsed = parse_note(text)
    if parsed is None:
        return {"kind", "source"}
    top, meta, body = parsed
    out = set()
    kind = meta.get("kind", "").strip()
    source = meta.get("source", "").strip()
    if kind not in KINDS:
        out.add("kind")
    if not source:
        out.add("source")
    elif re.match(r"agent\b", source, re.I) and not re.sub(r"^agent\b[\s:;,.\-—]*", "", source, flags=re.I):
        out.add("source")
    if kind == "fact":
        if not all_dates(meta.get("checked")):
            out.add("checked")
        if meta.get("recheck_after") and not all_dates(meta.get("recheck_after")):
            out.add("recheck_after")
    if kind == "temporary" and not all_dates(meta.get("until")):
        out.add("until")
    if (
        source
        and re.match(r"agent\b", source, re.I)
        and kind != "fact"
        and not meta.get("harm", "").strip()
        and ABSOLUTE.search(top.get("description", "") + "\n" + body)
    ):
        out.add("harm")
    return out


HELP = {
    "kind": "`kind:` stance, fact or temporary",
    "source": "`source:` the person's words in quotes with a date, or `agent: <what it was inferred from>`",
    "checked": "`checked: YYYY-MM-DD` (optional `recheck_after:` date, default 30 days; optional `check:` how to verify)",
    "recheck_after": "`recheck_after:` as a YYYY-MM-DD date",
    "until": "`until:` a YYYY-MM-DD date, or the condition that ends it plus a date to look again",
    "harm": "`harm:` what goes wrong if the rule is not followed, or rewrite it as the stance behind it",
}


def reason(missing):
    fields = "; ".join(HELP[k] for k in ("kind", "source", "checked", "recheck_after", "until", "harm") if k in missing)
    return (
        "Memory note not saved. Before saving, answer three questions: is this a stance (how to work, lasts) "
        "or one situation; whose word is it (the person's, quoted with a date, or yours, with what you inferred it from); "
        "and will it still be true in a month, and how would someone check. "
        "Add under `metadata:` " + fields + ". Then write the note again."
    )


def after_text(tool, ti, path):
    if tool == "Write":
        return ti.get("content")
    if tool == "Edit":
        with open(path, encoding="utf-8") as fh:
            cur = fh.read()
        old, new = ti.get("old_string", ""), ti.get("new_string", "")
        if not old or old not in cur:
            return None
        return cur.replace(old, new) if ti.get("replace_all") else cur.replace(old, new, 1)
    return None


def main():
    if os.environ.get("AGENT_FRICTION_MEMORY_CHECK", "").lower() in ("off", "0", "false", "no"):
        return
    data = json.load(sys.stdin)
    ti = data.get("tool_input") or {}
    path = ti.get("file_path") or ""
    if data.get("tool_name") not in ("Write", "Edit") or not is_memory_note(path):
        return
    if not os.path.isabs(path):
        path = os.path.join(data.get("cwd") or os.getcwd(), path)
    existed = os.path.exists(path)
    after = after_text(data["tool_name"], ti, path) if (existed or data["tool_name"] == "Write") else None
    if after is None:
        return
    now = problems(after)
    if existed:
        with open(path, encoding="utf-8") as fh:
            now -= problems(fh.read())
    if not now:
        return
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": reason(now),
    }}))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
    sys.exit(0)
