"""Tests for the eval harness's sampling, split and scoring. Invented data only."""
import os
import random
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "eval"))
import detector_ab as ab  # noqa: E402


def rows(n):
    return [{"id": str(i), "period": "p%d" % (i % 4), "session": "s%d" % (i % 17),
             "text": "x" * (20 if i % 3 else 400), "record": "yes" if i % 4 == 0 else "no"} for i in range(n)]


class Harness(unittest.TestCase):
    def test_sample_is_exact_seeded_and_covers_every_stratum(self):
        a = ab.proportional(rows(200), 50, random.Random(1))
        b = ab.proportional(rows(200), 50, random.Random(1))
        self.assertEqual([r["id"] for r in a], [r["id"] for r in b])
        self.assertEqual(len({r["id"] for r in a}), 50)
        self.assertEqual({(r["period"], ab.bucket(r["text"])) for r in a},
                         {(r["period"], ab.bucket(r["text"])) for r in rows(200)})

    def test_split_keeps_a_session_on_one_side_and_balances(self):
        picked = rows(200)
        ab.split_by_session(picked, random.Random(1))
        sides = {}
        for r in picked:
            sides.setdefault(r["session"], set()).add(r["split"])
        self.assertTrue(all(len(s) == 1 for s in sides.values()))
        dev = sum(r["split"] == "dev" for r in picked)
        self.assertLess(abs(dev - 100), 20)

    def test_score(self):
        s = ab.score([(True, True), (True, False), (False, True), (False, False)])
        self.assertEqual((s["precision"], s["recall"], s["false_hits"], s["misses"]), (0.5, 0.5, 1, 1))

    def test_chains(self):
        hits = {"text": False, "jev": True}
        self.assertFalse(ab.CHAINS["text, then jev confirms"][1](hits, "short"))
        self.assertTrue(ab.CHAINS["text, plus jev on short misses"][1](hits, "short"))
        self.assertFalse(ab.CHAINS["text, plus jev on short misses"][1](hits, "x" * 400))


if __name__ == "__main__":
    unittest.main()
