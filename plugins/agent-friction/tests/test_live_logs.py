"""Tests for extract.py reading the hooks' live logs. All content is invented."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def write(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for row in rows:
            f.write(json.dumps(row, separators=(",", ":")) + "\n")


class LiveLogs(unittest.TestCase):
    def test_logged_corrections_and_push_counts(self):
        with tempfile.TemporaryDirectory() as t:
            home, logs, out = (os.path.join(t, n) for n in ("home", "logs", "out"))
            transcript = os.path.join(home, ".claude", "projects", "-work-proj", "s-1.jsonl")
            write(transcript, [
                {"type": "user", "uuid": f"u{n}", "sessionId": "s-1", "timestamp": f"2026-03-0{n}T15:00:00Z",
                 "origin": {"kind": "human"}, "entrypoint": "cli", "message": {"role": "user", "content": text}}
                for n, text in ((2, "add a parser"), (3, "no, I asked for a printer"))])

            def correction(ts, message, session="s-1"):
                return {"ts_et": ts, "session_id": session, "cwd": "/work/proj", "message": message,
                        "previous_assistant": "Added a parser."}

            # one unmigrated file, one monthly file, one line outside the period
            write(os.path.join(logs, "corrections.jsonl"),
                  [correction("2026-03-03 10:00:00 EST", "no, I asked for a printer")])
            write(os.path.join(logs, "corrections-2026-03.jsonl"),
                  [correction("2026-03-04 10:00:00 EST", "that is wrong", "gone"),
                   correction("2026-04-01 10:00:00 EDT", "outside the period")])
            push = {"event": "push", "ts_et": "2026-03-02 10:00:00 EST", "session_id": "s-9"}
            done = {"event": "outcome", "ts_et": "2026-03-02 10:01:00 EST", "session_id": "s-9"}
            write(os.path.join(logs, "turn-ends-2026-03.jsonl"),
                  [push, {**done, "result": "work"}, push, {**done, "result": "work"},
                   push, {**done, "result": "question"}, push])

            r = subprocess.run(
                [sys.executable, os.path.join(ROOT, "extract.py"), "--start", "2026-03-01", "--end", "2026-03-08",
                 "--out", out],
                capture_output=True, text=True, timeout=60,
                env={"HOME": home, "PATH": os.environ["PATH"],
                     "AGENT_FRICTION_LOG": os.path.join(logs, "corrections.jsonl")})
            self.assertEqual(r.returncode, 0, r.stderr)
            period = os.path.join(out, "2026-03-01_2026-03-08")

            def read(name):
                with open(os.path.join(period, name)) as f:
                    return f.read()

            logged = [json.loads(l) for l in read("logged.jsonl").splitlines()]
            self.assertEqual([x["message"] for x in logged], ["no, I asked for a printer", "that is wrong"])
            self.assertTrue(logged[0]["record_id"])
            self.assertIsNone(logged[1]["record_id"])
            headers = [l for l in read("bundles/human-01.txt").splitlines() if l.startswith("=== ")]
            self.assertEqual(["logged=correction" in h for h in headers], [False, True])
            report = read("extract-report.md")
            self.assertIn("Logged corrections: 2 (1 matched to a record, 1 only in logged.jsonl)", report)
            self.assertIn("Turn-end pushes: 4; ended in work 2, in a second question 1, "
                          "interrupted or not yet known 1", report)


if __name__ == "__main__":
    unittest.main()
