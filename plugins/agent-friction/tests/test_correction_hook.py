"""Tests for the correction-logging UserPromptSubmit hook. All messages are invented.

Every run uses a scratch HOME and a PATH holding only stub `decide` / `claude`.
"""
import glob
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(ROOT, "hooks", "correction-log.py")
sys.path.insert(0, os.path.join(ROOT, "hooks"))
import detectors  # noqa: E402

HIT = "No, that's not what I asked for. You deleted the file instead of renaming it."
MISS = "Can you add a test for the date parser?"


class TextDetector(unittest.TestCase):
    def test_corrections_hit(self):
        for msg in (HIT, "why did you stop? keep going", "I told you to leave the config alone",
                    "you didn't run the tests I asked for", "that's wrong, the port is 8081"):
            self.assertTrue(detectors.text(msg).hit, msg)

    def test_requests_answers_and_approval_miss(self):
        for msg in (MISS, "yes, go ahead", "looks great, ship it", "option B", "thanks!",
                    "What does this function return?", "Stop the dev server and start it on port 3000"):
            self.assertFalse(detectors.text(msg).hit, msg)


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = self.tmp.name
        self.bin = os.path.join(t, "bin")
        os.makedirs(self.bin)
        self.log = os.path.join(t, "data", "corrections.jsonl")
        self.errlog = os.path.join(t, "data", "errors.log")
        self.transcript = os.path.join(t, "session.jsonl")
        with open(self.transcript, "w") as f:
            for o in (
                {"type": "user", "message": {"role": "user", "content": "rename the file"}},
                {"type": "assistant", "message": {"role": "assistant", "content": [
                    {"type": "text", "text": "x" * 700 + " I removed the file."}]}},
                {"type": "user", "message": {"role": "user", "content": [
                    {"type": "tool_result", "content": "ok"}]}},
                {"type": "assistant", "message": {"role": "assistant", "content": [
                    {"type": "text", "text": "Done."}]}},
            ):
                f.write(json.dumps(o, separators=(",", ":")) + "\n")
        self.env = {"HOME": os.path.join(t, "home"), "PATH": self.bin, "AGENT_FRICTION_LOG": self.log,
                    "AGENT_FRICTION_DETECTOR": "text"}

    def tearDown(self):
        self.tmp.cleanup()

    def stub(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w") as f:
            f.write(f"#!{sys.executable}\n{body}\n")
        os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)

    def run_hook(self, prompt, raw=None, **extra):
        payload = {"hook_event_name": "UserPromptSubmit", "prompt": prompt, "session_id": "s-1",
                   "transcript_path": self.transcript, "cwd": "/work/proj", **extra}
        r = subprocess.run([sys.executable, HOOK], input=raw if raw is not None else json.dumps(payload),
                           capture_output=True, text=True, env=self.env, timeout=20)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stderr, "")
        return r.stdout

    def logs(self):
        return glob.glob(os.path.join(os.path.dirname(self.log), "corrections-*.jsonl"))

    def lines(self, wait=False):
        deadline = time.time() + (10 if wait else 0)
        while wait and not self.logs() and time.time() < deadline:
            time.sleep(0.02)
        out = []
        for path in sorted(self.logs()):
            with open(path) as f:
                out += [json.loads(l) for l in f]
        return out


class HumanFilter(Scratch):
    def test_machine_prompts_are_ignored(self):
        for prompt in (
            "", "   ", "/clear", "/agent-friction:off-track",
            "<task-notification><task-id>a</task-id>that's wrong, you didn't finish</task-notification>",
            "<system-reminder>that's wrong</system-reminder>",
            "Stop hook feedback:\nyou didn't run the tests",
            "Another Claude session sent a message: that's wrong",
            "[CALL_ID: abc] [FOLLOW_UP] that's wrong",
            "<agent-message from=\"x\">that's wrong</agent-message>",
            "[Request interrupted by user]",
            "that's wrong " + "x" * 4100,
        ):
            self.assertEqual(self.run_hook(prompt), "")
            self.assertEqual(self.lines(), [], prompt[:60])

    def test_headless_session_is_ignored(self):
        self.env["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
        self.run_hook(HIT)
        self.assertEqual(self.lines(), [])

    def test_codex_payload_is_ignored(self):
        self.run_hook(HIT, turn_id="t1")
        self.assertEqual(self.lines(), [])


class LogLine(Scratch):
    def test_shape(self):
        self.assertEqual(self.run_hook(HIT), "")
        [line] = self.lines()
        self.assertEqual(set(line), {"ts_et", "session_id", "cwd", "message", "detector", "score",
                                     "verdict", "previous_assistant", "hook_version"})
        self.assertRegex(line["ts_et"], r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d E[SD]?T$")
        self.assertEqual((line["session_id"], line["cwd"], line["message"], line["detector"]),
                         ("s-1", "/work/proj", HIT, "text"))
        self.assertEqual(len(line["previous_assistant"]), 600)
        self.assertTrue(line["previous_assistant"].endswith("I removed the file.\n\nDone."))
        with open(os.path.join(ROOT, ".claude-plugin", "plugin.json")) as f:
            self.assertEqual(line["hook_version"], json.load(f)["version"])

    def test_miss_writes_nothing(self):
        self.run_hook(MISS)
        self.assertEqual(self.lines(), [])

    def test_default_log_location_follows_xdg(self):
        del self.env["AGENT_FRICTION_LOG"]
        self.env["XDG_DATA_HOME"] = os.path.join(self.tmp.name, "xdg")
        self.run_hook(HIT)
        self.assertEqual(len(glob.glob(os.path.join(self.env["XDG_DATA_HOME"], "agent-friction", "corrections-????-??.jsonl"))), 1)

    def test_secret_is_scrubbed(self):
        self.run_hook(HIT + " password=hunter2hunter2")
        self.assertNotIn("hunter2", self.lines()[0]["message"])

    def test_kill_switch(self):
        self.env["AGENT_FRICTION_CORRECTIONS"] = "off"
        self.run_hook(HIT)
        self.assertEqual(self.lines(), [])


class ResetSwitch(Scratch):
    def test_off_by_default(self):
        self.assertEqual(self.run_hook(HIT), "")

    def test_on_adds_one_context_line_on_a_hit_only(self):
        self.env["AGENT_FRICTION_RESET"] = "1"
        out = json.loads(self.run_hook(HIT))["hookSpecificOutput"]
        self.assertEqual(out["hookEventName"], "UserPromptSubmit")
        self.assertIn("off-track", out["additionalContext"])
        self.assertNotIn("\n", out["additionalContext"])
        self.assertEqual(self.run_hook(MISS), "")


class SlowDetectors(Scratch):
    def jev_stub(self, noul, sleep=0):
        self.stub("decide", f"import json,time,sys\ntime.sleep({sleep})\n"
                  f"print(json.dumps({{'answers':{{'ask':{{'type':'noul','noul':{noul}}}}}}}))")

    def test_jev_runs_detached(self):
        self.env["AGENT_FRICTION_DETECTOR"] = "jev"
        self.jev_stub(0.99, sleep=3)
        start = time.time()
        self.run_hook(MISS)
        self.assertLess(time.time() - start, 2.5)
        [line] = self.lines(wait=True)
        self.assertEqual((line["detector"], line["score"]), ("jev", 0.99))

    def test_missing_cli_falls_back_to_text(self):
        self.env["AGENT_FRICTION_DETECTOR"] = "jev"
        self.run_hook(HIT)
        [line] = self.lines(wait=True)
        self.assertEqual(line["detector"], "text")

    def test_broken_detector_fails_open_and_records_the_error(self):
        self.env["AGENT_FRICTION_DETECTOR"] = "jev"
        self.stub("decide", "import sys\nprint('not json')")
        self.assertEqual(self.run_hook(HIT), "")
        [line] = self.lines(wait=True)
        self.assertEqual(line["detector"], "text")
        with open(self.errlog) as f:
            self.assertIn("jev", f.read())

    def test_secret_is_never_sent(self):
        self.env["AGENT_FRICTION_DETECTOR"] = "jev"
        sent = os.path.join(self.tmp.name, "sent")
        self.stub("decide", f"open({sent!r},'w').write('x')")
        self.run_hook(HIT + " https://hooks.slack.com/services/T000/B000/abcdef")
        self.assertEqual(self.lines(wait=True)[0]["detector"], "text")
        self.assertFalse(os.path.exists(sent))

    def test_model_verdict(self):
        self.env["AGENT_FRICTION_DETECTOR"] = "model"
        self.stub("claude", "import json\nprint(json.dumps({'result':'yes'}))")
        self.run_hook(MISS)
        self.assertEqual(self.lines(wait=True)[0]["detector"], "model:sonnet")

    def test_default_is_text_and_starts_no_model_call(self):
        del self.env["AGENT_FRICTION_DETECTOR"]
        called = os.path.join(self.tmp.name, "called")
        for name in ("claude", "decide"):
            self.stub(name, f"open({called!r},'w').write('x')")
        self.run_hook(HIT)
        self.assertEqual(self.lines()[0]["detector"], "text")
        self.assertFalse(os.path.exists(called))

    def test_garbage_stdin_fails_open(self):
        self.assertEqual(self.run_hook("", raw="{not json"), "")


if __name__ == "__main__":
    unittest.main()
