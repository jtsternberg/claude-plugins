#!/usr/bin/env python3
"""UserPromptSubmit hook: log the user's messages that correct the agent.

Prints nothing (unless AGENT_FRICTION_RESET=1) and always exits 0. A detector
that needs the network or a model runs in a detached copy of this script
(`--background`), so the prompt is never held up.

Environment:
  AGENT_FRICTION_CORRECTIONS=off  disable
  AGENT_FRICTION_DETECTOR         model:sonnet (default) | model:<name> | jev | text
  AGENT_FRICTION_LOG              log file (default $XDG_DATA_HOME/agent-friction/corrections.jsonl)
  AGENT_FRICTION_RESET=1          on a text-detector hit, tell the agent to run off-track
"""
import json
import os
import re
import subprocess
import sys
import time

HOOKS = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.dirname(HOOKS)
sys.path[:0] = [HOOKS, PLUGIN]

DEFAULT_DETECTOR = "model:sonnet"
OFF = ("off", "0", "false", "no")
ERR_MAX = 64 * 1024
TAIL_BYTES = 1024 * 1024
PREVIOUS_MAX = 600
WEBHOOK = re.compile(r"https?://\S*(?:hooks\.slack\.com|/webhooks?/|hooks\.zapier\.com)\S*", re.I)
MACHINE_TAGS = re.compile(r"^\s*<(?:agent-message|teammate-message|cross-session-message)\b")
RESET_LINE = ("agent-friction: the user's message reads as a correction. Run the off-track skill "
              "before you continue.")


def log_path():
    explicit = os.environ.get("AGENT_FRICTION_LOG")
    if explicit:
        return os.path.abspath(os.path.expanduser(explicit))
    base = os.environ.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
    return os.path.join(base, "agent-friction", "corrections.jsonl")


def append(path, text):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, text.encode("utf-8", "replace"))
    finally:
        os.close(fd)


def log_error(where, err):
    try:
        path = os.path.join(os.path.dirname(log_path()), "errors.log")
        if os.path.exists(path) and os.path.getsize(path) > ERR_MAX:
            os.replace(path, path + ".1")
        append(path, f"{time.strftime('%Y-%m-%d %H:%M:%S %Z')} {where}: {type(err).__name__}: {str(err)[:300]}\n")
    except Exception:
        pass


def human_message(payload):
    """The text the user typed, or None for anything a machine wrote."""
    import extract

    if os.environ.get("CLAUDE_CODE_ENTRYPOINT") == "sdk-cli":
        return None
    # Codex loads the same hooks.json; its payload carries turn_id and a rollout transcript.
    if "turn_id" in payload or os.path.basename(payload.get("transcript_path") or "").startswith("rollout-"):
        return None
    raw = payload.get("prompt")
    if not isinstance(raw, str) or MACHINE_TAGS.search(raw):
        return None
    message = extract.command_turn(raw) or extract.strip_noise(raw)
    if not message or (message.startswith("/") and len(message.split()) == 1):
        return None
    if len(message) > 4000:  # extract.py does not count a paste this long as the user's own
        return None
    if (extract.match_first(extract.AGENT_SHAPES, message) or extract.match_first(extract.HOOK_SHAPES, message)
            or extract.COMPACT_RX.search(message) or extract.INTERRUPT_RX.search(message)):
        return None
    return message


def scrubbed(message):
    import extract
    from collections import defaultdict

    return WEBHOOK.sub("[REDACTED:webhook]", extract.scrub(message, "hook", defaultdict(list)))


def previous_assistant(path, size):
    """Visible text of the assistant turn that precedes the current prompt."""
    try:
        with open(path, "rb") as f:
            start = max(0, size - TAIL_BYTES)
            f.seek(start)
            lines = f.read(size - start).split(b"\n")
    except (OSError, TypeError):
        return ""
    found, length = [], 0
    for line in reversed(lines):
        try:
            o = json.loads(line)
            kind, content = o.get("type"), o["message"]["content"]
        except Exception:
            continue
        if o.get("isSidechain") or o.get("isMeta"):
            continue
        if isinstance(content, str):
            blocks = [content]
        else:
            blocks = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
        blocks = [b.strip() for b in blocks if b.strip()]
        if kind == "assistant":
            found[:0] = blocks
            length += sum(map(len, blocks))
            if length >= PREVIOUS_MAX:
                break
        elif kind == "user" and blocks and found:
            break
    return "\n\n".join(found)[-PREVIOUS_MAX:]


def version():
    try:
        with open(os.path.join(PLUGIN, ".claude-plugin", "plugin.json"), encoding="utf-8") as f:
            return json.load(f)["version"]
    except Exception:
        return "unknown"


def record(job, verdict):
    from datetime import datetime
    from zoneinfo import ZoneInfo

    line = {
        "ts_et": datetime.fromtimestamp(job["at"], ZoneInfo("America/New_York")).strftime("%Y-%m-%d %H:%M:%S %Z"),
        "session_id": job["session_id"],
        "cwd": job["cwd"],
        "message": scrubbed(job["message"]),
        "detector": verdict.detector,
        "score": verdict.score,
        "verdict": verdict.verdict,
        "previous_assistant": scrubbed(previous_assistant(job["transcript_path"], job["transcript_size"])),
        "hook_version": version(),
    }
    append(log_path(), json.dumps(line, ensure_ascii=False) + "\n")


def detect(job, name):
    """Run the named detector; a slow one that cannot answer falls back to `text`."""
    import detectors

    message = job["message"]
    if name != "text":
        try:
            if scrubbed(message) != message:
                return detectors.text(message)  # looks like it holds a secret: keep it local
            if name == "jev":
                return detectors.jev(message)
            if name == "model" or name.startswith("model:"):
                return detectors.model(message, name.partition(":")[2] or "sonnet")
            raise ValueError("unknown detector")
        except FileNotFoundError:
            pass  # CLI not installed
        except Exception as e:
            log_error(name, e)
    return detectors.text(message)


def run_job(job, name):
    verdict = detect(job, name)
    if verdict.hit:
        record(job, verdict)
    return verdict


def main():
    if os.environ.get("AGENT_FRICTION_CORRECTIONS", "").strip().lower() in OFF:
        return
    if sys.argv[1:2] == ["--background"]:
        run_job(json.load(sys.stdin), sys.argv[2])
        return
    payload = json.load(sys.stdin)
    message = human_message(payload)
    if message is None:
        return
    transcript = payload.get("transcript_path")
    try:
        size = os.path.getsize(transcript)
    except (OSError, TypeError):
        size = 0
    job = {"at": time.time(), "message": message, "session_id": payload.get("session_id"),
           "cwd": payload.get("cwd"), "transcript_path": transcript, "transcript_size": size}
    name = os.environ.get("AGENT_FRICTION_DETECTOR") or DEFAULT_DETECTOR
    reset = os.environ.get("AGENT_FRICTION_RESET") == "1"
    if name == "text":
        hit = run_job(job, "text").hit
    else:
        child = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--background", name],
                                 stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                 start_new_session=True)
        child.stdin.write(json.dumps(job).encode())
        child.stdin.close()
        # A background verdict arrives too late to add context, so reset follows `text`.
        import detectors
        hit = reset and detectors.text(message).hit
    if reset and hit:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit",
                                                 "additionalContext": RESET_LINE}}))


if __name__ == "__main__":
    try:
        main()
    except BaseException as e:
        log_error("hook", e)
    sys.exit(0)
