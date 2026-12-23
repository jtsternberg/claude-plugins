"""Tests for the Stop hook that shows the human's top open ask."""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest

HOOK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "hooks", "next-for-you.py")
SESSION = "11111111-2222-3333-4444-555555555555"


def stamp(hours_ago, fmt="%Y-%m-%d %H:%M %z"):
    return time.strftime(fmt, time.localtime(time.time() - hours_ago * 3600))


def section(slug, *fields, title="Ship it?"):
    return "\n\n".join([f"### {slug} — {title}", *fields]) + "\n\n"


class NextForYou(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name

    def ledger(self, open_="", decided="", name=SESSION):
        with open(os.path.join(self.dir, f"decisions-{name}.md"), "w", encoding="utf-8") as f:
            f.write(f"# Decisions in play — a release\n\nContext.\n\n## Open\n\n{open_}## Decided\n\n{decided}")

    def run_hook(self, stdin=None, **payload):
        if stdin is None:
            stdin = json.dumps({"session_id": SESSION, "hook_event_name": "Stop", **payload})
        env = {**os.environ, "HOME": self.dir, "MAESTRO_LEDGER_DIR": self.dir, "LC_ALL": "C"}
        p = subprocess.run([sys.executable, HOOK], input=stdin, capture_output=True, text=True,
                           encoding="utf-8", env=env, timeout=20)
        self.assertEqual((p.returncode, p.stderr), (0, ""))
        return p.stdout

    def message(self, **payload):
        out = json.loads(self.run_hook(**payload))
        self.assertEqual(list(out), ["systemMessage"])
        return out["systemMessage"]

    # What it shows

    def test_first_open_section_with_count_and_slug(self):
        self.ledger(section("act-approve-release", "**Next:** Approve the 2.0 release", "**Why it matters:** x")
                    + section("decide-exit-code", "**Next:** answer `one` (o) or `two` (t)"))
        self.assertEqual(self.message(), "Next for you (2): Approve the 2.0 release #act-approve-release")

    def test_wrapped_next_line_is_joined_and_stops_at_the_next_field(self):
        self.ledger(section("act-review", "**Next:** Review the\n  import change\n**Asked:** nonsense"))
        self.assertEqual(self.message(), "Next for you (1): Review the import change #act-review")

    def test_without_a_next_line_the_heading_stands_in(self):
        self.ledger(section("decide-exit-code", "**What happened:** x", title="Which exit code?")
                    + section("act-b", "**Next:** Do b"))
        self.assertEqual(self.message(), "Next for you (2): Which exit code? #decide-exit-code")

    def test_an_untitled_heading_falls_back_to_the_first_sentence(self):
        self.ledger("### decide-92\n[acme/app#92](https://example.com/92) drops the\nold importer. It is still open.\n\n")
        self.assertEqual(self.message(),
                         "Next for you (1): acme/app#92 (https://example.com/92) drops the old importer. #decide-92")

    def test_an_empty_section_names_the_file(self):
        self.ledger("### decide-92\n\n")
        self.assertEqual(self.message(),
                         f"Next for you (1): see {self.dir}/decisions-{SESSION}.md #decide-92")

    def test_markdown_links_become_plain_urls(self):
        self.ledger(section("act-a", "**Next:** Review [acme/app#92](https://example.com/92)"))
        self.assertEqual(self.message(), "Next for you (1): Review acme/app#92 (https://example.com/92) #act-a")

    def test_age_shows_only_once_the_ask_is_old(self):
        for hours, suffix in ((1, ""), (5, " (asked 5h ago)"), (75, " (asked 3d ago)"), (-5, "")):
            with self.subTest(hours=hours):
                self.ledger(section("act-a", f"**Asked:** {stamp(hours)}", "**Next:** Do a"))
                self.assertEqual(self.message(), "Next for you (1): Do a #act-a" + suffix)

    def test_asked_with_another_offset_or_none(self):
        utc = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 5 * 3600))
        for asked in (utc, stamp(5, "%Y-%m-%d %H:%M")):
            with self.subTest(asked=asked):
                self.ledger(section("act-a", "**Next:** Do a", f"**Asked:** {asked}"))
                self.assertEqual(self.message(), "Next for you (1): Do a #act-a (asked 5h ago)")

    def test_headings_inside_a_code_block_are_text(self):
        self.ledger(section("act-a", "```\n## Decided\n### act-fake — no\n```", "**Next:** Do a"))
        self.assertEqual(self.message(), "Next for you (1): Do a #act-a")

    def test_a_section_already_decided_is_not_shown(self):
        self.ledger(section("decide-a", "**Next:** Answer a") + section("decide-b", "**Next:** Answer b"),
                    decided="- 2026-01-02 — decide-a — Plugins: **both**; the rest moved to decide-b.\n")
        self.assertEqual(self.message(), "Next for you (1): Answer b #decide-b")

    def test_a_codex_payload(self):
        session = "01a2b3c4-1111-7222-8333-444444444444"
        self.ledger(section("act-a", "**Next:** Do a"), name=session)
        self.assertEqual(self.message(session_id=session, turn_id="t1", transcript_path="/x/rollout-2026.jsonl"),
                         "Next for you (1): Do a #act-a")

    # Which file

    def test_first_segment_file_is_the_fallback(self):
        self.ledger(section("act-old", "**Next:** Old"), name=SESSION.split("-")[0])
        self.assertEqual(self.message(), "Next for you (1): Old #act-old")
        self.ledger(section("act-new", "**Next:** New"))
        self.assertEqual(self.message(), "Next for you (1): New #act-new")

    def test_no_fallback_for_time_ordered_ids(self):
        """Codex ids are UUIDv7: sessions started within a minute share a first segment."""
        session = "01a2b3c4-1111-7222-8333-444444444444"
        self.ledger(section("act-a", "**Next:** Do a"), name="01a2b3c4")
        self.assertEqual(self.run_hook(session_id=session), "")
        self.ledger(section("act-b", "**Next:** Do b"), name=session)
        self.assertEqual(self.message(session_id=session), "Next for you (1): Do b #act-b")

    # Silence

    def test_no_ledger_for_this_session(self):
        self.ledger(section("act-a", "**Next:** Do a"), name="99999999-2222-3333-4444-555555555555")
        self.ledger(section("act-a", "**Next:** Do a"), name="2026-01-02-release")
        self.assertEqual(self.run_hook(), "")

    def test_nothing_open(self):
        for open_ in ("", "None.\n\n", "### None\n\n", "<none>\n\n"):
            with self.subTest(open_=open_):
                self.ledger(open_, decided="- 2026-01-02 — act-a — Release: **approved**.\n\n### act-z — stray\n")
                self.assertEqual(self.run_hook(), "")

    def test_bad_input(self):
        self.ledger(section("act-a", "**Next:** Do a"))
        for stdin in ("", "not json", "[]", "{}", '{"session_id": null}', '{"session_id": "../x"}'):
            with self.subTest(stdin=stdin):
                self.assertEqual(self.run_hook(stdin=stdin), "")

    def test_unreadable_ledger(self):
        os.mkdir(os.path.join(self.dir, f"decisions-{SESSION}.md"))
        self.assertEqual(self.run_hook(), "")

    def test_a_ledger_path_that_is_a_pipe_does_not_hang(self):
        os.mkfifo(os.path.join(self.dir, f"decisions-{SESSION}.md"))
        self.assertEqual(self.run_hook(), "")

    def test_stdin_that_never_closes_times_out(self):
        # Slow on purpose: it waits out the hook's shipped 3 s limit.
        p = subprocess.Popen([sys.executable, HOOK], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env={**os.environ, "MAESTRO_LEDGER_DIR": self.dir})
        self.addCleanup(p.stdin.close)
        self.assertEqual(p.wait(timeout=20), 0)
        self.assertEqual((p.stdout.read(), p.stderr.read()), (b"", b""))
        p.stdout.close()
        p.stderr.close()


if __name__ == "__main__":
    unittest.main()
