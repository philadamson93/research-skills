"""Tests for the work dashboard's judgement rules. Stdlib only:

    python3 -m unittest discover -s scripts/dashboard/tests -v
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
import build_dashboard as b  # noqa: E402
import pages  # noqa: E402


def host(name, procs=(), stale=False):
    return {"host": name, "stale": stale, "machine": {"jobs": [], "procs": list(procs)}}


class StatusLine(unittest.TestCase):
    def parse(self, text):
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
            f.write(text)
        try:
            return b.readback_status(Path(f.name))
        finally:
            os.unlink(f.name)

    def test_documented_forms(self):
        self.assertEqual(self.parse("Reference: x\nProgram: y\n\nStatus: running — scoring 3 of 9\n")[0], "running")
        self.assertEqual(self.parse("Status: waiting on Phil — go for the $9 run\n"), ("waiting on phil", "go for the $9 run"))
        self.assertEqual(self.parse("**Status:** done - 862 answers, 0 failed\n")[0], "done")
        self.assertEqual(self.parse("Status: FAILED: out of memory\n")[0], "failed")

    def test_absent_or_too_late_is_none(self):
        self.assertIsNone(self.parse("# Readback\nNo status line here.\n")[0])
        self.assertIsNone(self.parse("\n" * 20 + "Status: done — late\n")[0])   # only the top 15 lines count
        self.assertIsNone(self.parse("Status: finished — not a documented word\n")[0])


class RunStates(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.plan = Path(self.tmp.name) / "planning"
        (self.plan / "x").mkdir(parents=True)
        self.rb = self.plan / "x" / "rb.md"

    def tearDown(self):
        self.tmp.cleanup()

    def state(self, status_line, age_h=0.0, job="train.py", hosts=None, readback="planning/x/rb.md"):
        self.rb.write_text(status_line + "\n")
        t = time.time() - age_h * 3600
        os.utime(self.rb, (t, t))
        run = {"label": "r", "machine": "box", "readback": readback, "job": job, "quiet_h": 6}
        return b.run_status(run, self.plan, time.time(), hosts if hosts is not None else {"box": host("box", ["python3 train.py --x"])})["state"]

    def test_running_recent(self):
        self.assertEqual(self.state("Status: running — x"), "running")

    def test_quiet_but_job_alive_is_not_an_alarm(self):
        self.assertEqual(self.state("Status: running — x", age_h=9), "running, job alive")

    def test_quiet_and_job_gone_is_possibly_died(self):
        self.assertEqual(self.state("Status: running — x", age_h=9, hosts={"box": host("box", ["python3 other.py"])}), "possibly died")

    def test_quiet_with_no_job_name_cannot_check(self):
        self.assertEqual(self.state("Status: running — x", age_h=9, job=""), "quiet, can't check the job")

    def test_quiet_on_machine_not_reporting_cannot_check(self):
        self.assertEqual(self.state("Status: running — x", age_h=9, hosts={}), "quiet, can't check the job")
        self.assertEqual(self.state("Status: running — x", age_h=9, hosts={"box": host("box", ["train.py"], stale=True)}), "quiet, can't check the job")

    def test_other_states(self):
        self.assertEqual(self.state("Status: waiting on Phil — go?"), "waiting on Phil")
        self.assertEqual(self.state("Status: done — ok", age_h=99), "done")
        self.assertEqual(self.state("Status: failed — oom"), "failed")
        self.assertEqual(self.state("no line"), "status unknown")

    def test_readback_paths(self):
        self.assertEqual(self.state("Status: done — x", readback="docs/session/rb.md"), "readback not on the mount")
        self.assertEqual(self.state("Status: done — x", readback="planning/x/missing.md"), "no readback yet")


class Attach(unittest.TestCase):
    items = [{"id": "alpha", "match": ["alpha-run"]}, {"id": "beta", "match": ["beta", "alpha-run-extra"]},
             {"id": "tie1", "match": ["shared-key"]}, {"id": "tie2", "match": ["shared-key"]}]
    ids = {i["id"] for i in items}

    def at(self, **s):
        return b.attach(s, self.items, self.ids, Path("/nonexistent"))

    def test_named_item_wins(self):
        self.assertEqual(self.at(name="alpha-run", parsed={"item": "beta"}), "beta")

    def test_most_specific_match(self):
        self.assertEqual(self.at(name="alpha-run-extra session"), "beta")
        self.assertEqual(self.at(name="alpha-run session"), "alpha")

    def test_ask_beats_folder(self):
        self.assertEqual(self.at(name="x", intent="about beta work", cwd="/home/u/code/alpha-run-worktree"), "beta")
        self.assertEqual(self.at(name="x", intent="nothing", cwd="/home/u/code/alpha-run-worktree"), "alpha")

    def test_tie_is_unattached(self):
        self.assertIsNone(self.at(name="shared-key work"))

    def test_no_match(self):
        self.assertIsNone(self.at(name="something else"))

    def test_handoff_item_line(self):
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
            f.write("Item:      alpha   Cell: x\nMachine: box\n")
        try:
            self.assertEqual(self.at(name="unrelated", intent=f.name + " please run"), "alpha")
        finally:
            os.unlink(f.name)


class HandoffItemLine(unittest.TestCase):
    """Real item ids have hyphens; round 2 found the hand-off pattern stopped at the first one."""
    items = [{"id": "agent-over-time", "match": []}, {"id": "clip-native", "match": []}, {"id": "stage-i-iii-vs-iv", "match": []}]
    ids = {i["id"] for i in items}

    def via_handoff(self, line):
        with tempfile.NamedTemporaryFile("w", suffix=".md", delete=False) as f:
            f.write(line + "\nMachine: box\n")
        try:
            return b.attach({"name": "x", "intent": f.name}, self.items, self.ids, Path("/nonexistent"))
        finally:
            os.unlink(f.name)

    def test_hyphenated_forms(self):
        self.assertEqual(self.via_handoff("Item:      agent-over-time   Cell: row · col"), "agent-over-time")
        self.assertEqual(self.via_handoff("Item: planning/dashboard/items/clip-native.json"), "clip-native")
        self.assertEqual(self.via_handoff("**Item:** stage-i-iii-vs-iv"), "stage-i-iii-vs-iv")


class PhilActions(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def item(self, **kw):
        it = {"id": "q", "title": "T", "why": "W", "answer": "A", **kw}
        f = self.d / "q.json"
        f.write_text(json.dumps(it))
        return it, {"q": f}

    def acts(self, approve=None, accept=None):
        return {"approve": approve or {}, "accept_draft": accept or {}, "comments": {}, "needs": {}, "problems": {}}

    def test_approve_applies_only_to_wording_seen(self):
        it, files = self.item()
        b.apply_phil_actions([it], files, self.acts(approve={"q": {"at": "2026-11-19T09:00:00Z", "wording": {"title": "old", "why": "W", "answer": "A"}}}))
        self.assertNotIn("approved", it)
        b.apply_phil_actions([it], files, self.acts(approve={"q": {"at": "2026-11-19T09:00:00Z", "wording": {"title": "T", "why": "W", "answer": "A"}}}))
        self.assertEqual(it["approved"]["wording"], pages.wording_hash(it))
        self.assertIn("approved", json.loads(files["q"].read_text()))   # written to the item file

    def test_accept_refuses_a_draft_changed_after_phil_saw_it(self):
        # same day, later draft text: must not be applied (the round-1 review's reproduction)
        it, files = self.item(draft={"answer": "new text written at 15:00", "by": "s", "at": "2026-11-19"})
        b.apply_phil_actions([it], files, self.acts(accept={"q": {"at": "2026-11-19T09:00:00Z", "draft": {"answer": "text Phil saw at 09:00"}}}))
        self.assertEqual(it["answer"], "A")
        self.assertIn("draft", it)

    def test_accept_applies_the_draft_seen(self):
        it, files = self.item(draft={"answer": "B", "by": "s", "at": "2026-11-19"})
        b.apply_phil_actions([it], files, self.acts(accept={"q": {"at": "2026-11-19T09:00:00Z", "draft": {"answer": "B"}}}))
        self.assertEqual(it["answer"], "B")
        self.assertNotIn("draft", it)
        self.assertEqual(it["approved"]["wording"], pages.wording_hash(it))

    def test_edit_after_approval_is_detectable(self):
        it, files = self.item()
        it["approved"] = {"at": "2026-11-19", "wording": pages.wording_hash(it)}
        it["answer"] = "edited directly by a session"
        self.assertNotEqual(it["approved"]["wording"], pages.wording_hash(it))


class DailyCap(unittest.TestCase):
    def test_garbled_answer_counts_as_full_cap_and_blocks_retry(self):
        with tempfile.TemporaryDirectory() as t:
            dash = Path(t) / "dash"
            (dash / "items").mkdir(parents=True)
            for i in ("a", "b"):
                (dash / "items" / f"{i}.json").write_text(json.dumps({"id": i, "title": i}))
            fake = Path(t) / "bin"
            fake.mkdir()
            (fake / "claude").write_text("#!/bin/sh\necho not-json\n")
            (fake / "claude").chmod(0o755)
            env = {**os.environ, "PATH": f"{fake}:{os.environ['PATH']}"}
            r = subprocess.run([sys.executable, str(HERE / "daily_review.py"), "--dash", str(dash), "--cap", "5"],
                               capture_output=True, text=True, env=env)
            self.assertNotEqual(r.returncode, 0)
            led = json.loads((dash / "review-spend.json").read_text())
            day = next(iter(led.values()))
            self.assertGreaterEqual(day["usd"], 5)
            r2 = subprocess.run([sys.executable, str(HERE / "daily_review.py"), "--dash", str(dash), "--cap", "5", "--force"],
                                capture_output=True, text=True, env=env)
            self.assertIn("cap reached", r2.stdout)


if __name__ == "__main__":
    unittest.main()


class TestBuildEndToEnd(unittest.TestCase):
    """Whole builder on a tiny planning folder (added 12-02)."""

    def _build(self, items: list[dict]) -> dict:
        with tempfile.TemporaryDirectory() as d:
            plan = Path(d)
            (plan / "programs").mkdir()
            (plan / "programs" / "alpha.md").write_text("# Alpha widgets\n")
            (plan / "programs" / "beta.md").write_text("# Beta gadgets\n")
            (plan / "dashboard" / "items").mkdir(parents=True)
            (plan / "dashboard" / "hosts").mkdir()
            for it in items:
                (plan / "dashboard" / "items" / f"{it['id']}.json").write_text(json.dumps(it))
            stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            sess = {"id": "s1", "session_id": "s1", "host": "h1", "kind": "background", "name": "alpha widgets sprocket run",
                    "intent": "alpha widgets: run the sprocket check", "live": "busy", "job_state": "working",
                    "created_at": stamp, "updated_at": stamp, "events": []}
            (plan / "dashboard" / "hosts" / "h1.json").write_text(json.dumps({"host": "h1", "written_at": stamp, "sessions": [sess]}))
            out = plan / "out" / "index.html"
            r = subprocess.run([sys.executable, str(HERE / "build_dashboard.py"), "--planning", str(plan), "--out", str(out)],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr[-2000:])
            h = out.read_text()
            i = h.index("const D = ") + 10
            return json.loads(h[i:h.index(";\n", i)])

    def test_session_takes_its_items_program(self):
        # Name words point at program alpha; the matched item belongs to beta. The item wins.
        D = self._build([{"id": "sprocket", "kind": "question", "program": "beta", "title": "Sprocket?", "match": ["sprocket"]}])
        s = D["sessions"][0]
        self.assertEqual(s["item"], "sprocket")
        self.assertEqual(s["program"], "beta")
        by = {b["slug"]: b for b in D["briefs"]}
        self.assertIn("s1", by["beta"]["sessions"])
        self.assertNotIn("s1", by["alpha"]["sessions"])

    def test_approved_true_does_not_stop_the_build(self):
        D = self._build([{"id": "sprocket", "kind": "question", "program": "beta", "title": "Sprocket?", "approved": True}])
        self.assertEqual([i["id"] for i in D["items"]], ["sprocket"])

    def test_answered_question_decision_is_not_a_blank_open_one(self):
        # {"q","a","at"} is an answered question; a decision with no wording at all must say so, not show blank.
        D = self._build([{"id": "sprocket", "kind": "question", "program": "beta", "title": "Sprocket?",
                          "decisions": [{"q": "Which arm?", "a": "arm B", "at": "2026-11-25"}, {"id": "x", "kind": "decision"}]}])
        needs = D["items"][0]["needs_you"]
        self.assertEqual(len(needs), 1)
        self.assertIn("has no wording", needs[0][1])


class TestYoursLine(unittest.TestCase):
    """A close-out 'Yours' line that starts with 'none' is not a question for Phil (12-03)."""

    def _b(self, yours):
        return b.bucket({"live": "idle", "updated_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                         "parsed": {"close_yours": yours}}, time.time())

    def test_none_with_optional_note_is_finished(self):
        self.assertEqual(self._b("none (optional: force-push to drop the co-author line)"), "finished")
        self.assertEqual(self._b("Nothing; all done"), "finished")

    def test_real_ask_is_asked(self):
        self.assertEqual(self._b("Your verdict on the page"), "asked")
        self.assertEqual(self._b("Noting the cost, approve the run?"), "asked")


class SharedReadbackAsks(unittest.TestCase):
    """One 'waiting on Phil' readback shared by many runs is one ask, and finished runs don't re-raise it."""
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.plan = Path(self.tmp.name) / "planning"
        (self.plan / "x").mkdir(parents=True)
        (self.plan / "x" / "rb.md").write_text("Status: waiting on Phil — pick the text tower\n")

    def tearDown(self):
        self.tmp.cleanup()

    def run_(self, label, state=None):
        r = {"label": label, "machine": "box", "readback": "planning/x/rb.md"}
        if state:
            r["state"] = state
        return b.run_status(r, self.plan, time.time(), {})

    def test_own_finished_state_beats_shared_readback(self):
        self.assertEqual(self.run_("a", "done 4:29 PM PST 12-07 (findings 0.704)")["state"], "done")
        self.assertEqual(self.run_("b", "cancelled")["state"], "cancelled")
        self.assertEqual(self.run_("c", "failed")["state"], "failed")
        self.assertEqual(self.run_("d", "running (started 5:43 PM)")["state"], "waiting on Phil")
        self.assertEqual(self.run_("e")["state"], "waiting on Phil")

    def test_many_runs_one_readback_is_one_ask(self):
        it = {"id": "q", "runs_status": [self.run_("a"), self.run_("b"), self.run_("c", "done")]}
        b.derive(it, time.time())
        asks = [n for n in it["needs_you"] if n[0] == "run waiting on you"]
        self.assertEqual(len(asks), 1)
        self.assertIn("2 runs sharing one readback", asks[0][1])

    def test_decision_state_words(self):
        it = {"id": "q", "decisions": [{"q": "A", "state": "approved 12-06"}, {"q": "B", "state": "open, needs Phil's go"},
                                       {"q": "C", "state": "decided 12-07: yes"}]}
        b.derive(it, time.time())
        self.assertEqual([n[1] for n in it["needs_you"]], ["B"])


class GpuQueues(unittest.TestCase):
    def test_shows_waiting_and_running_entries_and_ones_that_ended_today(self):
        plan = Path(tempfile.mkdtemp())
        (plan / "gpuq" / "box").mkdir(parents=True)
        now = time.time()
        iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
        entries = [{"id": "a", "state": "running"}, {"id": "b", "state": "queued"},
                   {"id": "c", "state": "done", "ended_at": iso(now - 3600)},
                   {"id": "d", "state": "failed", "ended_at": iso(now - 3 * 86400)}]
        (plan / "gpuq" / "box" / "status.json").write_text(json.dumps(
            {"host": "box", "heartbeat": iso(now - 120), "gpus": {"0": 0}, "entries": entries}))
        (q,) = b.load_gpu_queues(plan, now)
        self.assertEqual([e["id"] for e in q["entries"]], ["a", "b", "c"])
        self.assertEqual((q["host"], q["heartbeat_age_min"]), ("box", 2))
        self.assertEqual(b.load_gpu_queues(Path(tempfile.mkdtemp()), now), [])
