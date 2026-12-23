"""Where the hooks keep their logs: one file per stream per US Eastern month.

The folder is that of AGENT_FRICTION_LOG, else
${XDG_DATA_HOME:-~/.local/share}/agent-friction. Lines are only ever added.
"""
import json
import os
import re
import time
from datetime import datetime
from zoneinfo import ZoneInfo

ET = ZoneInfo("America/New_York")
ERR_MAX = 64 * 1024
MONTHLY = re.compile(r"-\d{4}-\d\d\.jsonl$")


def _explicit():
    value = os.environ.get("AGENT_FRICTION_LOG")
    return os.path.abspath(os.path.expanduser(value)) if value else None


def log_dir():
    explicit = _explicit()
    if explicit:
        return explicit if os.path.isdir(explicit) else os.path.dirname(explicit)
    base = os.environ.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
    return os.path.join(base, "agent-friction")


def stamp(at=None):
    return datetime.fromtimestamp(time.time() if at is None else at, ET).strftime("%Y-%m-%d %H:%M:%S %Z")


def monthly_path(stem, at=None):
    return os.path.join(log_dir(), f"{stem}-{stamp(at)[:7]}.jsonl")


def append(path, text):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, text.encode("utf-8", "replace"))
    finally:
        os.close(fd)


def log_error(where, err):
    try:
        path = os.path.join(log_dir(), "errors.log")
        if os.path.exists(path) and os.path.getsize(path) > ERR_MAX:
            os.replace(path, path + ".1")
        append(path, f"{time.strftime('%Y-%m-%d %H:%M:%S %Z')} {where}: {type(err).__name__}: {str(err)[:300]}\n")
    except Exception:
        pass


def _month_of(path):
    try:
        with open(path, encoding="utf-8") as f:
            month = json.loads(f.readline())["ts_et"][:7]
        if re.fullmatch(r"\d{4}-\d\d", month):
            return month
    except Exception:
        pass
    return stamp(os.path.getmtime(path))[:7]


def migrate():
    """Move a single-file corrections log to the monthly file of its first line."""
    explicit = _explicit()
    old = explicit if explicit and not os.path.isdir(explicit) else os.path.join(log_dir(), "corrections.jsonl")
    if MONTHLY.search(old) or not os.path.isfile(old):
        return
    claim = f"{old}.moving-{os.getpid()}"
    try:
        os.rename(old, claim)  # atomic: only one session moves it
    except FileNotFoundError:
        return
    target = os.path.join(log_dir(), f"corrections-{_month_of(claim)}.jsonl")
    try:
        os.link(claim, target)  # fails rather than overwrite
    except OSError:
        with open(claim, "rb") as f:
            append(target, f.read().decode("utf-8", "replace"))
    os.unlink(claim)
