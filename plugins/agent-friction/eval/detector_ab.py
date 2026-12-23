#!/usr/bin/env python3
"""Compare the correction detectors on a friction record.

    detector_ab.py build   --data <record dir> --out <run dir> [--seed N]
    detector_ab.py show    --out <run dir> [--from N --count N]     # test messages, unlabelled
    detector_ab.py run     --out <run dir> --split dev|test --detector text|jev|haiku|sonnet
    detector_ab.py latency --out <run dir> --detector text|jev|haiku|sonnet [--calls N]
    detector_ab.py report  --out <run dir>

<record dir> holds `<period>/messages.jsonl` and `<period>/incidents.jsonl`.
<run dir> receives private transcript text: keep it out of any repository.

Gold labels for the test split go in <run dir>/gold.jsonl, one
{"id", "label": "yes"|"no"|"unsure", "reason"} per line. Without a line for a
message, the record's label stands.
"""
import argparse
import glob
import importlib.util
import json
import os
import random
import statistics
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor

PLUGIN = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path[:0] = [os.path.join(PLUGIN, "hooks"), PLUGIN]
import detectors  # noqa: E402

_spec = importlib.util.spec_from_file_location("correction_log", os.path.join(PLUGIN, "hooks", "correction-log.py"))
hook = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(hook)

N_POS, N_NEG, SHORT = 200, 400, 300
HOOK_NAME = {"text": "text", "jev": "jev", "haiku": "model:haiku", "sonnet": "model:sonnet"}


def read_jsonl(path):
    if not os.path.exists(path):
        return []
    with open(path, encoding="utf-8") as f:
        return [json.loads(l) for l in f if l.strip()]


def write_jsonl(path, rows):
    with open(path, "w", encoding="utf-8") as f:
        f.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)


def bucket(text):
    return "short" if len(text) < 80 else "medium" if len(text) < SHORT else "long"


def load_record(data):
    """Human messages the hook would look at, each with the record's label."""
    out, skipped_secret = [], 0
    for folder in sorted(glob.glob(os.path.join(data, "*", ""))):
        messages = read_jsonl(os.path.join(folder, "messages.jsonl"))
        incidents = {i["id"]: i for i in read_jsonl(os.path.join(folder, "incidents.jsonl"))}
        period = os.path.basename(folder.rstrip("/"))
        for m in messages:
            if m.get("speaker") != "human":
                continue
            text = hook.human_message({"prompt": m["text"]})
            if text is None:
                continue
            if "[REDACTED:" in text or hook.scrubbed(text) != text:
                skipped_secret += 1
                continue
            out.append({"id": f"{period}/{m['id']}", "period": period, "session": m["session_id"], "text": text,
                        "before": m.get("before", ""), "record": "yes" if m["id"] in incidents else "no"})
    return out, skipped_secret


def proportional(rows, n, rng):
    """n rows, allocated across (period, length) strata in proportion, at least one each."""
    strata = defaultdict(list)
    for r in rows:
        strata[(r["period"], bucket(r["text"]))].append(r)
    for s in strata.values():
        rng.shuffle(s)
    n = min(n, len(rows))
    quota = {k: max(1, int(n * len(v) / len(rows))) for k, v in strata.items()}
    order = sorted(strata, key=lambda k: n * len(strata[k]) / len(rows) % 1, reverse=True)
    while sum(quota.values()) < n:
        for k in order:
            if sum(quota.values()) < n and quota[k] < len(strata[k]):
                quota[k] += 1
    while sum(quota.values()) > n:
        quota[max(quota, key=quota.get)] -= 1
    return [r for k in sorted(strata) for r in strata[k][:quota[k]]]


def split_by_session(rows, rng):
    sessions = defaultdict(list)
    for r in rows:
        sessions[r["session"]].append(r)
    keys = sorted(sessions)
    rng.shuffle(keys)
    keys.sort(key=lambda k: -len(sessions[k]))
    totals = {"dev": [0, 0], "test": [0, 0]}
    for k in keys:
        pos = sum(r["record"] == "yes" for r in sessions[k])
        neg = len(sessions[k]) - pos
        split = min(totals, key=lambda s: (totals[s][0] * pos + totals[s][1] * neg / 2, sum(totals[s])))
        totals[split][0] += pos
        totals[split][1] += neg
        for r in sessions[k]:
            r["split"] = split


def build(args):
    rng = random.Random(args.seed)
    rows, secret = load_record(args.data)
    pos = [r for r in rows if r["record"] == "yes"]
    neg = [r for r in rows if r["record"] == "no"]
    picked = proportional(pos, N_POS, rng) + proportional(neg, N_NEG, rng)
    split_by_session(picked, rng)
    rng.shuffle(picked)
    os.makedirs(args.out, exist_ok=True)
    write_jsonl(os.path.join(args.out, "eval-set.jsonl"), picked)
    meta = {"seed": args.seed, "human_messages": len(rows), "record_positive": len(pos),
            "skipped_secret": secret, "picked": len(picked)}
    with open(os.path.join(args.out, "meta.json"), "w") as f:
        json.dump(meta, f, indent=1)
    print(json.dumps(meta))
    for s in ("dev", "test"):
        part = [r for r in picked if r["split"] == s]
        print(s, len(part), "record-yes", sum(r["record"] == "yes" for r in part))


def eval_rows(out, split):
    return [r for r in read_jsonl(os.path.join(out, "eval-set.jsonl")) if r["split"] == split]


def show(args):
    rows = eval_rows(args.out, args.split)[args.start:args.start + args.count]
    for n, r in enumerate(rows, args.start):
        before = " ".join(r["before"][-args.before:].split())
        print(f"--- {n} {r['id']}\nA: {before}\nU: {' '.join(r['text'][:args.chars].split())}")


def results_path(out, split, detector):
    return os.path.join(out, f"results-{detector}-{split}.jsonl")


def call(detector, text, question=None):
    if detector == "text":
        return detectors.text(text)
    if detector == "jev":
        return detectors.jev(text, question=question)
    return detectors.model(text, detector)


def run(args):
    """Score every message of a split. Resumable: finished ids are not asked again."""
    tag = args.detector if not args.question else f"{args.detector}-{args.question}"
    path = results_path(args.out, args.split, tag)
    done = {r["id"]: r for r in read_jsonl(path) if not r.get("error")}
    todo = [r for r in eval_rows(args.out, args.split) if r["id"] not in done]
    failures = []

    def one(row):
        if len(failures) >= 8:
            return None
        for attempt in (1, 2):
            start = time.time()
            try:
                v = call(args.detector, row["text"], args.question)
            except Exception as e:
                if attempt == 2:
                    failures.append(str(e))
                    return {"id": row["id"], "error": str(e)[:300]}
                time.sleep(2)
                continue
            return {"id": row["id"], "hit": v.hit, "score": v.score, "verdict": v.verdict,
                    "usage": v.usage, "secs": round(time.time() - start, 3)}

    with open(path, "a", encoding="utf-8") as f, ThreadPoolExecutor(max_workers=args.parallel) as pool:
        for result in pool.map(one, todo):
            if result:
                f.write(json.dumps(result, ensure_ascii=False) + "\n")
                f.flush()
    print(f"{tag} {args.split}: asked {len(todo)}, failures {len(failures)}" +
          (f", last: {failures[-1][:200]}" if failures else ""))


def latency(args):
    """Wall clock of single hook processes, process start included."""
    rows = eval_rows(args.out, "test")[: args.calls]
    script = os.path.join(PLUGIN, "hooks", "correction-log.py")
    secs = []
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, AGENT_FRICTION_LOG=os.path.join(tmp, "log.jsonl"), AGENT_FRICTION_DETECTOR="text")
        env.pop("AGENT_FRICTION_RESET", None)
        env.pop("CLAUDE_CODE_ENTRYPOINT", None)
        env.pop("AGENT_FRICTION_CORRECTIONS", None)
        for r in rows:
            if args.detector == "text":
                argv, payload = [sys.executable, script], {"prompt": r["text"], "session_id": "latency"}
            else:
                argv = [sys.executable, script, "--background", HOOK_NAME[args.detector]]
                payload = {"at": time.time(), "message": r["text"], "session_id": "latency", "cwd": tmp,
                           "transcript_path": None, "transcript_size": 0}
            start = time.time()
            subprocess.run(argv, input=json.dumps(payload), text=True, env=env, capture_output=True, timeout=120)
            secs.append(time.time() - start)
        errors = os.path.join(tmp, "errors.log")
        failed = len(open(errors).readlines()) if os.path.exists(errors) else 0
    out = {"detector": args.detector, "calls": len(secs), "failed": failed, "secs": [round(s, 4) for s in secs]}
    with open(os.path.join(args.out, f"latency-{args.detector}.json"), "w") as f:
        json.dump(out, f)
    print(args.detector, len(secs), "failed", failed, "median", round(statistics.median(secs), 3),
          "p95", round(p95(secs), 3))


def p95(values):
    ordered = sorted(values)
    return ordered[max(0, -(-95 * len(ordered) // 100) - 1)]


# name -> (needs, hit(results-for-one-message, text))
CHAINS = {
    "text": (("text",), lambda h, t: h["text"]),
    "jev": (("jev",), lambda h, t: h["jev"]),
    "haiku": (("haiku",), lambda h, t: h["haiku"]),
    "sonnet": (("sonnet",), lambda h, t: h["sonnet"]),
}
for _m in ("jev", "haiku", "sonnet"):
    CHAINS[f"text, then {_m} confirms"] = (("text", _m), lambda h, t, m=_m: h["text"] and h[m])
    CHAINS[f"text, plus {_m} on short misses"] = (
        ("text", _m), lambda h, t, m=_m: h["text"] or (len(t) < SHORT and h[m]))
    CHAINS[f"{_m} on short misses only"] = (
        ("text", _m), lambda h, t, m=_m: not h["text"] and len(t) < SHORT and h[m])
    CHAINS[f"text, plus {_m} on every miss"] = (("text", _m), lambda h, t, m=_m: h["text"] or h[m])
for _m in ("haiku", "sonnet"):
    CHAINS[f"jev, then {_m} confirms"] = (("jev", _m), lambda h, t, m=_m: h["jev"] and h[m])


def slow_called(name, text_hit, message):
    """Whether this chain sends this message to its slow detector."""
    if name.endswith("confirms"):
        return text_hit
    if "short misses" in name:
        return not text_hit and len(message) < SHORT
    if "every miss" in name:
        return not text_hit
    return name != "text"


def score(pairs):
    tp = sum(g and p for g, p in pairs)
    fp = sum(not g and p for g, p in pairs)
    fn = sum(g and not p for g, p in pairs)
    tn = len(pairs) - tp - fp - fn
    precision = tp / (tp + fp) if tp + fp else 0.0
    recall = tp / (tp + fn) if tp + fn else 0.0
    f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
    return {"precision": precision, "recall": recall, "f1": f1, "false_hits": fp, "misses": fn, "tp": tp, "tn": tn}


def report(args):
    gold = {g["id"]: g["label"] for g in read_jsonl(os.path.join(args.out, "gold.jsonl"))}
    rows = eval_rows(args.out, "test")
    scored = [r for r in rows if gold.get(r["id"], r["record"]) != "unsure"]
    res = {d: {x["id"]: x for x in read_jsonl(results_path(args.out, "test", d)) if not x.get("error")}
           for d in HOOK_NAME}
    lat = {}
    for d in HOOK_NAME:
        path = os.path.join(args.out, f"latency-{d}.json")
        if os.path.exists(path):
            with open(path) as f:
                lat[d] = json.load(f)["secs"]
    print(f"test messages {len(rows)}, scored {len(scored)}, cannot tell {len(rows) - len(scored)}\n")
    print("| detector | precision | recall | F1 | false hits | misses | F1 on record labels "
          "| median s | p95 s | slow calls per 1,000 | cost per 1,000 |")
    print("|---|---|---|---|---|---|---|---|---|---|---|")
    for name, (needs, rule) in CHAINS.items():
        have = [r for r in scored if all(r["id"] in res[n] for n in needs)]
        if not have:
            continue
        hits = {r["id"]: rule({n: res[n][r["id"]]["hit"] for n in needs}, r["text"]) for r in have}
        s = score([(gold.get(r["id"], r["record"]) == "yes", hits[r["id"]]) for r in have])
        on_record = score([(r["record"] == "yes", hits[r["id"]]) for r in have])
        first, slow = needs[0] if len(needs) > 1 else None, needs[-1]
        called = [slow != "text" and slow_called(name, bool(first) and res[first][r["id"]]["hit"], r["text"])
                  for r in have]
        share = sum(called) / len(have)
        times = []
        if slow in lat and (not first or first in lat):
            for i, c in enumerate(called):
                if slow == "text":
                    times.append(lat["text"][i % len(lat["text"])])
                    continue
                base = lat[first][i % len(lat[first])] if first else 0.0
                times.append(base + lat[slow][i % len(lat[slow])] if c else base)
        spend = cost(slow, res[slow], share)
        if first == "jev":
            spend = f"{cost('jev', res['jev'], 1)} + {spend}"
        note = "" if len(have) == len(scored) else f" ({len(have)} of {len(scored)})"
        times_md = f"{statistics.median(times):.3f} | {p95(times):.3f}" if times else "- | -"
        print(f"| {name}{note} | {s['precision']:.2f} | {s['recall']:.2f} | {s['f1']:.2f} | {s['false_hits']} "
              f"| {s['misses']} | {on_record['f1']:.2f} | {times_md} | {1000 * share:.0f} "
              f"| {spend} |")


def cost(detector, results, share):
    usage = [x["usage"] for x in results.values() if x.get("usage")]
    if detector == "text":
        return "0"
    if not usage:
        return "-"
    if detector == "jev":
        tokens = [sum(u.get(k, 0) for u in usage) / len(usage) * 1000 * share for k in ("input_tokens", "output_tokens")]
        return f"{tokens[0]:.0f} in + {tokens[1]:.0f} out tokens"
    return f"${sum(u.get('cost_usd') or 0 for u in usage) / len(usage) * 1000 * share:.2f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name, fn in (("build", build), ("show", show), ("run", run), ("latency", latency), ("report", report)):
        p = sub.add_parser(name)
        p.set_defaults(fn=fn)
        p.add_argument("--out", required=True)
        if name == "build":
            p.add_argument("--data", required=True)
            p.add_argument("--seed", type=int, default=20261222)
        if name == "show":
            p.add_argument("--split", default="test")
            p.add_argument("--from", dest="start", type=int, default=0)
            p.add_argument("--count", type=int, default=50)
            p.add_argument("--before", type=int, default=400)
            p.add_argument("--chars", type=int, default=600)
        if name == "run":
            p.add_argument("--split", required=True, choices=("dev", "test"))
            p.add_argument("--detector", required=True, choices=sorted(HOOK_NAME))
            p.add_argument("--question", choices=sorted(detectors.JEV_QUESTIONS))
            p.add_argument("--parallel", type=int, default=1, choices=range(1, 5))
        if name == "latency":
            p.add_argument("--detector", required=True, choices=sorted(HOOK_NAME))
            p.add_argument("--calls", type=int, default=40)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
