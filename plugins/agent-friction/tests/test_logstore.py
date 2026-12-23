"""Tests for the monthly log files. All content is invented."""
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "hooks"))
import logstore  # noqa: E402

JAN_31_LATE_ET = 1769918400 - 3600  # 2026-02-01 03:00 UTC, still January in US Eastern


def line(month, n):
    return json.dumps({"ts_et": f"{month}-03 10:00:00 EST", "message": n}) + "\n"


class Monthly(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.old = os.path.join(self.dir, "corrections.jsonl")
        self.env = mock.patch.dict(os.environ, {"AGENT_FRICTION_LOG": self.old})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.tmp.cleanup()

    def read(self, name):
        with open(os.path.join(self.dir, name)) as f:
            return f.read()

    def write(self, path, text):
        with open(path, "w") as f:
            f.write(text)

    def test_month_is_us_eastern(self):
        self.assertEqual(logstore.monthly_path("corrections", JAN_31_LATE_ET),
                         os.path.join(self.dir, "corrections-2026-01.jsonl"))

    def test_old_file_moves_to_the_month_of_its_first_line(self):
        self.write(self.old, line("2026-11", "a") + line("2026-12", "b"))
        logstore.migrate()
        self.assertEqual(self.read("corrections-2026-11.jsonl"), line("2026-11", "a") + line("2026-12", "b"))
        self.assertEqual(os.listdir(self.dir), ["corrections-2026-11.jsonl"])

    def test_old_file_is_appended_when_the_month_exists(self):
        self.write(os.path.join(self.dir, "corrections-2026-11.jsonl"), line("2026-11", "new"))
        self.write(self.old, line("2026-11", "old"))
        logstore.migrate()
        self.assertEqual(self.read("corrections-2026-11.jsonl"), line("2026-11", "new") + line("2026-11", "old"))
        self.assertEqual(os.listdir(self.dir), ["corrections-2026-11.jsonl"])

    def test_custom_named_file_moves_too(self):
        custom = os.path.join(self.dir, "mine.jsonl")
        os.environ["AGENT_FRICTION_LOG"] = custom
        self.write(custom, line("2026-10", "a"))
        logstore.migrate()
        self.assertEqual(os.listdir(self.dir), ["corrections-2026-10.jsonl"])

    def test_monthly_name_in_the_setting_stays_put(self):
        monthly = os.path.join(self.dir, "corrections-2026-10.jsonl")
        os.environ["AGENT_FRICTION_LOG"] = monthly
        self.write(monthly, line("2026-10", "a"))
        logstore.migrate()
        self.assertEqual(self.read("corrections-2026-10.jsonl"), line("2026-10", "a"))


if __name__ == "__main__":
    unittest.main()
