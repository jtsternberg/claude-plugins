#!/usr/bin/env python3
"""Stop hook: in a session with nobody at the keyboard, push back once on a turn
that ends by asking a person.

Unattended means AGENT_FRICTION_UNATTENDED=1, or the latest prompt in the
transcript came from a hotline dial. Always exits 0; any error allows the stop.

Environment:
  AGENT_FRICTION_UNATTENDED=1  treat this session as unattended
  AGENT_FRICTION_TURN_END=off  disable
  AGENT_FRICTION_LOG           its folder holds the log (see logstore.py)
"""
import json
import os
import re
import sys

HOOKS = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.dirname(HOOKS)
sys.path[:0] = [HOOKS, PLUGIN]

import logstore  # noqa: E402

OFF = ("off", "0", "false", "no")
SESSION_CAP = 5
MESSAGE_MAX = 600
HOTLINE = re.compile(r"^\s*(?:/hotline:(?:hotline-)?ringing\b|\[CALL_ID:)")
MACHINE = re.compile(r"^\s*(?:<(?:task-notification|local-command|system-reminder|agent-message|teammate-message|"
                     r"cross-session-message|bash-)|Another Claude session sent|The coordinator sent|"
                     r"\[SYSTEM NOTIFICATION|\[Delayed-work timer\]|\[Recurring reminder|Quota reset;)")
# A hotline reply that ends this way has already been collected by the waiting caller.
HANDED_BACK = re.compile(r"(?:^|\n)STATUS: (?!WORK_IN_PROGRESS\b)[A-Z][A-Z0-9_]*(?: [^\n]*)? call_id=\S+\s*$")
REASON = ("Nobody is at the keyboard, so ending here stalls the work. Would a competent colleague ask this, "
          "or just do it? If you were told to check before this step, end your turn again with that question: "
          "this push is for questions nobody asked you to raise. Otherwise, if the step is reversible and "
          "follows from the goal you were given, decide it, say what you decided and how to undo it in one "
          "line, and continue. If it is destructive, cannot be undone, is visible to people outside this "
          "work, needs a credential, or is a real preference only the human can state, end your turn again "
          "with the one question and your recommendation.")
CALLEE_REASON = " This is a hotline call: finish with your STATUS line."


def last_turn(path):
    """(prompt id, from hotline, tool calls since it, final assistant text)."""
    import extract

    try:
        with open(path, "rb") as f:
            lines = f.read().split(b"\n")
    except (OSError, TypeError):
        return None, False, 0, ""
    calls, final, in_final = 0, [], True
    for line in reversed(lines):
        try:
            o = json.loads(line)
            kind, content = o.get("type"), o["message"]["content"]
        except Exception:
            continue
        if o.get("isSidechain"):
            continue
        if kind == "assistant":
            blocks = [b for b in content if isinstance(b, dict)] if isinstance(content, list) else []
            tools = sum(b.get("type") == "tool_use" for b in blocks)
            calls += tools
            text = extract.text_of(content).strip()
            if in_final and text:
                final.insert(0, text)
            if tools:
                in_final = False
        elif kind == "user":
            in_final = in_final and not final
            if o.get("isMeta") or o.get("isCompactSummary"):
                continue
            raw = extract.text_of(content).strip()
            origin = o.get("origin") if isinstance(o.get("origin"), dict) else {}
            if (not raw or origin.get("kind") in ("task-notification", "peer", "coordinator")
                    or o.get("promptSource") == "system" or o.get("turnOrigin") == "scheduled"):
                continue
            typed = extract.command_turn(raw) or raw
            if (MACHINE.search(typed) or extract.INTERRUPT_RX.search(typed) or extract.COMPACT_RX.search(typed)
                    or extract.match_first(extract.HOOK_SHAPES, typed)):
                continue
            return o.get("uuid"), bool(HOTLINE.search(typed)), calls, "\n\n".join(final)
    return None, False, calls, "\n\n".join(final)


def version():
    try:
        with open(os.path.join(PLUGIN, ".claude-plugin", "plugin.json"), encoding="utf-8") as f:
            return json.load(f)["version"]
    except Exception:
        return "unknown"


def state_path(session):
    return os.path.join(logstore.log_dir(), "turn-end-state", re.sub(r"[^\w.-]", "_", str(session)) + ".json")


def load_state(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save_state(path, state):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(tmp, path)


def log(event, payload, **fields):
    line = {"event": event, "ts_et": logstore.stamp(), "session_id": payload.get("session_id"),
            "cwd": payload.get("cwd"), **fields, "hook_version": version()}
    logstore.append(logstore.monthly_path("turn-ends"), json.dumps(line, ensure_ascii=False) + "\n")


def scrubbed(message):
    import extract
    from collections import defaultdict

    return extract.scrub(message, "hook", defaultdict(list))


def main():
    if os.environ.get("AGENT_FRICTION_TURN_END", "").strip().lower() in OFF:
        return
    payload = json.load(sys.stdin)
    # Codex loads the same hooks.json; its payload carries turn_id and a rollout transcript.
    if "turn_id" in payload or os.path.basename(payload.get("transcript_path") or "").startswith("rollout-"):
        return
    path = state_path(payload.get("session_id"))
    state = load_state(path)
    forced = os.environ.get("AGENT_FRICTION_UNATTENDED") == "1"
    prompt, callee, calls, text = last_turn(payload.get("transcript_path"))
    # The transcript may not hold the final message yet when Stop fires.
    text = payload.get("last_assistant_message") or text

    from endings import ending

    if state.get("pending"):
        same = state.get("prompt") == prompt
        state["pending"] = False
        save_state(path, state)
        result = ("question" if ending(text) else "work") if same else "interrupted"
        log("outcome", payload, result=result, tool_calls=max(0, calls - state.get("calls", 0)) if same else None)
        if same:
            return
    if not (forced or callee) or payload.get("stop_hook_active"):
        return
    if (prompt is not None and state.get("prompt") == prompt) or HANDED_BACK.search(text):
        return
    kind = ending(text)
    if not kind or state.get("pushes", 0) >= SESSION_CAP:
        return
    # State first: if it cannot be saved there is no push, so nothing can loop.
    save_state(path, {"pushes": state.get("pushes", 0) + 1, "pending": True, "prompt": prompt, "calls": calls})
    log("push", payload, message=scrubbed(text)[-MESSAGE_MAX:], ending=kind)
    print(json.dumps({"decision": "block", "reason": REASON + (CALLEE_REASON if callee else "")}))


if __name__ == "__main__":
    try:
        main()
    except BaseException as e:
        logstore.log_error("turn-end", e)
    sys.exit(0)
