"""Tests for the memory-note write check and the due-date sweep.

Every run uses a scratch HOME and CLAUDE_CONFIG_DIR; nothing reads the real ones.
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import date, timedelta

HOOKS = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "hooks")
CHECK = os.path.join(HOOKS, "memory-note-check.py")
SWEEP = os.path.join(HOOKS, "memory-due-sweep.py")


def note(meta_lines, body="Body text.", desc="d"):
    meta = "".join(f"  {k}: {v}\n" for k, v in meta_lines)
    return f'---\nname: n\ndescription: "{desc}"\nmetadata:\n  type: feedback\n{meta}---\n\n{body}\n'


GOOD_STANCE = note([("kind", "stance"), ("source", '"do it this way" (JT, 2026-12-01)')])


class Scratch(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = os.path.join(self.tmp.name, "home")
        self.cfg = os.path.join(self.home, ".claude")
        self.mem = os.path.join(self.cfg, "projects", "-proj", "memory")
        os.makedirs(self.mem)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "AGENT_FRICTION"))}
        self.env.update(HOME=self.home, CLAUDE_CONFIG_DIR=self.cfg)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name, text, folder=None):
        path = os.path.join(folder or self.mem, name)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
        return path


class CheckHook(Scratch):
    def run_hook(self, tool, **ti):
        payload = {"tool_name": tool, "cwd": self.tmp.name, "tool_input": ti}
        r = subprocess.run([sys.executable, CHECK], input=json.dumps(payload), capture_output=True,
                           text=True, env=self.env)
        self.assertEqual(r.returncode, 0, r.stderr)
        if not r.stdout.strip():
            return None
        out = json.loads(r.stdout)["hookSpecificOutput"]
        self.assertEqual(out["hookEventName"], "PreToolUse")
        self.assertEqual(out["permissionDecision"], "deny")
        return out["permissionDecisionReason"]

    def new(self, text, name="x.md"):
        return self.run_hook("Write", file_path=os.path.join(self.mem, name), content=text)

    def test_complete_stance_passes(self):
        self.assertIsNone(self.new(GOOD_STANCE))

    def test_missing_kind_refused_and_names_the_field(self):
        r = self.new(note([("source", '"x" (JT, 2026-12-01)')]))
        self.assertIn("kind:", r)
        self.assertNotIn("source:", r)

    def test_unknown_kind_refused(self):
        self.assertIn("kind:", self.new(note([("kind", "rule"), ("source", '"x" (JT, 2026-12-01)')])))

    def test_missing_source_refused(self):
        self.assertIn("source:", self.new(note([("kind", "stance")])))

    def test_bare_agent_source_refused_but_agent_with_basis_passes(self):
        self.assertIn("source:", self.new(note([("kind", "stance"), ("source", "agent")])))
        self.assertIsNone(self.new(note([("kind", "stance"), ("source", "agent: inferred from the 12-01 review")])))

    def test_fact_needs_checked_date(self):
        base = [("kind", "fact"), ("source", "agent: read the config")]
        self.assertIn("checked:", self.new(note(base)))
        self.assertIsNone(self.new(note(base + [("checked", "2026-12-20")])))

    def test_fact_recheck_after_must_be_a_date_when_present(self):
        meta = [("kind", "fact"), ("source", "agent: read the config"), ("checked", "2026-12-20")]
        self.assertIn("recheck_after", self.new(note(meta + [("recheck_after", "soon")])))
        self.assertIsNone(self.new(note(meta + [("recheck_after", "2027-01-19"), ("check", "run the status command")])))

    def test_temporary_needs_until_with_a_date(self):
        base = [("kind", "temporary"), ("source", '"paused" (JT, 2026-12-01)')]
        self.assertIn("until:", self.new(note(base)))
        self.assertIn("until:", self.new(note(base + [("until", "launch")])))
        self.assertIsNone(self.new(note(base + [("until", "launch; look again 2027-01-03")])))

    def test_agent_absolute_prohibition_needs_harm(self):
        meta = [("kind", "stance"), ("source", "agent: inferred from one correction")]
        body = "Never push to main."
        self.assertIn("harm:", self.new(note(meta, body=body)))
        self.assertIn("harm:", self.new(note(meta, body="Always ask first.")))
        self.assertIn("harm:", self.new(note(meta, body="This must not happen.")))
        self.assertIsNone(self.new(note(meta + [("harm", "an unreviewed change ships")], body=body)))

    def test_person_sourced_absolute_prohibition_passes(self):
        self.assertIsNone(self.new(note([("kind", "stance"), ("source", '"never push to main" (JT, 2026-12-01)')],
                                        body="Never push to main.")))

    def test_refusal_is_one_paragraph_with_the_three_questions(self):
        r = self.new(note([]))
        self.assertNotIn("\n", r)
        for phrase in ("stance", "whose word", "in a month", "how would someone check"):
            self.assertIn(phrase, r)

    def test_refusal_does_not_loop(self):
        # The fields the refusal asks for are exactly the fields that make it pass.
        r = self.new(note([("kind", "temporary")]))
        self.assertIn("source:", r)
        self.assertIn("until:", r)
        fixed = note([("kind", "temporary"), ("source", "agent: saw the freeze notice"), ("until", "2027-01-03")])
        self.assertIsNone(self.new(fixed))

    def test_memory_index_and_other_paths_are_ignored(self):
        self.assertIsNone(self.run_hook("Write", file_path=os.path.join(self.mem, "MEMORY.md"), content="- x"))
        self.assertIsNone(self.run_hook("Write", file_path=os.path.join(self.tmp.name, "notes", "x.md"), content="hi"))
        self.assertIsNone(self.run_hook("Write", file_path=os.path.join(self.cfg, "projects", "-proj", "x.md"), content="hi"))
        self.assertIsNone(self.run_hook("Bash", command="ls"))

    def test_edit_to_legacy_note_is_allowed(self):
        legacy = note([], body="Old body with a typo.")
        path = self.write("legacy.md", legacy)
        self.assertIsNone(self.run_hook("Edit", file_path=path, old_string="typo", new_string="fix"))

    def test_edit_cannot_remove_fields_from_a_good_note(self):
        path = self.write("good.md", GOOD_STANCE)
        r = self.run_hook("Edit", file_path=path, old_string="  kind: stance\n", new_string="")
        self.assertIn("kind:", r)

    def test_edit_that_adds_an_unmet_requirement_to_a_note_is_refused(self):
        path = self.write("good.md", GOOD_STANCE)
        r = self.run_hook("Edit", file_path=path, old_string="kind: stance", new_string="kind: temporary")
        self.assertIn("until:", r)

    def test_edit_that_partly_fixes_a_legacy_note_is_allowed(self):
        path = self.write("legacy.md", note([]))
        self.assertIsNone(self.run_hook("Edit", file_path=path, old_string="  type: feedback\n",
                                        new_string="  type: feedback\n  kind: stance\n"))

    def test_write_over_legacy_note_is_judged_the_same_way(self):
        self.write("legacy.md", note([]))
        self.assertIsNone(self.new(note([], body="rewritten"), name="legacy.md"))

    def test_edit_with_no_match_is_left_to_the_tool(self):
        path = self.write("good.md", GOOD_STANCE)
        self.assertIsNone(self.run_hook("Edit", file_path=path, old_string="zzz-not-there", new_string="y"))

    def test_switch_off(self):
        for value in ("off", "0", "false"):
            self.env["AGENT_FRICTION_MEMORY_CHECK"] = value
            self.assertIsNone(self.new(note([])), value)

    def test_garbage_stdin_fails_open(self):
        r = subprocess.run([sys.executable, CHECK], input="not json", capture_output=True, text=True, env=self.env)
        self.assertEqual((r.returncode, r.stdout), (0, ""))


class Sweep(Scratch):
    TODAY = date(2026, 12, 20)

    def sweep(self, *extra, stdin=None, cwd=None):
        args = [sys.executable, SWEEP, "--today", self.TODAY.isoformat(), *extra]
        r = subprocess.run(args, input=stdin if stdin is not None else "", capture_output=True, text=True,
                           env=self.env, cwd=cwd or self.tmp.name)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def fact(self, checked, **extra):
        meta = [("kind", "fact"), ("source", "agent: x"), ("checked", checked)] + list(extra.items())
        return note(meta, desc="a fact")

    def test_fact_past_default_thirty_days_is_due(self):
        self.write("old.md", self.fact("2026-11-01"))
        out = self.sweep("--dir", self.mem)
        self.assertIn("old.md (fact, due 2026-12-01)", out)
        self.assertIn("past their check date", out)

    def test_fact_inside_thirty_days_is_not_due(self):
        self.write("fresh.md", self.fact("2026-12-01"))
        self.assertEqual(self.sweep("--dir", self.mem), "")

    def test_explicit_recheck_after_overrides_default(self):
        self.write("a.md", self.fact("2026-11-01", recheck_after="2027-02-01"))
        self.write("b.md", self.fact("2026-12-19", recheck_after="2026-12-10"))
        out = self.sweep("--dir", self.mem)
        self.assertIn("b.md", out)
        self.assertNotIn("a.md", out)

    def test_temporary_due_by_until_date(self):
        self.write("t.md", note([("kind", "temporary"), ("source", "agent: x"),
                                 ("until", "launch; look again 2026-12-10")]))
        self.write("u.md", note([("kind", "temporary"), ("source", "agent: x"), ("until", "2027-01-03")]))
        out = self.sweep("--dir", self.mem)
        self.assertIn("t.md (temporary, due 2026-12-10)", out)
        self.assertNotIn("u.md", out)

    def test_stance_and_legacy_notes_are_never_due(self):
        self.write("s.md", GOOD_STANCE)
        self.write("l.md", note([]))
        self.assertEqual(self.sweep("--dir", self.mem), "")

    def test_empty_and_missing_folder_print_nothing(self):
        self.assertEqual(self.sweep("--dir", self.mem), "")
        self.assertEqual(self.sweep("--dir", os.path.join(self.tmp.name, "nope")), "")

    def test_memory_index_is_skipped(self):
        self.write("MEMORY.md", self.fact("2020-01-01"))
        self.assertEqual(self.sweep("--dir", self.mem), "")

    def test_malformed_frontmatter_is_skipped_not_fatal(self):
        self.write("nofm.md", "just text, no frontmatter\n")
        self.write("unclosed.md", "---\nname: x\nmetadata:\n  kind: fact\n")
        self.write("binary.md", "\x00\x01---\n")
        with open(os.path.join(self.mem, "bytes.md"), "wb") as fh:
            fh.write(b"---\nname: \xff\xfe\nmetadata:\n  kind: fact\n  checked: not-a-date\n---\n")
        self.write("old.md", self.fact("2026-10-01"))
        out = self.sweep("--dir", self.mem)
        self.assertEqual(out.count("\n- ") + out.startswith("- "), 1)
        self.assertIn("old.md", out)

    def test_oldest_first_and_capped_at_ten_lines(self):
        for i in range(15):
            self.write(f"n{i:02d}.md", self.fact((self.TODAY - timedelta(days=100 + i)).isoformat()))
        out = self.sweep("--dir", self.mem).splitlines()
        self.assertLessEqual(len(out), 10)
        self.assertIn("n14.md", out[1])  # checked longest ago, so due earliest
        self.assertRegex(out[-1], r"and \d+ more past due")

    def test_nine_due_all_shown_ten_lines(self):
        for i in range(9):
            self.write(f"n{i}.md", self.fact("2026-01-01"))
        out = self.sweep("--dir", self.mem).splitlines()
        self.assertEqual(len(out), 10)
        self.assertNotIn("more past due", out[-1])

    def test_finds_project_folder_from_hook_cwd_and_parents(self):
        proj = os.path.join(self.tmp.name, "work", "proj")
        os.makedirs(os.path.join(proj, "sub"))
        mem = os.path.join(self.cfg, "projects", proj.replace("/", "-").replace(".", "-").replace("_", "-"), "memory")
        os.makedirs(mem)
        self.write("old.md", self.fact("2026-10-01"), folder=mem)
        out = self.sweep(stdin=json.dumps({"cwd": os.path.join(proj, "sub")}))
        self.assertIn("old.md", out)

    def test_no_project_folder_prints_nothing(self):
        self.assertEqual(self.sweep(stdin=json.dumps({"cwd": self.tmp.name})), "")

    def test_garbage_stdin_never_fails(self):
        self.assertEqual(self.sweep(stdin="{{{"), "")

    def test_fast_for_200_notes(self):
        for i in range(200):
            self.write(f"n{i:03d}.md", self.fact("2026-10-01") + "filler line\n" * 50)
        t = time.perf_counter()
        out = self.sweep("--dir", self.mem)
        elapsed = time.perf_counter() - t
        self.assertIn("more past due", out)
        # Whole subprocess incl. interpreter start; the budget is 200 ms, the slack covers a loaded CI box.
        self.assertLess(elapsed, 0.6, f"{elapsed:.3f}s")


class HooksManifest(unittest.TestCase):
    def test_hooks_json_wires_both_scripts(self):
        path = os.path.join(os.path.dirname(HOOKS), "hooks", "hooks.json")
        with open(path) as fh:
            hooks = json.load(fh)["hooks"]
        pre = hooks["PreToolUse"][0]
        self.assertEqual(pre["matcher"], "Write|Edit")
        self.assertIn("memory-note-check.py", pre["hooks"][0]["command"])
        self.assertIn("memory-due-sweep.py", hooks["SessionStart"][0]["hooks"][0]["command"])
        for cmd in (pre["hooks"][0]["command"], hooks["SessionStart"][0]["hooks"][0]["command"]):
            self.assertIn("${CLAUDE_PLUGIN_ROOT}", cmd)
            self.assertTrue(cmd.endswith("|| true"))


if __name__ == "__main__":
    unittest.main()
