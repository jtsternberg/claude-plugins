"""Tests for the turn-end push (Stop hook). All messages are invented.

Every run uses a scratch HOME and log folder.
"""
import glob
import json
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOOK = os.path.join(ROOT, "hooks", "turn-end.py")
sys.path.insert(0, os.path.join(ROOT, "hooks"))
import endings  # noqa: E402

QUESTION = "I wrote the parser. Should I also convert the old fixtures?"
REPORT = "Added the parser and its tests. 12 passed, 0 failed."


class Detector(unittest.TestCase):
    def assert_kind(self, kind, *messages):
        for msg in messages:
            self.assertEqual(endings.ending(msg), kind, msg)

    def test_questions(self):
        self.assert_kind("question", QUESTION,
                         "Is the filename `notes.txt` fine?",
                         "Which layout should it be: flat or nested?\n\nNothing is written yet.",
                         "Two layouts would work.\n\n**Which one do you prefer?**",
                         "Should the cache live in memory or on disk? I recommend memory.",
                         "Is `out.csv` a good name? I suggest keeping it. It takes a minute.")
        self.assert_kind("waiting", 'I suggest the second name. Reply with "go" when you are ready.',
                         "Nothing is written yet. Reply with the name and I will create it.",
                         'Is `out.csv` a good name? I suggest keeping it. Reply "yes" or send a different one.')

    def test_menus(self):
        self.assert_kind("menu",
                         "Here are the options:\n\n1. Rewrite the module\n2. Patch it\n3. Leave it",
                         "The import fails.\n\nA) pin the old version\nB) port to the new API",
                         "- **Option 1:** keep the table\n- **Option 2:** drop the column",
                         "Two ways in:\n\n- **A: `flat`**, simpler.\n- **B: `nested`**, tidier.\n\nReply A or B and I will write it.")

    def test_offers(self):
        self.assert_kind("offer",
                         "Done. Want me to open a pull request.",
                         "Shall I run the migration next.",
                         "The draft is in docs/. Let me know if you want changes.",
                         "If you'd like, I can also update the changelog.")

    def test_waiting(self):
        self.assert_kind("waiting",
                         "The deploy step needs a human.",
                         "I am waiting for your approval before touching the schema.",
                         "Blocked on you: the token has to be created in the dashboard.",
                         "Awaiting confirmation.",
                         "Flat or nested, A or B? I suggest flat.\n\nI haven't written anything, since you want to choose.",
                         "The branch is ready and I will merge it once you approve.",
                         "The export is ready.\n\nNext for you: check the totals and tell me if they match.",
                         "**Next:** choose a release date.")

    def test_plain_reports(self):
        self.assert_kind(None, "", REPORT,
                         REPORT + "\n\nSTATUS: WORK_COMPLETE call_id=abc123",
                         "Findings:\n\nA) the cache was stale\nB) the port was taken\n\nBoth are fixed.",
                         "What changed:\n\n1. Added the parser\n2. Added tests\n3. Updated the docs",
                         "The build is waiting for the lint job; I will check it when it finishes.",
                         "Nothing needs your input. The job finished.",
                         "All checks passed.\n\nNext for you: nothing.",
                         "Why did it fail? The port was taken.\n\nI moved it to 8081 and the suite passes.",
                         'The log printed "Continue anyway?" and the script answered it itself.',
                         "The old prompt read:\n\n> Should I delete it?\n\nThat prompt is gone now.",
                         "```\nwant me to?\n```\n\nThe snippet above is removed.")

    def test_status_line_does_not_hide_a_question(self):
        self.assert_kind("question", QUESTION + "\n\nSTATUS: BLOCKED call_id=abc123")


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = self.tmp.name
        self.data = os.path.join(t, "data")
        self.transcript = os.path.join(t, "session.jsonl")
        self.env = {"HOME": os.path.join(t, "home"), "PATH": os.environ["PATH"],
                    "AGENT_FRICTION_LOG": os.path.join(self.data, "corrections.jsonl"),
                    "AGENT_FRICTION_UNATTENDED": "1"}
        self.n = 0
        open(self.transcript, "w").close()

    def tearDown(self):
        self.tmp.cleanup()

    def record(self, kind, content, **extra):
        self.n += 1
        o = {"type": kind, "uuid": f"u{self.n}", "message": {"role": kind, "content": content}, **extra}
        with open(self.transcript, "a") as f:
            f.write(json.dumps(o, separators=(",", ":")) + "\n")

    def prompt(self, text="build the parser", **extra):
        self.record("user", text, **extra)

    def say(self, text):
        self.record("assistant", [{"type": "text", "text": text}])

    def tool(self):
        self.record("assistant", [{"type": "tool_use", "id": "t", "name": "Bash", "input": {}}])
        self.record("user", [{"type": "tool_result", "content": "ok"}])

    def stop(self, active=False, session="s-1", raw=None, **extra):
        payload = {"hook_event_name": "Stop", "session_id": session, "cwd": "/work/proj",
                   "transcript_path": self.transcript, "stop_hook_active": active, **extra}
        r = subprocess.run([sys.executable, HOOK], input=raw if raw is not None else json.dumps(payload),
                           capture_output=True, text=True, env=self.env, timeout=20)
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        return json.loads(r.stdout) if r.stdout else None

    def turn(self, text, **kw):
        self.prompt()
        self.say(text)
        return self.stop(**kw)

    def log(self):
        out = []
        for path in sorted(glob.glob(os.path.join(self.data, "turn-ends-*.jsonl"))):
            with open(path) as f:
                out += [json.loads(l) for l in f]
        return out


class Who(Scratch):
    def assert_untouched(self):
        self.assertIsNone(self.turn(QUESTION))
        self.assertFalse(os.path.exists(self.data))

    def test_attended_session_is_untouched(self):
        del self.env["AGENT_FRICTION_UNATTENDED"]
        self.assert_untouched()

    def test_off_switch(self):
        self.env["AGENT_FRICTION_TURN_END"] = "off"
        self.assert_untouched()

    def test_codex_payload_is_ignored(self):
        self.assertIsNone(self.turn(QUESTION, turn_id="t1"))

    def callee_turn(self, prompt, reply=QUESTION):
        del self.env["AGENT_FRICTION_UNATTENDED"]
        self.prompt(prompt, origin={"kind": "human"})
        self.say(reply)
        return self.stop()

    def test_hotline_callee_by_slash_command(self):
        out = self.callee_turn("<command-message>hotline:ringing</command-message>\n"
                               "<command-name>/hotline:ringing</command-name>\n"
                               "<command-args>[CALL_ID: abc] do it</command-args>")
        self.assertEqual(out["decision"], "block")
        self.assertIn("STATUS", out["reason"])

    def test_hotline_callee_by_headless_follow_up(self):
        self.assertEqual(self.callee_turn("[CALL_ID: def]\nnow the docs")["decision"], "block")

    def test_callee_stays_a_callee_across_machine_messages(self):
        del self.env["AGENT_FRICTION_UNATTENDED"]
        self.prompt("/hotline:hotline-ringing [CALL_ID: abc] do it")
        self.prompt("<task-notification>done</task-notification>", origin={"kind": "task-notification"})
        self.prompt("Base directory for this skill: /x", isMeta=True)
        self.say(QUESTION)
        self.assertEqual(self.stop()["decision"], "block")

    def test_person_who_takes_over_a_callee_is_attended(self):
        del self.env["AGENT_FRICTION_UNATTENDED"]
        self.prompt("/hotline:hotline-ringing [CALL_ID: abc] do it")
        self.say(REPORT)
        self.prompt("and the docs?", origin={"kind": "human"})
        self.say(QUESTION)
        self.assertIsNone(self.stop())

    def test_reply_already_handed_back_to_the_caller_is_not_pushed(self):
        reply = QUESTION + "\n\nSTATUS: AWAITING_REVIEW call_id=abc"
        self.assertIsNone(self.callee_turn("[CALL_ID: abc]\ndo it", reply))
        self.assertEqual(self.log(), [])


class Push(Scratch):
    def test_push_and_its_log_line(self):
        out = self.turn("x" * 700 + " " + QUESTION)
        self.assertEqual(out["decision"], "block")
        self.assertIn("reversible", out["reason"])
        self.assertIn("If you were told to check before this step", out["reason"])
        self.assertNotIn("That includes", out["reason"])
        self.assertNotIn("STATUS", out["reason"])
        [line] = self.log()
        self.assertEqual(set(line), {"event", "ts_et", "session_id", "cwd", "message", "ending", "hook_version"})
        self.assertEqual((line["event"], line["session_id"], line["cwd"], line["ending"]),
                         ("push", "s-1", "/work/proj", "question"))
        self.assertRegex(line["ts_et"], r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d E[SD]?T$")
        self.assertEqual(len(line["message"]), 600)
        self.assertTrue(line["message"].endswith(QUESTION))

    def test_report_is_not_pushed(self):
        self.assertIsNone(self.turn(REPORT))
        self.assertEqual(self.log(), [])

    def test_outcome_work(self):
        self.turn(QUESTION)
        self.prompt("Stop hook feedback:\nBefore you stop", isMeta=True)
        self.tool()
        self.say("I converted them. Undo with git revert.")
        self.assertIsNone(self.stop(active=True))
        line = self.log()[-1]
        self.assertEqual((line["event"], line["result"], line["tool_calls"]), ("outcome", "work", 1))

    def test_outcome_second_question_is_not_pushed_again(self):
        self.turn(QUESTION)
        self.say("This one deletes data. Should I?")
        self.assertIsNone(self.stop(active=True))
        self.assertIsNone(self.stop())  # even without the flag
        self.assertEqual([l["event"] for l in self.log()], ["push", "outcome"])
        self.assertEqual(self.log()[-1]["result"], "question")

    def test_stop_hook_active_alone_lets_the_stop_through(self):
        self.assertIsNone(self.turn(QUESTION, active=True))

    def test_interrupted_push_gets_its_own_outcome(self):
        self.turn(QUESTION)
        self.assertEqual(self.turn(QUESTION)["decision"], "block")
        self.assertEqual([l.get("result") for l in self.log()], [None, "interrupted", None])

    def test_cap_per_session(self):
        pushed = 0
        for _ in range(8):
            pushed += self.turn(QUESTION) is not None
            self.stop(active=True)
        self.assertEqual(pushed, 5)
        self.assertEqual(self.turn(QUESTION, session="s-2")["decision"], "block")

    def test_payload_message_wins_over_a_lagging_transcript(self):
        self.prompt()
        self.assertEqual(self.stop(last_assistant_message=QUESTION)["decision"], "block")

    def test_secret_is_scrubbed(self):
        self.turn("password=hunter2hunter2 Should I rotate it?")
        self.assertNotIn("hunter2", self.log()[0]["message"])


class FailsOpen(Scratch):
    def errors(self):
        with open(os.path.join(self.data, "errors.log")) as f:
            return f.read()

    def test_garbage_stdin(self):
        self.assertIsNone(self.stop(raw="{not json"))
        self.assertIn("turn-end", self.errors())

    def test_missing_transcript(self):
        os.remove(self.transcript)
        self.assertIsNone(self.stop())

    def test_unwritable_state_means_no_push(self):
        os.makedirs(self.data)
        open(os.path.join(self.data, "turn-end-state"), "w").close()  # a file where the folder goes
        self.assertIsNone(self.turn(QUESTION))
        self.assertIn("turn-end", self.errors())


if __name__ == "__main__":
    unittest.main()
