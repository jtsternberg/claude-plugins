#!/usr/bin/env python3
"""SessionStart hook / hand tool: list memory notes past their check date.

Usage: memory-due-sweep.py [--dir MEMORY_DIR] [--today YYYY-MM-DD]

With no --dir, finds the project's memory folder from the hook's `cwd` (or the
working directory): `<config>/projects/<cwd with non-alphanumerics as "-">/memory`,
trying each parent directory in turn. Prints nothing when no note is due.
Prints at most ten lines, oldest due date first. Never exits non-zero.
"""
import os
import re
import select
import sys
from datetime import date

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from memnote import due_date, parse_note  # noqa: E402

MAX_LINES = 10
HEAD_BYTES = 4096


def memory_dir(cwd):
    cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
    cur = os.path.abspath(cwd)
    while True:
        cand = os.path.join(cfg, "projects", re.sub(r"[^A-Za-z0-9]", "-", cur), "memory")
        if os.path.isdir(cand):
            return cand
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def due_notes(mdir, today):
    out = []
    for name in os.listdir(mdir):
        if not name.endswith(".md") or name == "MEMORY.md":
            continue
        try:
            with open(os.path.join(mdir, name), encoding="utf-8", errors="replace") as fh:
                parsed = parse_note(fh.read(HEAD_BYTES))
        except OSError:
            continue
        if parsed is None:
            continue
        top, meta, _ = parsed
        d = due_date(meta)
        if d and d < today:
            out.append((d, name, meta.get("kind", "?"), top.get("description", "")))
    return sorted(out)


def render(items):
    if not items:
        return ""
    shown = items if len(items) <= MAX_LINES - 1 else items[: MAX_LINES - 2]
    lines = ["These memory notes are past their check date. Verify before relying on them, then update `checked` (or `until`), or delete:"]
    for d, name, kind, desc in shown:
        desc = desc if len(desc) <= 80 else desc[:77] + "..."
        lines.append(f"- {name} ({kind}, due {d.isoformat()}): {desc}")
    if len(shown) < len(items):
        lines.append(f"- ...and {len(items) - len(shown)} more past due")
    return "\n".join(lines)


def main(argv):
    args = dict(zip(argv[::2], argv[1::2]))
    today = date.fromisoformat(args["--today"]) if "--today" in args else date.today()
    mdir = args.get("--dir")
    if not mdir:
        cwd = None
        if not sys.stdin.isatty() and select.select([sys.stdin], [], [], 0.2)[0]:
            import json
            try:
                cwd = json.load(sys.stdin).get("cwd")
            except ValueError:
                pass
        mdir = memory_dir(cwd or os.getcwd())
    if not mdir or not os.path.isdir(mdir):
        return
    text = render(due_notes(mdir, today))
    if text:
        print(text)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Exception:
        pass
    sys.exit(0)
