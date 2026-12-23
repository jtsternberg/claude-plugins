#!/usr/bin/env python3
"""Extract the user's own messages from recent Claude Code / Codex transcripts.

Usage (US Eastern dates, --end exclusive):

    python3 extract.py --start 2026-12-15 --end 2026-12-20
    python3 extract.py --start 2026-12-22                 # open-ended
    python3 extract.py --start 2026-12-15 --end 2026-12-20 --out /tmp/scratch

Output goes to <out>/<start>_<end>/ (end spelled "open" when omitted); --out is
the output ROOT and defaults to $AGENT_FRICTION_DIR, else ~/.agent-friction/.
Only that period directory is wiped and rebuilt. Every other period directory
under the root that holds a messages.jsonl is added to the report's period
comparison table.

Files are picked by mtime >= start; messages by their own timestamp, so a session
spanning two periods contributes to each.

The correction and turn-end hooks' live logs for the period (hooks/logstore.py)
go to logged.jsonl and the report, and mark the matching bundle records.

Local only: no network, no model calls. Stdlib only.
Schema notes come from session-tools' lib/transcript.mjs (noise patterns,
isMeta / isCompactSummary / isSidechain handling) plus fields observed in the
transcripts themselves: origin.kind, promptSource, rowSource, entrypoint.
"""
import glob
import json
import os
import random
import re
import argparse
import shutil
import sys
import time
from collections import Counter, defaultdict
from datetime import datetime
from zoneinfo import ZoneInfo

DEFAULT_ROOT = os.environ.get("AGENT_FRICTION_DIR") or os.path.join(os.path.expanduser("~"), ".agent-friction")
DATA = None
ET = ZoneInfo("America/New_York")
CUTOFF = None  # set from --start
CUT_EPOCH = None
END = None  # exclusive upper bound; None = open-ended
BUNDLE_MAX = 1_200_000
SIZE_STOP = 25 * 1024 * 1024
BEFORE_MAX = 4000
AFTER_MAX = 1500

# ---------------------------------------------------------------- noise ----
NOISE = [re.compile(p) for p in (
    r"<system-reminder>[\s\S]*?</system-reminder>",
    r"<command-name>[\s\S]*?</command-name>",
    r"<command-message>[\s\S]*?</command-message>",
    r"<local-command-stdout>[\s\S]*?</local-command-stdout>",
    r"<local-command-stderr>[\s\S]*?</local-command-stderr>",
    r"<local-command-caveat>[\s\S]*?</local-command-caveat>",
    r"<task-notification>[\s\S]*?</task-notification>",
    r"<bash-input>[\s\S]*?</bash-input>",
    r"<bash-stdout>[\s\S]*?</bash-stdout>",
    r"<bash-stderr>[\s\S]*?</bash-stderr>",
    r"</?command-args>",
)]


def strip_noise(t):
    for r in NOISE:
        t = r.sub("", t)
    return t.strip()


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(b["text"] for b in content
                         if isinstance(b, dict) and b.get("type") == "text" and isinstance(b.get("text"), str))
    return ""


def command_turn(raw):
    m = re.search(r"<command-name>\s*([^<]*?)\s*</command-name>", raw)
    if not m or not m.group(1):
        return None
    a = re.search(r"<command-args>([\s\S]*?)</command-args>", raw)
    cmd = m.group(1) if m.group(1).startswith("/") else "/" + m.group(1)
    tail = a.group(1).strip() if a else ""
    return (cmd + " " + tail).strip()


def tool_label(name, inp):
    hint = ""
    if isinstance(inp, dict):
        for k in ("description", "command", "file_path", "path", "pattern", "skill", "prompt", "cmd"):
            if isinstance(inp.get(k), str):
                hint = inp[k]
                break
    hint = re.sub(r"\s+", " ", hint)[:120]
    return f"[tool: {name}: {hint}]" if hint else f"[tool: {name}]"


# --------------------------------------------------------------- secrets ---
SECRET_RULES = [
    ("pem", re.compile(r"-----BEGIN [A-Z0-9 ]+-----[\s\S]*?(?:-----END [A-Z0-9 ]+-----|$)")),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*")),
    ("github_pat", re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}")),
    ("github_token", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}")),
    ("slack_token", re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{8,}")),
    ("aws_key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("sk_key", re.compile(r"\bsk-[A-Za-z0-9_-]{16,}")),
    ("op_ref", re.compile(r"\bop://[^\s)\"'\]>]+")),
    ("bearer", re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}")),
    ("kv_secret", re.compile(
        r"(?i)\b(password|passwd|token|secret|api[_-]?key)(\s*=\s*|\s*[\"']\s*:\s*[\"']|\s*:\s*(?=[^\s'\"]*\d)(?=[^\s'\"]{12,}))[^\s'\"&,;)]{4,}")),
    ("hex_run", re.compile(r"(?<![0-9A-Za-z])[0-9a-fA-F]{32,}(?![0-9A-Za-z])")),
]
LONGRUN = re.compile(r"(?<![A-Za-z0-9+/_=-])[A-Za-z0-9+/_-]{32,}={0,2}(?![A-Za-z0-9+/_=-])")


def _long_run(m):
    s = m.group(0)
    core = s.rstrip("=")
    if not (re.search(r"\d", core) and re.search(r"[A-Za-z]", core)):
        return s
    # Paths, slugs and kebab ids are not tokens; a token mixes case + digits.
    if "/" in core.strip("/") and core.count("/") >= 2:
        return s
    if ("-" in core or "_" in core) and not (re.search(r"[a-z]", core) and re.search(r"[A-Z]", core)):
        return s
    return "\0LONGRUN\0"


def scrub(text, rid, log):
    if not text:
        return text
    for kind, rx in SECRET_RULES:
        def rep(m, kind=kind):
            log[kind].append(rid)
            if kind == "kv_secret":
                return m.group(1) + m.group(2) + f"[REDACTED:{kind}]"
            return f"[REDACTED:{kind}]"
        text = rx.sub(rep, text)

    def rep2(m):
        out = _long_run(m)
        if out == "\0LONGRUN\0":
            log["long_base64"].append(rid)
            return "[REDACTED:long_base64]"
        return out
    return LONGRUN.sub(rep2, text)


# --------------------------------------------------------------- markers ---
MARKERS = [
    ("bs", re.compile(r"\bbs\b|bullshit", re.I)),
    ("wtf", re.compile(r"\bwtf\b", re.I)),
    ("mmk", re.compile(r"\bm{2,}k\b|\bmkay\b|\bmmk\b", re.I)),
    ("?!", re.compile(r"\?!|!\?")),
    ("no_start", re.compile(r"^\s*no[,.]", re.I)),
    ("stop", re.compile(r"\bstop\b", re.I)),
    ("why_did_you", re.compile(r"why did you", re.I)),
    ("i_said", re.compile(r"\bi said\b", re.I)),
    ("i_told_you", re.compile(r"\bi told you\b", re.I)),
    ("again", re.compile(r"\bagain\b", re.I)),
    ("seriously", re.compile(r"\bseriously\b", re.I)),
    ("ugh", re.compile(r"\bugh+\b", re.I)),
    ("come_on", re.compile(r"\bcome on\b", re.I)),
    ("allcaps", re.compile(r"\b[A-Z]{4,}\b")),
]


def markers_of(t):
    return [n for n, rx in MARKERS if rx.search(t)]


# --------------------------------------------------------------- speaker ---
AGENT_SHAPES = [
    (re.compile(r"\[CALL_ID:|\[FOLLOW_UP\]|\[MODE: (?:work_order|quick_call|conference_call)\]"), "hotline dial payload"),
    (re.compile(r"^/hotline:(?:hotline-)?ringing\b"), "hotline ringing slash command"),
    (re.compile(r"^\s*Read the work order\b"), "work-order pointer"),
    (re.compile(r"^\s*#\s*Work order\b", re.I), "work-order heading"),
    (re.compile(r"\[SYSTEM NOTIFICATION"), "system notification"),
    (re.compile(r"^\s*\[Recurring reminder|^\s*\[every-\d+"), "scheduled reminder"),
    (re.compile(r"^Another Claude session sent a message"), "peer message"),
    (re.compile(r"^The coordinator sent a message"), "coordinator message"),
    (re.compile(r"^/agentic-run\b"), "agentic-run command (agent-launched)"),
    (re.compile(r"^\s*\[T3 Code: the agent in T3 thread"), "T3 relay of another agent's message"),
    (re.compile(r"^\s*\[Orchestrator(?: autopilot)?\]"), "orchestrator order (codex lane callee)"),
    (re.compile(r"^\s*\[Delayed-work timer\]"), "delayed-work timer wake"),
    (re.compile(r"^\s*\[[A-Z][\w .-]{2,40} (?:conductor|watcher)\]"), "conductor/watcher bracket-tagged order"),
    (re.compile(r"^\s*Overseer:\s"), "overseer message to a callee"),
    (re.compile(r"^\s*Quota reset; you were cut off"), "quota-reset resume prompt"),
]
HOOK_SHAPES = [
    (re.compile(r"^\s*Stop hook feedback"), "stop hook feedback"),
    (re.compile(r"^\s*Base directory for this skill:"), "skill body expansion"),
    (re.compile(r"^\s*\[Image: source:"), "image attachment stub"),
    (re.compile(r"^\s*<skill>\s*<name>"), "codex skill body injection"),
    (re.compile(r"^\s*(?:SessionStart|UserPromptSubmit|PreToolUse|PostToolUse)[^\n]{0,40}hook"), "hook output"),
    (re.compile(r"^\s*Caveat: The messages below were generated"), "local command caveat"),
]
COMPACT_RX = re.compile(r"^\s*This session is being continued from a previous conversation")
INTERRUPT_RX = re.compile(r"^\s*\[Request (?:interrupted|cancelled)")
DROP_CMDS = {"/clear", "/compact", "/exit", "/model", "/help", "/status", "/config"}


def match_first(rxs, t):
    for rx, why in rxs:
        if rx.search(t):
            return why
    return None


def classify_claude(o, text, sess):
    """Return (speaker, reason) or None to drop the record."""
    org = o.get("origin") or {}
    kind = org.get("kind") if isinstance(org, dict) else None
    rowsrc = o.get("rowSource")
    psrc = o.get("promptSource")

    if sess.is_sub or o.get("isSidechain"):
        return "agent", "subagent transcript file / isSidechain: prompt written by the parent agent"
    if kind == "task-notification":
        return None
    if kind in ("peer", "coordinator"):
        return "agent", f"origin.kind={kind}: another agent's message"
    why = match_first(AGENT_SHAPES, text)
    if why and kind != "human":
        return "agent", why
    if o.get("isMeta") or rowsrc in ("hook", "harness"):
        why = match_first(HOOK_SHAPES, text)
        return "hook", ("harness-injected (isMeta/rowSource=%s)%s" % (rowsrc, f": {why}" if why else ""))
    why = match_first(HOOK_SHAPES, text)
    if why:
        return "hook", why
    if psrc in ("system",) or o.get("turnOrigin") == "scheduled":
        return "agent", f"promptSource={psrc} turnOrigin={o.get('turnOrigin')}: scheduled/system wake"
    if INTERRUPT_RX.search(text):
        return "human", "interrupt marker: user pressed Esc (harness records it)"
    if kind == "human":
        if why := match_first(AGENT_SHAPES, text):
            return "agent", f"origin.kind=human but text is {why} (herdr paste / dial)"
        if sess.callee:
            return "unknown", f"origin.kind=human (promptSource={psrc}) inside a session started by an agent work order: could be the user attaching or a herdr paste"
        if len(text) > 4000:
            return "unknown", f"origin.kind=human (promptSource={psrc}) but {len(text)} chars: long paste, possibly agent-authored"
        return "human", f"origin.kind=human promptSource={psrc}"
    if o.get("entrypoint") == "t3-code" or psrc == "sdk":
        return "unknown", "t3-code/sdk entrypoint: GUI-app prompt, no origin field"
    if o.get("entrypoint") == "sdk-cli":
        return "unknown", "sdk-cli entrypoint: programmatic prompt"
    return "unknown", f"no origin.kind; rowSource={rowsrc} promptSource={psrc}"


def is_callee_start(text):
    return bool(match_first(AGENT_SHAPES, text)) and "Another Claude session" not in text


# ------------------------------------------------------------- claude -----
def out_of_window(ts):
    return ts is not None and (ts < CUTOFF or (END is not None and ts >= END))


def decode_dir(name):
    return "/" + name.strip("-").replace("-", "/") if name.startswith("-") else name


def to_et(ts):
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).astimezone(ET)
    except Exception:
        return None


class Session:
    def __init__(self, path, harness, sid, project, is_sub=False, parent=None):
        self.path, self.harness, self.sid, self.project = path, harness, sid, project
        self.is_sub, self.parent = is_sub, parent
        self.callee = False
        self.recs = []          # kept records (dict)
        self.buf = []           # assistant visible text since last kept record
        self.cur = None         # record currently collecting `after`
        self.compactions = 0
        self.seq = 0
        self.first_seen = False
        self.pre_window = 0
        self.model = None       # latest assistant model id seen
        self.version = None     # latest harness version seen
        self.awaiting = []      # records with no preceding model yet; filled by the next one
        self.originator = None  # codex session_meta originator

    def set_model(self, m):
        """Record the model of an assistant message / codex turn. Records that had
        no earlier model take the first one that follows."""
        if not isinstance(m, str) or not m or m.startswith("<"):
            return
        self.model = m
        for r in self.awaiting:
            r["model"] = m
        self.awaiting = []

    def kind(self, o=None):
        if self.harness == "codex":
            return "codex" if self.originator in (None, "codex-tui") else f"codex-{self.originator}"
        if self.is_sub:
            return "subagent"
        o = o or {}
        if o.get("entrypoint") == "sdk-cli":
            return "sdk-cli"
        if o.get("entrypoint") == "t3-code" or o.get("promptSource") == "sdk":
            return "t3"
        return "callee" if self.callee else "interactive"

    def prefix(self):
        if self.is_sub:
            return f"{self.parent[:8]}.{self.sid.replace('agent-', '')[:6]}"
        return self.sid[:8]

    def add_assistant(self, s):
        if not s:
            return
        self.buf.append(s)
        total, keep = 0, []
        for x in reversed(self.buf):
            keep.append(x)
            total += len(x) + 2
            if total > BEFORE_MAX * 2:
                break
        self.buf = list(reversed(keep))
        if self.cur is not None and self.cur["_after_len"] < AFTER_MAX:
            self.cur["_after"].append(s)
            self.cur["_after_len"] += len(s) + 2

    def add_user_record(self, ts, line_no, text, speaker, reason, kind="interactive", version=None):
        self.seq += 1
        before = "\n\n".join(self.buf)[-BEFORE_MAX:]
        rec = {
            "id": f"{self.prefix()}-{self.seq}",
            "session_id": self.sid, "project": self.project, "harness": self.harness,
            "transcript_path": self.path, "line": line_no,
            "ts_et": ts.strftime("%Y-%m-%d %H:%M:%S ET") if ts else "",
            "text": text, "speaker": speaker, "speaker_reason": reason,
            "before": before, "after": "",
            "after_compaction": self.compactions > 0, "compactions_before": self.compactions,
            "markers": markers_of(text),
            "model": self.model, "harness_version": version or self.version, "session_kind": kind,
            "_after": [], "_after_len": 0,
        }
        if self.model is None:
            self.awaiting.append(rec)
        self.recs.append(rec)
        self.cur = rec
        self.buf = []
        return rec

    def finish(self):
        # A session that exchanged peer/coordinator messages is a boss pane, not a plain interactive one.
        boss = any(r["speaker_reason"].startswith("origin.kind=") and "another agent" in r["speaker_reason"]
                   for r in self.recs)
        for r in self.recs:
            if r["model"] is None:
                r["model"] = "unknown"
            if boss and r["session_kind"] == "interactive":
                r["session_kind"] = "boss"
            r["after"] = "\n\n".join(r.pop("_after"))[:AFTER_MAX]
            r.pop("_after_len")


def read_claude(path, stats):
    rel = os.path.relpath(path, os.path.expanduser("~/.claude/projects"))
    parts = rel.split(os.sep)
    is_sub = "subagents" in parts
    stem = os.path.splitext(parts[-1])[0]
    parent = parts[1] if is_sub and len(parts) > 2 else None
    sess = Session(path, "claude", stem, decode_dir(parts[0]), is_sub, parent)
    cwd_seen = False
    with open(path, "r", errors="replace") as f:
        for n, line in enumerate(f, 1):
            head = line[:400]
            is_user = '"type":"user"' in head
            # Assistant records carry the long message body before `type`, so the
            # type key can sit far past the first 400 chars; match the role instead.
            is_asst = not is_user and '"role":"assistant"' in line
            if not (is_user or is_asst):
                if '"isCompactSummary":true' not in head:
                    continue
            try:
                o = json.loads(line)
            except Exception:
                stats["bad_lines"] += 1
                continue
            t = o.get("type")
            if not cwd_seen and o.get("cwd"):
                sess.project = o["cwd"]
                cwd_seen = True
            if o.get("version"):
                sess.version = o["version"]
            if t == "assistant":
                msg = o.get("message") or {}
                sess.set_model(msg.get("model"))
                content = msg.get("content")
                if isinstance(content, str):
                    sess.add_assistant(content.strip())
                    continue
                for b in content or []:
                    if not isinstance(b, dict):
                        continue
                    if b.get("type") == "text" and b.get("text", "").strip():
                        sess.add_assistant(strip_noise(b["text"]))
                    elif b.get("type") == "tool_use":
                        sess.add_assistant(tool_label(b.get("name", "tool"), b.get("input")))
                continue
            if t != "user":
                continue
            msg = o.get("message") or {}
            content = msg.get("content")
            if isinstance(content, list) and content and all(
                    isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
                continue
            raw = text_of(content)
            if o.get("isCompactSummary") is True or COMPACT_RX.search(raw):
                sess.compactions += 1
                continue
            cmd = command_turn(raw)
            if cmd:
                text = cmd
                if cmd.split()[0] in DROP_CMDS and len(cmd.split()) == 1:
                    continue
            else:
                text = strip_noise(raw)
            if not text:
                continue
            if o.get("origin", {}) and (o.get("origin") or {}).get("kind") == "task-notification":
                continue
            ts = to_et(o.get("timestamp", ""))
            if not sess.first_seen:
                sess.first_seen = True
                sess.callee = (is_callee_start(text) or o.get("entrypoint") == "sdk-cli"
                               or text.startswith("Work only in")) and not is_sub
            cls = classify_claude(o, text, sess)
            if cls is None:
                continue
            if out_of_window(ts):
                sess.pre_window += 1
                continue
            sess.add_user_record(ts, n, text, cls[0], cls[1], sess.kind(o), o.get("version"))
    sess.finish()
    return sess


# -------------------------------------------------------------- codex -----
CODEX_NOISE = re.compile(r"^\s*<(?:environment_context|permissions instructions|skills_instructions|user_instructions|INSTRUCTIONS|turn_aborted)")


def read_codex(path, stats):
    stem = os.path.splitext(os.path.basename(path))[0]
    sid = stem
    m = re.search(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", stem)
    if m:
        sid = m.group(1)
    sess = Session(path, "codex", sid, "?")
    with open(path, "r", errors="replace") as f:
        for n, line in enumerate(f, 1):
            try:
                o = json.loads(line)
            except Exception:
                stats["bad_lines"] += 1
                continue
            t = o.get("type")
            p = o.get("payload") if isinstance(o.get("payload"), dict) else None
            if t == "session_meta" and p:
                sess.project = p.get("cwd") or sess.project
                sess.sid = p.get("id") or sess.sid
                sess.version = p.get("cli_version") or sess.version
                sess.originator = p.get("originator") or sess.originator
                continue
            if t == "turn_context" and p:
                sess.set_model(p.get("model"))
            if t == "turn_context" and p and sess.project == "?" and p.get("cwd"):
                sess.project = p["cwd"]
            if t == "compacted":
                sess.compactions += 1
                continue
            msg = p if (t == "response_item" and p) else (o if t == "message" else None)
            if msg is None and p is not None and t in ("response_item",):
                msg = p
            if msg is None:
                continue
            ptype = msg.get("type")
            if ptype in ("function_call", "custom_tool_call"):
                args = msg.get("arguments") or msg.get("input") or ""
                try:
                    j = json.loads(args) if isinstance(args, str) else args
                except Exception:
                    j = {"cmd": str(args)}
                sess.add_assistant(tool_label(msg.get("name", "tool"), j if isinstance(j, dict) else {"cmd": str(j)}))
                continue
            if ptype != "message" and not (t == "message"):
                continue
            role = msg.get("role")
            text = "\n".join(b.get("text", "") for b in (msg.get("content") or [])
                             if isinstance(b, dict) and b.get("type") in ("input_text", "output_text")).strip()
            if role == "assistant":
                sess.add_assistant(text)
                continue
            if role != "user" or not text or CODEX_NOISE.search(text):
                continue
            text = strip_noise(text)
            if not text:
                continue
            if COMPACT_RX.search(text):
                sess.compactions += 1
                continue
            ts = to_et(o.get("timestamp", ""))
            if out_of_window(ts):
                sess.pre_window += 1
                continue
            if text.startswith("# AGENTS.md instructions"):
                sp, why = "hook", "codex injected AGENTS.md"
            elif (w := match_first(AGENT_SHAPES, text)):
                sp, why = "agent", w
            else:
                sp, why = "unknown", "codex transcript has no origin field; user turns may be the user or a dialing agent"
            sess.add_user_record(ts, n, text, sp, why, sess.kind())
    sess.finish()
    return sess


# ----------------------------------------------------------------- main ---
def render(r):
    logged = " | logged=correction" if r.get("logged") else ""
    return (f"=== {r['id']} | {r['ts_et']} | {r['project']} | session {r['session_id']} | "
            f"compactions_before={r['compactions_before']} | model={r['model']}{logged} ===\n"
            f"--- AGENT BEFORE ---\n{r['before']}\n"
            f"--- JT ---\n{r['text']}\n"
            f"--- AGENT AFTER ---\n{r['after']}\n\n")


# ----------------------------------------------------------- live logs ----
def read_log(folder, pattern, start, end):
    """Lines of the hooks' logs stamped inside [start, end), oldest first."""
    rows = []
    for path in sorted(glob.glob(os.path.join(glob.escape(folder), pattern))):
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    o = json.loads(line)
                    day = o["ts_et"][:10]
                except Exception:
                    continue
                if day >= start and (end is None or day < end):
                    rows.append(o)
    return sorted(rows, key=lambda o: o["ts_et"])


def match_logged(corrections, recs):
    """Mark the records the live hook flagged; a scrubbed prefix within one session identifies one."""
    def key(session, text):
        return session, " ".join((text or "").split())[:60]

    by_key = defaultdict(list)
    for r in recs:
        if r["speaker"] in ("human", "unknown"):
            by_key[key(r["session_id"], r["text"])].append(r)
    for c in corrections:
        found = by_key.get(key(c.get("session_id"), c.get("message")))
        r = found.pop(0) if found else None
        if r:
            r["logged"] = True
        c["record_id"] = r["id"] if r else None


def turn_end_summary(rows):
    pushes = sum(o.get("event") == "push" for o in rows)
    results = Counter(o.get("result") for o in rows if o.get("event") == "outcome")
    work, question = results["work"], results["question"]
    return (f"Turn-end pushes: {pushes}; ended in work {work}, in a second question {question}, "
            f"interrupted or not yet known {max(0, pushes - work - question)}")


def parse_day(s):
    return datetime.strptime(s, "%Y-%m-%d").replace(tzinfo=ET)


def day_counts(recs):
    d = defaultdict(int)
    for r in recs:
        if r["speaker"] in ("human", "unknown"):
            d[r["ts_et"][:10]] += 1
    return d


def comparison(recs, others, label_this):
    """others: [(label, messages.jsonl path)] for every other period on disk."""
    cols = []
    for label, path in others:
        rows = []
        with open(path) as f:
            for line in f:
                o = json.loads(line)
                rows.append({k: o[k] for k in ("speaker", "ts_et", "markers")})
        cols.append((label, rows))
    cols.append((label_this, [{k: r[k] for k in ("speaker", "ts_et", "markers")} for r in recs]))
    cols.sort(key=lambda c: min((r["ts_et"] for r in c[1]), default=""))
    out = ["## Period comparison\n\n"]
    hu = {n: [r for r in rs if r["speaker"] in ("human", "unknown")] for n, rs in cols}
    out.append("| | " + " | ".join(n for n, _ in cols) + " |\n|---|" + "---|" * len(cols) + "\n")
    for sp in ("human", "unknown", "agent", "hook"):
        out.append(f"| records: {sp} | " + " | ".join(str(sum(1 for r in rs if r["speaker"] == sp)) for _, rs in cols) + " |\n")
    out.append("| records: total | " + " | ".join(str(len(rs)) for _, rs in cols) + " |\n")
    out.append("| human+unknown | " + " | ".join(str(len(hu[n])) for n, _ in cols) + " |\n")
    for n, rs in cols:
        dc = day_counts(rs)
        days = sorted(dc)
        out.append(f"| human+unknown per day ({n}) | " + ", ".join(f"{d[5:]}: {dc[d]}" for d in days) + " |" + " |" * (len(cols) - 1) + "\n")
    for n, rs in cols:
        dc = day_counts(rs)
        out.append(f"| human+unknown mean/day ({n}) | " + (f"{sum(dc.values()) / len(dc):.1f} over {len(dc)} days" if dc else "-") + " |" + " |" * (len(cols) - 1) + "\n")
    out.append("| **marker hits per 100 human+unknown** | " + " | ".join("" for _ in cols) + " |\n")
    for m, _ in MARKERS:
        out.append(f"| {m} | " + " | ".join(
            f"{100 * sum(1 for r in hu[n] if m in r['markers']) / max(1, len(hu[n])):.1f}" for n, _ in cols) + " |\n")
    return "".join(out) + "\n"


def main():
    global CUTOFF, CUT_EPOCH, END, DATA
    ap = argparse.ArgumentParser(description="Extract the user's messages from agent transcripts.")
    ap.add_argument("--start", required=True, help="US Eastern date, inclusive (YYYY-MM-DD)")
    ap.add_argument("--end", default=None, help="US Eastern date, exclusive (default: open-ended)")
    ap.add_argument("--out", default=DEFAULT_ROOT,
                    help="output root; the period lands in <out>/<start>_<end>/ (default: $AGENT_FRICTION_DIR, else ~/.agent-friction/)")
    args = ap.parse_args()
    CUTOFF = parse_day(args.start)
    CUT_EPOCH = CUTOFF.timestamp()
    END = parse_day(args.end) if args.end else None
    if END is not None and END <= CUTOFF:
        sys.exit("--end must be after --start")
    root = os.path.abspath(os.path.expanduser(args.out))
    period = f"{args.start}_{args.end or 'open'}"
    DATA = os.path.join(root, period)
    win = f"{args.start} 00:00 ET" + (f" to {args.end} 00:00 ET (exclusive)" if args.end else " onward")
    others = [(os.path.basename(os.path.dirname(p)), p)
              for p in sorted(glob.glob(os.path.join(root, "*", "messages.jsonl")))
              if os.path.basename(os.path.dirname(p)) != period]
    t0 = time.time()
    if os.path.isdir(DATA):
        shutil.rmtree(DATA)
    os.makedirs(os.path.join(DATA, "bundles"))
    stats = Counter()
    log = defaultdict(list)
    failed = []

    files = [(f, "claude") for f in glob.glob(os.path.expanduser("~/.claude/projects/**/*.jsonl"), recursive=True)
             if os.path.getmtime(f) >= CUT_EPOCH]
    files += [(f, "codex") for f in glob.glob(os.path.expanduser("~/.codex/sessions/**/*.jsonl"), recursive=True)
              if os.path.getmtime(f) >= CUT_EPOCH]
    files.sort()
    sessions = []
    for f, h in files:
        try:
            s = read_claude(f, stats) if h == "claude" else read_codex(f, stats)
            sessions.append(s)
            stats["files_" + h] += 1
            stats["pre_window_skipped"] += s.pre_window
        except Exception as e:  # keep going; report
            failed.append((f, repr(e)))

    recs = [r for s in sessions for r in s.recs]
    recs.sort(key=lambda r: (r["ts_et"], r["id"]))
    ids = Counter(r["id"] for r in recs)
    dup = [i for i, c in ids.items() if c > 1]
    if dup:
        seen = Counter()
        for r in recs:
            if ids[r["id"]] > 1:
                seen[r["id"]] += 1
                r["id"] = f"{r['id']}x{seen[r['id']]}"

    for r in recs:
        for k in ("text", "before", "after"):
            r[k] = scrub(r[k], r["id"], log)
        r["markers"] = markers_of(r["text"]) if r["markers"] else r["markers"]
        if r["speaker"] in ("agent", "hook"):
            r["before"] = ""
            r["after"] = ""

    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "hooks"))
    import logstore

    log_folder = logstore.log_dir()
    corrections = read_log(log_folder, "corrections*.jsonl", args.start, args.end)
    match_logged(corrections, recs)
    with open(os.path.join(DATA, "logged.jsonl"), "w") as f:
        for c in corrections:
            f.write(json.dumps(c, ensure_ascii=False) + "\n")
    matched = sum(bool(c["record_id"]) for c in corrections)
    live = ["## Live logs", "",
            f"Logged corrections: {len(corrections)} ({matched} matched to a record, "
            f"{len(corrections) - matched} only in logged.jsonl)",
            turn_end_summary(read_log(log_folder, "turn-ends-*.jsonl", args.start, args.end))]

    with open(os.path.join(DATA, "messages.jsonl"), "w") as f:
        for r in recs:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    with open(os.path.join(DATA, "models.jsonl"), "w") as f:
        for r in recs:
            f.write(json.dumps({k: r[k] for k in ("id", "model", "harness_version", "session_kind")}) + "\n")

    with open(os.path.join(DATA, "redactions.txt"), "w") as f:
        f.write("Redaction counts per kind (values never recorded).\n\n")
        for k, v in sorted(log.items(), key=lambda kv: -len(kv[1])):
            idc = Counter(v)
            f.write(f"{k}: {len(v)} redactions in {len(idc)} records\n")
            f.write("  ids: " + ", ".join(f"{i}" + (f"(x{c})" if c > 1 else "") for i, c in sorted(idc.items())) + "\n\n")
        if not log:
            f.write("none\n")

    # ---- bundles
    pick = [r for r in recs if r["speaker"] in ("human", "unknown")]
    by_sess = defaultdict(list)
    for r in pick:
        by_sess[r["transcript_path"]].append(r)
    order = sorted(by_sess.values(), key=lambda rs: rs[0]["ts_et"])
    rendered = {id(r): render(r) for r in pick}
    total = sum(len(v.encode()) for v in rendered.values())
    size_break = Counter()
    for r in pick:
        size_break[(r["speaker"], r["harness"])] += len(rendered[id(r)].encode())

    nbundles = 0
    oversize_sessions = []
    if total <= SIZE_STOP:
        cur, cur_size, bundles = [], 0, []
        for rs in order:
            sz = sum(len(rendered[id(r)].encode()) for r in rs)
            if sz > BUNDLE_MAX:
                oversize_sessions.append((rs[0]["session_id"], sz))
                for r in rs:  # split long session across bundles, in order
                    s = len(rendered[id(r)].encode())
                    if cur and cur_size + s > BUNDLE_MAX:
                        bundles.append(cur); cur, cur_size = [], 0
                    cur.append(r); cur_size += s
                continue
            if cur and cur_size + sz > BUNDLE_MAX:
                bundles.append(cur); cur, cur_size = [], 0
            cur.extend(rs); cur_size += sz
        if cur:
            bundles.append(cur)
        for i, b in enumerate(bundles, 1):
            body = "".join(rendered[id(r)] for r in b)
            if len(body.encode()) > BUNDLE_MAX:  # single huge record
                stats["bundle_over_cap"] += 1
            p = os.path.join(DATA, "bundles", f"human-{i:02d}.txt")
            with open(p, "w") as f:
                f.write(body)
            with open(p.replace(".txt", ".numbered.txt"), "w") as f:
                for ln, l in enumerate(body.split("\n"), 1):
                    if ln == len(body.split("\n")) and l == "":
                        break
                    f.write(f"{ln:6d}\t{l}\n")
        nbundles = len(bundles)

    # ---- report
    by_sp = Counter(r["speaker"] for r in recs)
    by_proj = Counter((r["project"], r["speaker"]) for r in recs if r["speaker"] in ("human", "unknown"))
    proj_total = Counter()
    for (p, sp), c in by_proj.items():
        proj_total[p] += c
    by_day = defaultdict(Counter)
    for r in recs:
        by_day[r["ts_et"][:10]][r["speaker"]] += 1
    by_marker = Counter()
    by_marker_h = Counter()
    for r in recs:
        for m in r["markers"]:
            by_marker[m] += 1
            if r["speaker"] in ("human", "unknown"):
                by_marker_h[m] += 1
    reason_counts = Counter((r["speaker"], re.sub(r"\d+", "N", r["speaker_reason"])[:110]) for r in recs)

    rnd = random.Random(7)
    humans = [r for r in recs if r["speaker"] == "human"]
    unk = [r for r in recs if r["speaker"] == "unknown"]

    def sample(rs):
        return "\n".join(f"- {r['id']}: {re.sub(r'\s+', ' ', r['text'])[:100]!r}"
                         for r in rnd.sample(rs, min(10, len(rs))))

    with open(os.path.join(DATA, "extract-report.md"), "w") as f:
        w = f.write
        w("# Extract report\n\n")
        w(f"Run {datetime.now(ET).strftime('%Y-%m-%d %H:%M ET')}, {time.time() - t0:.0f}s. "
          f"Window: files modified on/after the start; messages stamped {win}.\n\n")
        w("## Counts\n\n")
        w(f"- Files read: {len(sessions)} (claude {stats['files_claude']}, codex {stats['files_codex']}); "
          f"subagent files among claude: {sum(1 for s in sessions if s.is_sub)}\n")
        w(f"- Files that failed to parse: {len(failed)}" + ("".join(f"\n  - {p}: {e}" for p, e in failed)) + "\n")
        w(f"- Unparseable JSON lines skipped inside files: {stats['bad_lines']}\n")
        w(f"- Messages dropped for predating the window (outside the window, in files that were modified later): {stats['pre_window_skipped']}\n")
        w(f"- Records written: {len(recs)}\n\n")
        w("\n".join(live) + "\n\n")
        w("Records by speaker: " + ", ".join(f"{k} {v}" for k, v in by_sp.most_common()) + "\n\n")
        w("Human+unknown records by project (top 25):\n\n")
        for p, c in proj_total.most_common(25):
            w(f"- {p}: {c} (human {by_proj[(p, 'human')]}, unknown {by_proj[(p, 'unknown')]})\n")
        w("\nRecords by model (speaker counts; model = assistant message before the record, else the one after):\n\n")
        w("| model | human | unknown | agent | hook | human+unknown |\n|---|---|---|---|---|---|\n")
        bym = defaultdict(Counter)
        for r in recs:
            bym[r["model"]][r["speaker"]] += 1
        for m_, c_ in sorted(bym.items(), key=lambda kv: -(kv[1]["human"] + kv[1]["unknown"])):
            w(f"| {m_} | {c_['human']} | {c_['unknown']} | {c_['agent']} | {c_['hook']} | {c_['human'] + c_['unknown']} |\n")
        w("\nHuman+unknown records by session kind:\n\n")
        for k_, c_ in Counter(r["session_kind"] for r in pick).most_common():
            w(f"- {k_}: {c_}\n")
        w("\nRecords by day (ET):\n\n")
        for d in sorted(by_day):
            w(f"- {d}: " + ", ".join(f"{k} {v}" for k, v in by_day[d].most_common()) + "\n")
        w("\nMarker hits (all records / human+unknown only):\n\n")
        for m, _ in MARKERS:
            w(f"- {m}: {by_marker[m]} / {by_marker_h[m]}\n")
        if others:
            w("\n" + comparison(recs, others, period))
        w("\n## Bundles\n\n")
        w(f"- Human+unknown records: {len(pick)}; total rendered size: {total:,} bytes ({total / 1048576:.2f} MB)\n")
        w("- By speaker/harness: " + ", ".join(f"{k[0]}/{k[1]} {v:,} B" for k, v in size_break.most_common()) + "\n")
        if total > SIZE_STOP:
            w(f"- **STOPPED**: total exceeds {SIZE_STOP // 1048576} MB; no bundles written. messages.jsonl is complete.\n")
        else:
            w(f"- Bundles written: {nbundles} (cap {BUNDLE_MAX:,} B each, whole sessions kept together)\n")
            if oversize_sessions:
                w("- Sessions larger than one bundle, split across bundles in order: " +
                  ", ".join(f"{s[:8]} ({z:,} B)" for s, z in oversize_sessions) + "\n")
            if stats["bundle_over_cap"]:
                w(f"- Bundles over cap because of one huge record: {stats['bundle_over_cap']}\n")
        w("\n## How `speaker` was decided\n\n")
        w("Fields used on Claude Code `type:user` records, in order: file under `/subagents/` or `isSidechain` -> agent; "
          "`origin.kind` task-notification -> dropped, peer/coordinator -> agent; text shapes of hotline dials "
          "(`[CALL_ID:`, `[FOLLOW_UP]`, `/hotline:ringing`, `Read the work order`, `# Work order`, scheduled reminders) -> agent; "
          "`isMeta` or `rowSource` hook/harness (skill bodies, Stop-hook feedback, image stubs) -> hook; "
          "`promptSource=system`/`turnOrigin=scheduled` -> agent; `origin.kind=human` (promptSource typed/queued) -> human, "
          "except: in a session whose first message is a work order/dial (callee session) -> unknown; over 4,000 chars -> unknown. "
          "Records with no origin field (t3-code/sdk entrypoints) -> unknown. Codex has no origin field: user turns are unknown "
          "unless they match an agent shape. Interrupt markers (`[Request interrupted by user]`) are kept as human.\n\n"
          "Dropped outright: tool-result-only records, task notifications, compaction summaries (counted into "
          "`compactions_before`), bare `/clear` `/compact` etc., `<bash-input>` / stdout echoes, and anything empty after "
          "stripping system-reminder/command envelopes. Slash commands are kept as `/cmd args`.\n\n"
          "`before`/`after` are blank on agent and hook records (kept for human/unknown only) to keep messages.jsonl small.\n\n")
        w("Reason breakdown:\n\n")
        for (sp, why), c in sorted(reason_counts.items(), key=lambda kv: -kv[1])[:30]:
            w(f"- {sp}: {c} — {why}\n")
        w("\n### Spot-check: 10 random `human`\n\n" + sample(humans) + "\n")
        w("\n### Spot-check: 10 random `unknown`\n\n" + sample(unk) + "\n")
        w("\n## Not done / unsure\n\n")
        w("- Secret scrub follows the order literally, including hex runs of 32+ chars, so full 40-char git SHAs are redacted. "
          "Base64-like runs with `/`, kebab slugs and lowercase-only hyphenated ids are left alone to protect paths and slugs; "
          "an all-lowercase hyphenated token would survive.\n")
        w("- Herdr pastes and overseer messages typed into boss/callee panes carry `origin.kind=human` just like the user's keystrokes; "
          "the callee-session and long-paste rules catch most, not all. Treat `human` as likely, not certain.\n")
        w("- Messages the user typed in a callee session are `unknown`, so the bundles hold some agent-written text.\n")
        w("- `before` is built from assistant text blocks and tool-call labels only; no thinking, no tool results.\n")
    print(f"records={len(recs)} bundles={nbundles} total_bytes={total} failed={len(failed)}")


if __name__ == "__main__":
    sys.exit(main())
