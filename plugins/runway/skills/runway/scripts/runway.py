#!/usr/bin/env python3
"""Report how much runway is left: Claude subscription quota and context window.

Quota comes from the endpoint the /usage command uses
(GET https://api.anthropic.com/api/oauth/usage), authorised with the OAuth token
Claude Code stores in the macOS Keychain or ~/.claude/.credentials.json.

Context usage is read from the session transcript under ~/.claude/projects/<slug>/,
using the token counts the API returned on the most recent assistant message.

Modes:
  (default)          full human-readable report
  --brief            one or two lines, for SessionStart / UserPromptSubmit hooks
  --json             raw data plus the verdict
  --throttle N       in --brief mode, stay silent if this session's check under N seconds
                     old said everything was fine, or that every tight quota bucket is
                     already armed or acknowledged (skips the network call entirely)
  --armed WAKE       record that this session armed its quota wake-up for WAKE
                     (YYYY-MM-DD HH:MM); pair with --bucket LABEL to name the bucket
  --ack [WAKE]       record that this session carries on without a wake-up for --bucket LABEL,
                     quiet until WAKE passes (default: that bucket's wake from the last check)
  --bucket LABEL     with --armed or --ack, the quota bucket it is for
  --record-model     cache the model from the hook payload and exit silently
  --session ID       session id (defaults to $CLAUDE_CODE_SESSION_ID)
  --cwd PATH         project path for the transcript
  --limit N          context window size override
  --no-self-install  never wire or repair hooks in ~/.claude/settings.json
  --hooks-version N  set by the installer in hook commands; not for manual use

A run without --brief wires missing or outdated hooks into ~/.claude/settings.json, unless
--no-self-install is passed or this script sits in a plugin whose hooks/hooks.json
already registers it. In a standalone copy, the SessionStart hook prints a `runway SETUP:`
line while the settings-file hooks are missing or outdated.
"""

import argparse
import contextlib
import email.utils
import functools
import hashlib
import http.client
import importlib.util
import json
import os
import re
import select
import shlex
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

try:
    import fcntl
except ImportError:  # Windows: readings are still cached, but concurrent callers can both fetch
    fcntl = None

USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
SCRIPT = Path(__file__).resolve()
INSTALLER = SCRIPT.parent / "install-hooks.py"
KEYCHAIN_SERVICE = "Claude Code-credentials"
QUOTA_TTL = 120
# The plugin hooks are killed after 15s, and one call can read the keychain, wait on another
# process's request and then make its own, so the three together have to end sooner.
KEYCHAIN_TIMEOUT = 2
FETCH_TIMEOUT = 7
LOCK_WAIT = 4
# What one call may take in all, leaving 2s of the 15 for starting python, the transcript read and the state write.
CALL_BUDGET = 13
# `security` exits with this when there is no such item, which is an answer.
KEYCHAIN_NO_ITEM = 44
# Seconds without a request: after a 429 with no Retry-After, doubling to the cap; after any
# other failure, ERROR_BACKOFF.
RATE_LIMIT_BACKOFF = 120
RATE_LIMIT_BACKOFF_CAP = 30 * 60
ERROR_BACKOFF = 60
# After a 401, for callers holding the refused token only: a refreshed login asks at once.
AUTH_BACKOFF = 60
# The running session's account: Claude Code itself reads $CLAUDE_CONFIG_DIR.
CLAUDE_DIR = Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")
STATE_FILE = CLAUDE_DIR / "runway" / "state.json"
LARGE_CONTEXT_LIMIT = 1_000_000
SMALL_CONTEXT_LIMIT = 200_000
DEFAULT_CONTEXT_LIMIT = LARGE_CONTEXT_LIMIT

# Model families whose window is 200k. Everything else is assumed to be 1M,
# which matches the current Claude Code defaults.
SMALL_CONTEXT_MODELS = ("haiku", "claude-3", "claude-2")
MODEL_CACHE_SIZE = 20
# Bucket key for an --armed run that named no bucket: it matches any bucket whose wake
# time is within ANY_BUCKET_SLACK of the one recorded.
ANY_BUCKET = "*"
ANY_BUCKET_SLACK = timedelta(minutes=10)
WAKE_FORMAT = "%Y-%m-%d %H:%M"
RESTART_PROMPT = "runway: quota has reset, carry on with the task you paused"
THROTTLE_MARKER_TTL = 24 * 3600

# Percent-used thresholds. Override any of them with RUNWAY_<SUBJECT>_<LEVEL>,
# e.g. RUNWAY_CONTEXT_WRAP_UP=85 or RUNWAY_QUOTA_STOP=99.
THRESHOLDS = {
    "context": {"notice": 80, "wrap_up": 90, "stop": 95},
    "quota": {"notice": 90, "wrap_up": 95, "stop": 98},
}
RESET_SOON_MINUTES = int(os.environ.get("RUNWAY_RESET_SOON_MINUTES") or 10)
LEVELS = ["ok", "notice", "wrap_up", "stop"]


def thresholds_for(subject):
    """Return the threshold map for a subject, applying RUNWAY_* env overrides."""
    values = dict(THRESHOLDS[subject])
    for level in values:
        override = os.environ.get(f"RUNWAY_{subject.upper()}_{level.upper()}")
        if override and override.strip().isdigit():
            values[level] = int(override)
    return values


def level_for(subject, percent):
    """Map a percent-used figure onto ok / notice / wrap_up / stop."""
    values = thresholds_for(subject)
    for level in ("stop", "wrap_up", "notice"):
        if percent >= values[level]:
            return level
    return "ok"


def bucket_applies(bucket, model):
    """True when the running model draws from this quota bucket.

    A bucket with no model scope meters everything, so it always applies. For a scoped
    one the API's is_active flag cannot answer this: it reports a Fable weekly bucket as
    active while Opus is running, so the scope name is matched against the model id
    instead. With no model to match, is_active is the only evidence left.
    """
    scope = bucket.get("scope_model")
    if not scope:
        return True
    if not model:
        return bucket.get("is_active", True)
    name = re.sub(r"[^a-z0-9]+", "-", scope.lower()).strip("-")
    pattern = rf"(?:^|-){re.escape(name)}"
    if re.search(r"\d", name):
        pattern += r"(?!-\d{1,2}(?!\d))"  # "Opus 5" must not match claude-opus-5-5
    return re.search(pattern, model.lower()) is not None


def apply_model(quota, model):
    """Mark which buckets the running model uses and set the quota level from those only."""
    for bucket in quota["buckets"]:
        bucket["applies"] = bucket_applies(bucket, model)
    quota["level"] = worst([b["level"] for b in quota["buckets"] if b["applies"]])


def worst(levels):
    """Return the most severe level in a list."""
    return max(levels, key=LEVELS.index) if levels else "ok"


def keychain_service():
    """The Keychain entry of the running session's account. Under a non-default
    $CLAUDE_CONFIG_DIR, Claude Code suffixes the service with the first 8 hex of
    sha256(<dir>) (observed: /Users/JT/.claude-alt -> ...-9d5a4ef0). Reading the
    unsuffixed entry there would report the default account's quota."""
    config = os.environ.get("CLAUDE_CONFIG_DIR")
    if not config:
        return KEYCHAIN_SERVICE
    return f"{KEYCHAIN_SERVICE}-{hashlib.sha256(config.encode()).hexdigest()[:8]}"


class LoginUnreadable(Exception):
    """The keychain did not answer and no file login can stand in: not the same as signed out."""


def read_credentials():
    """Return the parsed Claude Code credential blob, or None when there is no login.
    Raises LoginUnreadable when that cannot be told."""
    unanswered = False
    if sys.platform == "darwin":
        try:
            done = subprocess.run(
                ["security", "find-generic-password", "-s", keychain_service(), "-w"],
                capture_output=True, text=True, timeout=KEYCHAIN_TIMEOUT,
            )
            raw = done.stdout.strip()
            if raw:
                return json.loads(raw)
            unanswered = done.returncode != KEYCHAIN_NO_ITEM
        except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
            unanswered = True
    try:
        blob = json.loads((CLAUDE_DIR / ".credentials.json").read_text())
    except (OSError, json.JSONDecodeError):
        blob = None
    # On macOS Claude Code renews the Keychain item, so a file there can be long dead.
    if sys.platform == "darwin" and expired_login(blob):
        blob = None
    if blob is None and unanswered:
        raise LoginUnreadable("login unreadable (keychain did not answer)")
    return blob


def expired_login(blob):
    """True when the blob's OAuth login states an expiry (ms epoch) that has passed."""
    oauth = blob.get("claudeAiOauth") if isinstance(blob, dict) else None
    expires = oauth.get("expiresAt") if isinstance(oauth, dict) else None
    return isinstance(expires, (int, float)) and expires <= now_utc().timestamp() * 1000


def fetch_quota(token):
    """Call the OAuth usage endpoint and return its JSON payload."""
    request = urllib.request.Request(USAGE_URL, headers={
        "Authorization": f"Bearer {token}",
        "anthropic-beta": "oauth-2025-04-20",
        "User-Agent": "claude-cli/runway (external, cli)",
        "Accept": "application/json",
    })
    with urllib.request.urlopen(request, timeout=FETCH_TIMEOUT) as response:
        return json.loads(response.read().decode())


def bounded_fetch(token):
    """fetch_quota, given up after FETCH_TIMEOUT seconds of wall time. urllib's timeout restarts
    on every read, so a reply that trickles in would outlast it."""
    outcome = {}

    def run():
        try:
            outcome["payload"] = fetch_quota(token)
        except BaseException as error:  # re-raised by the caller below
            outcome["error"] = error

    # daemon: an abandoned request must not keep the process alive
    worker = threading.Thread(target=run, daemon=True)
    worker.start()
    worker.join(FETCH_TIMEOUT)
    if worker.is_alive():
        raise TimeoutError(f"no reply within {FETCH_TIMEOUT:g} seconds")
    if "error" in outcome:
        raise outcome["error"]
    return outcome["payload"]


def quota_cache_path():
    """This account's cached reading. The name carries a hash of the resolved config dir, so two
    accounts stay apart even when their runway/ state dirs are one directory."""
    account = hashlib.sha256(os.path.realpath(CLAUDE_DIR).encode()).hexdigest()[:8]
    return CLAUDE_DIR / "runway" / f"quota-cache-{account}.json"


@contextlib.contextmanager
def quota_lock():
    """Hold this account's cache lock, waiting up to LOCK_WAIT. Yields False when another
    process still holds it. A dir that cannot take a lock file yields True: an uncoordinated
    request beats no reading."""
    handle = None
    try:
        path = quota_cache_path().with_suffix(".lock")
        path.parent.mkdir(parents=True, exist_ok=True)
        handle = path.open("a")
    except OSError:
        pass
    if handle is None or fcntl is None:
        yield True
        return
    with handle:  # closing releases the lock, as does the process dying
        deadline = time.monotonic() + LOCK_WAIT
        held = False
        while not held:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                held = True
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    break
                time.sleep(0.05)
            except OSError:
                held = True
        yield held


def read_quota_cache():
    """The cache as a dict, with any field of the wrong type dropped."""
    try:
        cache = json.loads(quota_cache_path().read_text())
    except (OSError, ValueError):
        return {}
    if not isinstance(cache, dict):
        return {}
    number = (int, float)
    types = {"payload": dict, "fetched_at": number, "next_call_at": number, "failures": int,
             "error": str, "auth_token": str, "auth_until": number}
    cache = {key: value for key, value in cache.items()
             if isinstance(value, types.get(key, object))}
    if not iso_time(cache.get("fetched_at")):
        cache.pop("fetched_at", None)
    return cache


def write_quota_cache(cache):
    """Replace the cache atomically, since a caller that gave up on the lock reads it unlocked."""
    path = quota_cache_path()
    temporary = path.with_name(f"{path.name}.{os.getpid()}")
    try:
        temporary.write_text(json.dumps(cache))
        os.replace(temporary, path)
    except OSError:
        pass


def iso_time(epoch):
    """An epoch time as a UTC ISO timestamp, or None when there is none or no date can hold it."""
    if not epoch:
        return None
    try:
        return datetime.fromtimestamp(epoch, timezone.utc).isoformat(timespec="seconds")
    except (OverflowError, ValueError, OSError):
        return None


def quota_ttl():
    """Seconds a reading is served without a request: RUNWAY_QUOTA_TTL, else QUOTA_TTL."""
    raw = os.environ.get("RUNWAY_QUOTA_TTL", "").strip()
    return int(raw) if raw.isdigit() else QUOTA_TTL


def retry_after_seconds(headers, now):
    """A 429's Retry-After (seconds or an HTTP date) as seconds from now, or None when it is
    absent, unreadable or not in the future."""
    value = str((headers or {}).get("Retry-After") or "").strip()
    try:
        if value.isdigit():
            seconds = int(value)
        else:
            seconds = email.utils.parsedate_to_datetime(value).timestamp() - now
    except (TypeError, ValueError, IndexError, OverflowError):
        return None
    return seconds if seconds > 0 else None


def fingerprint(token):
    """Tells tokens apart in the shared cache without storing one."""
    return hashlib.sha256(token.encode()).hexdigest()[:12]


def auth_blocked_until(cache, token):
    """When the back-off a 401 earned this token ends, or 0 when it has none."""
    if not token or cache.get("auth_token") != fingerprint(token):
        return 0
    return cache.get("auth_until", 0)


def record_failure(cache, error, now, token, note=""):
    """Add the back-off a failed request earns, leaving the good reading in place."""
    code = getattr(error, "code", None)
    if code is None:
        cache["error"] = f"usage endpoint failed: {error}"
    else:
        hint = " (token expired, run `claude` to refresh)" if code == 401 else ""
        cache["error"] = f"usage endpoint returned HTTP {code}{hint}{note}"
    if code == 401:  # the login's fault, not the endpoint's: other tokens are not held back
        cache["auth_token"] = fingerprint(token)
        cache["auth_until"] = now + AUTH_BACKOFF
        return
    wait = ERROR_BACKOFF
    if code == 429:
        cache["failures"] = cache.get("failures", 0) + 1
        wait = retry_after_seconds(error.headers, now) or min(
            RATE_LIMIT_BACKOFF * 2 ** min(cache["failures"] - 1, 10), RATE_LIMIT_BACKOFF_CAP)
    cache["next_call_at"] = now + min(wait, RATE_LIMIT_BACKOFF_CAP)


class QuotaUnavailable(Exception):
    """No reading to serve: nothing is cached and no request can be made or has succeeded."""

    def __init__(self, message, backoff_until=None):
        super().__init__(message)
        self.backoff_until = backoff_until


def reading(cache, cached, gave_up=False, token=None):
    """A cache dict as one caller's reading: the payload plus how old and how good it is."""
    now = now_utc().timestamp()
    fetched_at = cache.get("fetched_at")
    next_call_at = max(cache.get("next_call_at", 0), auth_blocked_until(cache, token))
    backing_off = next_call_at > now
    backoff_until = iso_time(next_call_at) if backing_off else None
    error = cache.get("error")  # a success clears it, so it outlives the back-off until then
    if not fetched_at or cache.get("payload") is None:
        raise QuotaUnavailable(error or "usage endpoint busy: another process is still fetching",
                               backoff_until)
    expired = not 0 <= now - fetched_at < quota_ttl()
    errors = [error] if error else []
    if gave_up and expired:
        errors.append(f"usage reading is cached, {max(0, int((now - fetched_at) // 60))} min old")
    return {
        "payload": cache["payload"],
        "fetched_at": iso_time(fetched_at),
        "cached": cached,
        "stale": cached and (backing_off or expired),
        "backoff_until": backoff_until,
        "errors": errors,
    }


def request_usage(token):
    """One bounded request, whose reply has to be a JSON object."""
    payload = bounded_fetch(token)
    if not isinstance(payload, dict):
        raise ValueError("the reply is not a JSON object")
    return payload


def current_token():
    """The login's access token as it is now, or None when it cannot be read."""
    try:
        blob = read_credentials()
    except LoginUnreadable:
        return None
    return ((blob or {}).get("claudeAiOauth") or {}).get("accessToken")


def usage_reading(token, started=None):
    """This account's usage reading, shared by every process: at most one request per TTL, and
    none while a failed one is backing off. `started` is the time.monotonic() at which the
    caller began spending CALL_BUDGET."""
    started = time.monotonic() if started is None else started
    with quota_lock() as held:
        cache = read_quota_cache()
        now = now_utc().timestamp()
        # A clock stepped back leaves a wait longer than any that is recorded. It is written back,
        # or the limit would move with the clock and never run out.
        for key, cap in (("next_call_at", RATE_LIMIT_BACKOFF_CAP), ("auth_until", AUTH_BACKOFF)):
            if cache.get(key, 0) > now + cap:
                cache[key] = now + cap
                if held:
                    write_quota_cache(cache)
        fetched_at = cache.get("fetched_at")
        fresh = fetched_at and cache.get("payload") is not None \
            and 0 <= now - fetched_at < quota_ttl()
        blocked = max(cache.get("next_call_at", 0), auth_blocked_until(cache, token)) > now
        if fresh or not held or blocked:
            return reading(cache, cached=True, gave_up=not held, token=token)
        note = ""
        try:
            try:
                payload = request_usage(token)
            except urllib.error.HTTPError as refused:
                if refused.code != 401:
                    raise
                # Claude Code may have renewed the login since it was read.
                if time.monotonic() - started + KEYCHAIN_TIMEOUT + FETCH_TIMEOUT > CALL_BUDGET:
                    note = "; not retried, no time left in the hook"
                    raise
                newer = current_token()
                if not newer or newer == token:
                    raise
                token = newer
                payload = request_usage(token)
        except (OSError, ValueError, http.client.HTTPException) as error:
            record_failure(cache, error, now_utc().timestamp(), token, note)
            write_quota_cache(cache)
            return reading(cache, cached=True, token=token)
        cache = {"payload": payload, "fetched_at": now_utc().timestamp()}
        write_quota_cache(cache)
        return reading(cache, cached=False)


def minutes_until(stamp):
    """Return whole minutes from now until an ISO timestamp, or None."""
    if not stamp:
        return None
    when = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    return int((when - now_utc()).total_seconds() // 60)


def local_clock(stamp):
    """Format an ISO timestamp as local HH:MM."""
    if not stamp:
        return "n/a"
    return f"{datetime.fromisoformat(stamp.replace('Z', '+00:00')).astimezone():%H:%M}"


def now_utc():
    """The current time; tests patch this seam."""
    return datetime.now(timezone.utc)


def reset_label(stamp, now=None):
    """A reset as a model can't misread it: 12-hour local time with the zone, plus the day
    when it is not today and the date when it is a week or more out."""
    if not stamp:
        return "n/a"
    when = datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone()
    today = (now or now_utc()).astimezone().date()
    clock = f"{when.hour % 12 or 12}:{when:%M %p} {when:%Z}".strip()
    days = (when.date() - today).days
    if days == 0:
        return clock
    if 0 < days < 6:
        return f"{when:%a} {clock}"
    return f"{when:%a %b} {when.day} {clock}"


def pct(value):
    """A percent figure with at most one decimal and no trailing .0."""
    return f"{round(value, 1):g}"


def used_left(percent):
    """'3% used, 97% left': a bare percent was read as the amount left."""
    return f"{pct(percent)}% used, {pct(max(0.0, 100 - percent))}% left"


def time_left(minutes):
    """'in 3m' / 'in 4h 0m' / 'in 2d 23h', or '' when unknown or past."""
    if minutes is None or minutes < 0:
        return ""
    if minutes < 60:
        return f"in {minutes}m"
    if minutes < 24 * 60:
        return f"in {minutes // 60}h {minutes % 60}m"
    return f"in {minutes // 1440}d {minutes % 1440 // 60}h"


def resume_cron(stamp, pad_minutes=2):
    """Build a one-shot local-time cron expression for just after a reset timestamp."""
    if not stamp:
        return None
    when = datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone()
    when += timedelta(minutes=pad_minutes)
    return f"{when.minute} {when.hour} {when.day} {when.month} *"


def wake_clock(stamp, pad_minutes=2):
    """Local 'YYYY-MM-DD HH:MM' just after a reset timestamp, the time to hand `until`."""
    if not stamp:
        return None
    when = datetime.fromisoformat(stamp.replace("Z", "+00:00")).astimezone()
    return f"{when + timedelta(minutes=pad_minutes):{WAKE_FORMAT}}"


def stop_work_enabled():
    """RUNWAY_STOP_WORK opts back into pausing at a quota threshold instead of working on."""
    return os.environ.get("RUNWAY_STOP_WORK", "").strip().lower() not in ("", "0", "false", "no")


def quota_report(oauth, started=None):
    """Turn the usage payload into every bucket that reports a percent, plus a verdict level.
    With no token, from whatever is cached."""
    token = oauth.get("accessToken")
    shared = usage_reading(token, started) if token else reading(read_quota_cache(), cached=True)
    payload = shared.pop("payload")
    buckets = []
    for raw in payload.get("limits", []):
        if raw.get("percent") is None:
            continue
        scope = ((raw.get("scope") or {}).get("model") or {}).get("display_name")
        # A cached figure from before a reset says nothing about the window now open.
        outlived = shared["cached"] and (minutes_until(raw.get("resets_at")) or 0) < 0
        percent = 0 if outlived else raw["percent"]
        buckets.append({
            "kind": raw.get("kind"),
            "group": raw.get("group"),
            "label": f"{raw.get('kind')}:{scope}" if scope else raw.get("kind"),
            "scope_model": scope,
            "percent": percent,
            "resets_at": raw.get("resets_at"),
            "resets_local": local_clock(raw.get("resets_at")),
            "resets_label": reset_label(raw.get("resets_at")),
            "minutes_to_reset": minutes_until(raw.get("resets_at")),
            "resume_cron": resume_cron(raw.get("resets_at")),
            "wake_at": wake_clock(raw.get("resets_at")),
            "is_active": raw.get("is_active", True),
            "level": level_for("quota", percent),
        })
    session = next((b for b in buckets if b["group"] == "session"), None)
    return {
        "plan": oauth.get("subscriptionType"),
        "tier": oauth.get("rateLimitTier"),
        "buckets": buckets,
        "session": session,
        "level": worst([b["level"] for b in buckets]),
        **shared,
    }


def project_slug(cwd):
    """Return the ~/.claude/projects directory name Claude Code uses for a path."""
    return re.sub(r"[^A-Za-z0-9]", "-", str(cwd))


def find_transcript(session_id, cwd):
    """Locate the transcript for a session id, or the newest one for this cwd when there is none."""
    directory = CLAUDE_DIR / "projects" / project_slug(cwd)
    if session_id:
        named = directory / f"{session_id}.jsonl"
        if named.exists():
            return named
        elsewhere = sorted((CLAUDE_DIR / "projects").glob(f"*/{session_id}.jsonl"),
                           key=lambda p: p.stat().st_mtime, reverse=True)
        # another session's transcript would report its context as ours
        return elsewhere[0] if elsewhere else None
    logs = sorted(directory.glob("*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)
    return logs[0] if logs else None


def tail_lines(path, budget=4_000_000):
    """Yield the file's lines from last to first, reading at most `budget` bytes."""
    size = path.stat().st_size
    with path.open("rb") as handle:
        handle.seek(max(0, size - budget))
        chunk = handle.read()
    for line in reversed(chunk.split(b"\n")):
        if line.strip():
            yield line


def last_token_counts(path):
    """Return (tokens, model, breakdown) from the newest assistant token counts."""
    for line in tail_lines(path):
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        message = entry.get("message") or {}
        usage = message.get("usage")
        if entry.get("type") != "assistant" or not usage:
            continue
        breakdown = {
            "input": usage.get("input_tokens", 0),
            "cache_read": usage.get("cache_read_input_tokens", 0),
            "cache_creation": usage.get("cache_creation_input_tokens", 0),
            "output": usage.get("output_tokens", 0),
        }
        tokens = breakdown["input"] + breakdown["cache_read"] + breakdown["cache_creation"]
        return tokens, message.get("model"), breakdown
    return None, None, None


def hook_payload(wait=0.5):
    """Return the hook's stdin JSON, or an empty dict when not running as a hook."""
    try:
        if sys.stdin is None or sys.stdin.isatty():
            return {}
    except (OSError, ValueError):
        return {}
    try:
        if not select.select([sys.stdin], [], [], wait)[0]:
            return {}
    except (OSError, ValueError):
        pass  # not selectable: read it straight rather than treating it as empty
    try:
        raw = sys.stdin.read()
    except (OSError, ValueError):
        return {}
    try:
        payload = json.loads(raw) if raw.strip() else {}
    except json.JSONDecodeError:
        return {}
    return payload if isinstance(payload, dict) else {}


def reported_model(payload):
    """Pull the resolved model id out of a hook payload, if it carries one."""
    for key in ("model", "to_model"):
        value = payload.get(key)
        if isinstance(value, str) and value:
            return value
    return None


def remember_model(session_id, model):
    """Cache a session's resolved model id so later hook events can read it back."""
    if not session_id or not model:
        return
    state = read_state()
    models = state.get("models")
    models = models if isinstance(models, dict) else {}
    if models.get(session_id) == model:
        return
    models[session_id] = model
    state["models"] = dict(list(models.items())[-MODEL_CACHE_SIZE:])
    write_raw_state(state)


def remembered_model(session_id):
    """Return the resolved model id cached for a session, or None."""
    models = read_state().get("models")
    if isinstance(models, dict) and session_id:
        return models.get(session_id)
    return None


def record_armed(session_id, wake, label=None, ack=False):
    """Remember the wake a session armed (or acknowledged) for one bucket, so hooks stop asking.

    Keyed per bucket because the 5-hour and a weekly bucket can be tight at once; a single
    slot per session would flip between their wake times and re-request each in turn. An
    acknowledgement is stored as {"ack": wake} so the report can tell it from a real arm.
    """
    if not session_id or not wake:
        return
    state = read_state()
    armed = state.get("armed")
    armed = armed if isinstance(armed, dict) else {}
    wakes = armed.pop(session_id, None)
    wakes = wakes if isinstance(wakes, dict) else {}
    wakes[label or ANY_BUCKET] = {"ack": wake} if ack else wake
    armed[session_id] = wakes
    state["armed"] = dict(list(armed.items())[-MODEL_CACHE_SIZE:])
    write_raw_state(state)


def armed_wakes(session_id):
    """Return the {bucket label: wake time} map this session armed, or {}."""
    armed = read_state().get("armed")
    if isinstance(armed, dict) and session_id:
        wakes = armed.get(session_id)
        if isinstance(wakes, dict):
            return wakes
    return {}


def last_wake(label):
    """The wake time the most recent check computed for a bucket, or None."""
    wakes = read_state().get("wakes")
    return wakes.get(label) if isinstance(wakes, dict) and label else None


def parse_wake(value):
    """Read a recorded local wake time, or None when it is not one."""
    try:
        return datetime.strptime(str(value), WAKE_FORMAT)
    except ValueError:
        return None


def armed_entry(bucket, armed):
    """Return ("armed" | "ack", recorded wake) when this bucket is covered, else None.

    A record for the bucket's own label counts until its wake passes, not on an exact match,
    because resets_at jitters across minute boundaries between API calls. An unlabelled record
    could belong to any bucket, so it must also sit near this bucket's own wake.
    """
    now = datetime.now()
    armed = armed or {}
    for key in (bucket.get("label"), ANY_BUCKET):
        entry = armed.get(key)
        kind, wake = ("ack", entry.get("ack")) if isinstance(entry, dict) else ("armed", entry)
        when = parse_wake(wake)
        if not when or when <= now:
            continue
        if key == ANY_BUCKET:
            target = parse_wake(bucket.get("wake_at"))
            if not target or abs(when - target) > ANY_BUCKET_SLACK:
                continue
        return kind, wake
    return None


def is_armed(bucket, armed):
    """True when this bucket's wake is armed or acknowledged and has not fired yet."""
    return armed_entry(bucket, armed) is not None


def record_mark(bucket, flag):
    """The command that records an --armed or --ack, ready to run from any directory."""
    wake = bucket.get("wake_at") or "<that time>"
    return (f'`python3 "{SCRIPT}" {flag} "{wake}" '
            f'--bucket {shlex.quote(str(bucket["label"]))}`')


def env_context_limit():
    """Return the window size Claude Code's own override env var declares, or 0."""
    raw = os.environ.get("CLAUDE_CODE_MAX_CONTEXT_TOKENS") or ""
    return int(raw) if raw.strip().isdigit() else 0


def limit_for_model(model):
    """Return the context window a model id implies, or None when unrecognised."""
    name = (model or "").lower()
    if not name:
        return None
    if "1m" in name:
        return LARGE_CONTEXT_LIMIT
    if any(family in name for family in SMALL_CONTEXT_MODELS):
        return SMALL_CONTEXT_LIMIT
    return LARGE_CONTEXT_LIMIT


def configured_context_limit():
    """Read the context limit implied by the model set in the settings files."""
    for name in ("settings.local.json", "settings.json"):
        try:
            model = json.loads((CLAUDE_DIR / name).read_text()).get("model") or ""
        except (OSError, json.JSONDecodeError):
            continue
        limit = limit_for_model(model)
        if limit:
            return limit
    return None


def resolve_context_limit(override, tokens, model=None):
    """Pick the context window size, widening it if the session already exceeds it."""
    limit = override or int(os.environ.get("RUNWAY_CONTEXT_LIMIT") or 0) \
        or env_context_limit() or limit_for_model(model) \
        or configured_context_limit() or DEFAULT_CONTEXT_LIMIT
    return LARGE_CONTEXT_LIMIT if tokens and tokens > limit else limit


def context_report(transcript, limit_override, hook_model=None):
    """Turn a transcript's newest token counts into a context verdict."""
    tokens, api_model, breakdown = last_token_counts(transcript)
    if tokens is None:
        return None
    model = hook_model or remembered_model(transcript.stem) or api_model
    limit = resolve_context_limit(limit_override, tokens, model)
    percent = round(tokens / limit * 100, 1)
    return {
        "session": transcript.stem,
        "transcript": str(transcript),
        "model": model,
        "api_model": api_model,
        "tokens": tokens,
        "limit": limit,
        "percent": percent,
        "remaining": limit - tokens,
        "breakdown": breakdown,
        "level": level_for("context", percent),
    }


def keep_working_action(head, when, bucket, armed=None):
    """Default quota action: keep working, with the `until` wake armed before the 429 lands.

    A rate-limited request has no turn left to arm anything, so the wake goes up at
    wrap_up/stop while quota remains. It costs nothing while it waits.
    """
    base = f"{head}, refills {when}: keep working normally."
    if bucket["level"] == "notice":
        return base
    entry = armed_entry(bucket, armed)
    if entry and entry[0] == "armed":
        return (f"{base} The wake-up for {entry[1]} is already armed in this session: do not arm "
                "another.")
    if entry:
        return f"{base} Already acknowledged in this session without a wake-up: carry on."
    target = bucket.get("wake_at") or "the reset time from `runway.py --json`"
    payload = ("with a self-contained payload (the task, its resume point, and 'if the work is "
               "already finished, say so in one line and stop')")
    if bucket.get("group") != "session":
        return (f"{base} This reset is days away, so arming is your call. If the user wants the "
                f"session to wait that long, arm delayed-work:until for {target} {payload} and "
                f"run {record_mark(bucket, '--armed')}. Otherwise run "
                f"{record_mark(bucket, '--ack')}, say when it resets, and carry on.")
    return (f"{base} Now, once: arm delayed-work:until for {target} {payload}, run "
            f"{record_mark(bucket, '--armed')}, then carry on. If a request is 429ed, stop and "
            "wait for the wake line. Set RUNWAY_STOP_WORK=1 to pause until the reset instead.")


def all_armed(context, quota, armed):
    """True when every tight quota bucket is armed or acknowledged and the context is fine.

    Default mode only. The agent then has nothing to do until the reset, so the brief line
    drops its invoke-the-skill nudge and the prompt hook throttles as if the check were clean.
    """
    if stop_work_enabled() or (context and context["level"] != "ok"):
        return False
    tight = [b for b in (quota or {}).get("buckets", [])
             if b.get("applies", True) and b["level"] in ("wrap_up", "stop")]
    return bool(tight) and all(is_armed(b, armed) for b in tight)


def build_actions(context, quota, armed=None, model=None):
    """Describe what to do about every subject past a threshold, plus buckets to ignore.

    Returns (actions, notes). Notes name a tight bucket that does not meter the running
    model, which agents otherwise read as an order to stop. With no known model there is
    nothing to name, so such a bucket gets neither.
    """
    model = model or (context or {}).get("model")
    actions = []
    notes = []
    if context and context["level"] != "ok":
        verb = {"notice": "Context past notice threshold",
                "wrap_up": "Context nearly full",
                "stop": "Context effectively full"}[context["level"]]
        actions.append(f"{verb} ({used_left(context['percent'])} of {context['limit']:,}): "
                       "finish the current step, then hand off to a fresh session: use the "
                       "`handoff` skill if it is installed, otherwise leave the user a brief "
                       "summary in chat to start the new session from.")
    for bucket in (quota or {}).get("buckets", []):
        if bucket["level"] == "ok":
            continue
        if not bucket.get("applies", True):
            if model:
                notes.append(
                    f"{bucket['label']} quota {used_left(bucket['percent'])} DOES NOT APPLY to "
                    f"this session: that bucket meters {bucket['scope_model']} only and this session "
                    f"is running {model}. Ignore it and keep working - it is not a reason to "
                    "stop or pause.")
            continue
        minutes = bucket["minutes_to_reset"]
        left = time_left(minutes)
        when = bucket["resets_label"] + (f" ({left})" if left else "")
        head = f"{bucket['label']} quota {used_left(bucket['percent'])}"
        if not stop_work_enabled() or bucket["level"] == "notice":
            actions.append(keep_working_action(head, when, bucket, armed))
        elif minutes is not None and minutes <= RESET_SOON_MINUTES:
            actions.append(f"{head}, but refills in {minutes}m at {bucket['resets_label']}: "
                           "pause here and resume after the reset.")
        elif bucket["resume_cron"]:
            restart = (f"schedule the restart in this session with CronCreate (cron "
                       f"\"{bucket['resume_cron']}\", recurring false, prompt: "
                       f"\"{RESTART_PROMPT}\"). Keep this session open, because a session "
                       "cron dies with its session.")
            if bucket["level"] == "stop":
                actions.append(f"{head}: finish the current step, then pause until {when}. Tell "
                               f"the user, and {restart}")
            else:
                actions.append(f"{head}: stop starting new work and finish the step in flight. "
                               f"Quota refills {when}. If you pause before then, {restart}")
        else:
            actions.append(f"{head}: stop starting new work and pause after the current step. "
                           f"Quota refills {when}.")
    return actions, notes


@functools.lru_cache(maxsize=None)
def load_installer():
    """Import install-hooks.py, which owns the hook commands, their version, and the plugin check.

    It sits next to this script in the plugin and in a standalone copy alike. None when it is
    missing, so a lone runway.py still reports instead of crashing.
    """
    try:
        spec = importlib.util.spec_from_file_location("runway_install_hooks", INSTALLER)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    except (OSError, ImportError, AttributeError, SyntaxError):
        return None
    return module


def ships_plugin_hooks(script=SCRIPT):
    """True when this script sits in a plugin whose hooks/hooks.json already registers it."""
    installer = load_installer()
    return bool(installer) and installer.ships_plugin_hooks(script)


def setup_problems():
    """List what is missing or stale in the settings-file hooks, empty when all is well.

    Always empty inside the plugin, whose hooks.json is the install.
    """
    if ships_plugin_hooks():
        return []
    installer = load_installer()
    if not installer:
        return [f"cannot find {INSTALLER.name} next to {SCRIPT.name}"]
    try:
        settings = json.loads((CLAUDE_DIR / "settings.json").read_text())
    except FileNotFoundError:
        settings = {}
    except (OSError, json.JSONDecodeError):
        return ["settings.json is not valid JSON"]
    return installer.problems(settings, plugin=False)


def fix_hint():
    """Tell the agent how to repair the hooks, and what to ask the user when it cannot."""
    command = f'python3 "{INSTALLER}"'
    return (f"Run `{command}`, then tell the user to restart Claude Code. If that command is "
            f"denied or fails with a permission error, ask the user to type `! {command}` in "
            "the prompt and restart Claude Code.")


def setup_line(problems):
    """Build the hook line that flags a missing or outdated install."""
    return f"runway SETUP: hooks need installing ({'; '.join(problems)}). {fix_hint()}"


def self_install_notice(ok, output):
    """Describe the outcome of wiring missing hooks during a manual run."""
    notice = [f"runway: hooks were missing, {'wired them' if ok else 'install failed'}"]
    notice += [f"  {line}" for line in output.splitlines()]
    notice.append("  Restart Claude Code to load them." if ok else f"  {fix_hint()}")
    return "\n".join(notice)


def install_hooks():
    """Run the installer next to this script against our settings file. Returns (ok, output)."""
    if not INSTALLER.exists():
        return False, f"cannot find {INSTALLER}"
    try:
        done = subprocess.run([sys.executable, str(INSTALLER),
                               "--settings", str(CLAUDE_DIR / "settings.json")],
                              capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError) as error:
        return False, str(error)
    return done.returncode == 0, (done.stdout + done.stderr).strip()


def collect(session_id, cwd, limit_override, hook_model=None, new_session=False):
    """Gather quota and context figures plus an overall verdict.

    A new session has no transcript or token counts yet, so their absence is not reported.
    """
    report = {"quota": None, "context": None, "actions": [], "notes": [], "level": "ok",
              "armed_quiet": False, "setup": [], "errors": []}
    oauth, unreadable = {}, False
    started = time.monotonic()
    try:
        oauth = (read_credentials() or {}).get("claudeAiOauth") or {}
    except LoginUnreadable as error:
        unreadable = True
        report["errors"].append(str(error))
    if not unreadable and not oauth.get("accessToken"):
        report["errors"].append("no OAuth token found; run `claude` and sign in")
    else:
        try:
            report["quota"] = quota_report(oauth, started)
            report["errors"] += report["quota"].pop("errors", [])
        except QuotaUnavailable as error:
            if not unreadable:  # with no token, "nothing cached" adds nothing
                report["errors"].append(str(error))
            if error.backoff_until:
                report["quota_backoff_until"] = error.backoff_until
        except (OSError, ValueError) as error:
            report["errors"].append(f"usage endpoint failed: {error}")

    transcript = find_transcript(session_id, cwd)
    if transcript:
        report["context"] = context_report(transcript, limit_override, hook_model)
    if not new_session and not transcript:
        report["errors"].append(f"no transcript found for {cwd}")
    elif not new_session and not report["context"]:
        report["errors"].append(f"no assistant token counts yet in {transcript.name}")

    model = (report["context"] or {}).get("model") or hook_model or remembered_model(session_id)
    if report["quota"]:
        apply_model(report["quota"], model)

    armed = armed_wakes(session_id)
    report["actions"], report["notes"] = build_actions(report["context"], report["quota"], armed,
                                                       model)
    report["armed_quiet"] = all_armed(report["context"], report["quota"], armed)
    report["level"] = worst([part["level"] for part in (report["context"], report["quota"])
                             if part])
    return report


def bar(percent, width=24):
    """Render a fixed-width ASCII meter for a 0-100 percentage."""
    filled = max(0, min(width, round(width * percent / 100)))
    return "[" + "#" * filled + "-" * (width - filled) + "]"


def level_tag(level):
    """The level as printed: 'ok' alone was read as a cue to act on the figures beside it."""
    return "ok, no action needed" if level == "ok" else level


def reading_note(report):
    """' (cached N min ago) (endpoint backing off until HH:MM)', each part only when it applies."""
    quota = report["quota"] or {}
    note = ""
    if quota.get("cached"):
        since = now_utc() - datetime.fromisoformat(quota["fetched_at"])
        age = max(0, int(since.total_seconds() // 60))
        note += f" (cached {age} min ago)"
    until = quota.get("backoff_until") or report.get("quota_backoff_until")
    if until:
        note += f" (endpoint backing off until {local_clock(until)})"
    return note


def render_full(report):
    """Print the long human-readable report."""
    lines = []
    quota = report["quota"]
    if quota:
        plan = " / ".join(filter(None, [quota["plan"], quota["tier"]]))
        lines.append(f"Quota{f' ({plan})' if plan else ''}{reading_note(report)}")
        for bucket in quota["buckets"]:
            left = time_left(bucket["minutes_to_reset"])
            when = bucket["resets_label"] + (f" ({left})" if left else "")
            flags = "" if bucket.get("applies", True) \
                else f"  ({bucket['scope_model']} only - not this session)"
            lines.append(f"  {bucket['label']:<22} {bar(bucket['percent'])} "
                         f"{used_left(bucket['percent'])}  resets {when}{flags}")

    elif reading_note(report):
        lines.append(f"Quota unavailable{reading_note(report)}")

    context = report["context"]
    if context:
        parts = context["breakdown"]
        lines += ["", f"Context window ({context['model'] or 'unknown model'})",
                  f"  {'used':<22} {bar(context['percent'])} {used_left(context['percent'])}  "
                  f"{context['tokens']:,} / {context['limit']:,}",
                  f"  free {context['remaining']:,} tokens   "
                  f"cache-read {parts['cache_read']:,}, "
                  f"cache-write {parts['cache_creation']:,}, "
                  f"fresh input {parts['input']:,}",
                  f"  session {context['session']}"]

    lines += ["", f"Verdict: {level_tag(report['level'])}"]
    lines += [f"  - {action}" for action in report["actions"]]
    lines += [f"  - ignore: {note}" for note in report.get("notes", [])]
    lines += [f"! {error}" for error in report["errors"]]
    print("\n".join(lines))


def render_brief(report):
    """Print the compact hook line, plus action lines when something is tight."""
    parts = []
    session = (report["quota"] or {}).get("session")
    note = reading_note(report)
    weekly = [b for b in (report["quota"] or {}).get("buckets", [])
              if b.get("group") == "weekly" and b.get("applies", True)]
    if session:
        parts.append(f"5h quota {used_left(session['percent'])} "
                     f"(resets {session['resets_label']}){note}")
    elif weekly:
        figures = [f"weekly{' ' + b['scope_model'] if b.get('scope_model') else ''} "
                   f"{used_left(b['percent'])} (resets {b['resets_label']})" for b in weekly]
        parts.append(f"quota: 5h n/a (none reported), {', '.join(figures)}{note}")
    elif note:
        parts.append(f"quota{'' if report['quota'] else ' unavailable'}{note}")
    context = report["context"]
    if context:
        parts.append(f"context {used_left(context['percent'])} of {context['limit']:,}")
    if not parts:
        parts.append("no readings")
    print(f"runway [{level_tag(report['level'])}]: " + " | ".join(parts))
    for action in report["actions"]:
        print(f"runway ACTION: {action}")
    for note in report.get("notes", []):
        print(f"runway IGNORE: {note}")
    if report.get("setup"):
        print(setup_line(report["setup"]))
    if (report["level"] != "ok" and not report.get("armed_quiet")) or report.get("setup"):
        print("runway: invoke the `runway` skill before continuing.")
    for error in report["errors"]:
        print(f"runway warn: {error}")


def read_state():
    """Return the cached previous check, or an empty dict."""
    try:
        return json.loads(STATE_FILE.read_text())
    except (OSError, json.JSONDecodeError):
        return {}


def write_raw_state(state):
    """Write the whole state blob, creating its directory on first use."""
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    try:
        STATE_FILE.write_text(json.dumps(state))
    except OSError:
        pass


# throttle is rebuilt below; the rest are snapshot fields no reader uses, dropped from old files.
DROPPED_STATE_KEYS = ("throttle", "checked_at", "level", "session", "context_percent",
                      "quota_percent")


def write_state(report, session_id=None):
    """Persist the buckets' wake times and this session's throttle marker, keeping other keys."""
    now = int(time.time())
    previous = read_state()
    payload = {k: v for k, v in previous.items() if k not in DROPPED_STATE_KEYS}
    wakes = {b["label"]: b["wake_at"] for b in (report["quota"] or {}).get("buckets", [])
             if b.get("wake_at")}
    if wakes:
        payload["wakes"] = wakes
    markers = previous.get("throttle")
    markers = markers if isinstance(markers, dict) else {}
    markers = {sid: m for sid, m in markers.items()
               if isinstance(m, dict) and now - m.get("at", 0) < THROTTLE_MARKER_TTL}
    if session_id:
        # Keyed per session: one session arming its wake must not silence another that
        # sits at the same quota without having armed anything.
        markers[session_id] = {"at": now, "quiet": report["level"] == "ok"
                               or bool(report.get("armed_quiet"))}
    if markers:
        payload["throttle"] = markers
    write_raw_state(payload)


def mark_quiet(session_id):
    """Start this session's throttle window now, so the prompt after an arm or ack is silent."""
    state = read_state()
    markers = state.get("throttle")
    markers = markers if isinstance(markers, dict) else {}
    markers[session_id] = {"at": int(time.time()), "quiet": True}
    state["throttle"] = markers
    write_raw_state(state)


def throttled(seconds, session_id):
    """True when this session's recent check was fine, or fully armed, so it can stay silent."""
    if not seconds or not session_id:
        return False
    markers = read_state().get("throttle")
    marker = markers.get(session_id) if isinstance(markers, dict) else None
    if not isinstance(marker, dict) or not marker.get("quiet"):
        return False
    return int(time.time()) - marker.get("at", 0) < seconds


def main():
    parser = argparse.ArgumentParser(description="Claude Code quota and context runway")
    parser.add_argument("--brief", action="store_true", help="compact output for hooks")
    parser.add_argument("--json", action="store_true", help="emit raw JSON")
    parser.add_argument("--throttle", type=int, default=0, metavar="SECONDS",
                        help="with --brief, stay silent if this session's check this recent was "
                             "ok, or had every tight quota bucket armed or acknowledged")
    parser.add_argument("--session", default=os.environ.get("CLAUDE_CODE_SESSION_ID"),
                        help="session id (defaults to $CLAUDE_CODE_SESSION_ID, else newest)")
    parser.add_argument("--cwd", default=os.getcwd(), help="project path for the transcript")
    parser.add_argument("--limit", type=int, help="context window size override")
    parser.add_argument("--record-model", action="store_true",
                        help="cache the model from the hook payload and exit, printing nothing")
    parser.add_argument("--armed", metavar="WAKE",
                        help="record that this session armed its quota wake-up (YYYY-MM-DD HH:MM)")
    parser.add_argument("--ack", nargs="?", const="", metavar="WAKE",
                        help="record that this session carries on without a wake-up for --bucket, "
                             "quiet until WAKE (default: the bucket's wake from the last check)")
    parser.add_argument("--bucket", metavar="LABEL",
                        help="with --armed or --ack, the quota bucket it is for")
    parser.add_argument("--no-self-install", action="store_true",
                        help="skip wiring the hooks when they are missing or outdated")
    parser.add_argument("--hooks-version", type=int, metavar="N",
                        help="set by the installer in hook commands; not for manual use")
    args = parser.parse_args()

    payload = hook_payload()
    event = payload.get("hook_event_name")
    session_id = payload.get("session_id") or args.session
    hook_model = reported_model(payload)
    remember_model(session_id, hook_model)

    if args.record_model:
        return 0

    if args.armed:
        if not session_id:
            print("runway warn: --armed needs a session id (--session or "
                  "$CLAUDE_CODE_SESSION_ID); nothing recorded", file=sys.stderr)
            return 0
        record_armed(session_id, args.armed, args.bucket)
        if not stop_work_enabled():
            mark_quiet(session_id)
        return 0

    if args.ack is not None:
        wake = args.ack or last_wake(args.bucket)
        if not session_id or not args.bucket or not wake:
            print("runway warn: --ack needs a session id, --bucket, and a wake time (passed, or "
                  "from a check that saw that bucket); nothing recorded", file=sys.stderr)
            return 0
        record_armed(session_id, wake, args.bucket, ack=True)
        if not stop_work_enabled():
            mark_quiet(session_id)
        return 0

    if not args.brief and not args.no_self_install and setup_problems():
        # stderr, so --json stays machine-readable on the run that installs
        print(self_install_notice(*install_hooks()), file=sys.stderr)

    if args.brief and throttled(args.throttle, session_id):
        return 0

    report = collect(session_id, args.cwd, args.limit, hook_model,
                     new_session=event == "SessionStart")
    if event == "SessionStart":
        report["setup"] = setup_problems()
    write_state(report, session_id)
    if args.json:
        print(json.dumps(report, indent=2))
    elif args.brief:
        render_brief(report)
    else:
        render_full(report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
