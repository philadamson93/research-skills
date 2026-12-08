"""Tests for the GPU queue (spec planning/research-skills/gpu-experiment-queue.md). Stdlib only, CPU only:

    python3 -m unittest discover -s scripts/gpuq/tests -v

Real scheduler ticks against a fake GPU reader (GPUQ_FAKE_GPUS), a temporary git remote and short shell jobs.
"""
from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
import gpuq as g  # noqa: E402
import scheduler as sch  # noqa: E402

LINE = "phil-a100x4-80gb-02: QUEUE=x bash run.sh -> PASS — approved 2026-12-08"
SPEC = "# X\nStatus: {status}\n\n## Goal\nx\n## Expensive steps\n{line}\n## Landing\nmain\n"


def git(*args, cwd=None):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class QueueTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.gpu_file = self.tmp / "gpus.json"
        self.set_gpus({0: 0, 1: 0, 2: 0, 3: 0})
        self.env_before = dict(os.environ)
        os.environ.update(GPUQ_ROOT=str(self.tmp / "mount"), GPUQ_HOST="box", GPUQ_LOCAL=str(self.tmp / "local"),
                          GPUQ_FAKE_GPUS=str(self.gpu_file))
        self.spec = self.tmp / "spec.md"
        self.write_spec("Approved (2026-12-08)")
        self.s = sch.Scheduler()

    def tearDown(self):
        for e in self.s.entries.values():  # leave no stray jobs behind
            for a in e.get("attempts", []):
                if (a.get("job_pid") or 0) > 0:  # never killpg(0): that is this test's own group
                    try:
                        os.killpg(a["job_pid"], 9)
                    except OSError:
                        pass
        os.environ.clear()
        os.environ.update(self.env_before)

    # ---- helpers ----
    def set_gpus(self, gpus):
        self.gpu_file.write_text(json.dumps({str(k): v for k, v in gpus.items()}))

    def write_spec(self, status, line=LINE):
        self.spec.write_text(SPEC.format(status=status, line=line))

    def add(self, label, command="true", gpus="1", gpu_list=None, after=(), chat=None, retry=None, hold=False,
            repo=None, branch=None, owner="sess-a"):
        argv = ["add", "--label", label, "--owner", owner, "--command", command]
        argv += ["--gpu-list", gpu_list] if gpu_list else ["--gpus", gpus]
        argv += ["--repo", repo, "--branch", branch] if repo else ["--cwd", str(self.tmp)]
        argv += ["--chat-approval", chat] if chat else ["--spec", str(self.spec), "--line", LINE]
        for a in after:
            argv += ["--after", a]
        if retry:
            argv += ["--retry-command", retry]
        if hold:
            argv.append("--hold")
        buf = io.StringIO()
        with redirect_stdout(buf):
            g.main(argv)
        return buf.getvalue().strip()

    def cli(self, *argv):
        with redirect_stdout(io.StringIO()):
            g.main(list(argv))

    def state(self, eid):
        return self.s.entries[eid]["state"]

    def run_until(self, done, timeout=20, check=None):
        end = time.time() + timeout
        while time.time() < end:
            self.s.tick()
            if check:
                check()
            if done():
                return
            time.sleep(0.1)
        self.fail("timed out; states: " + json.dumps({k: (e["state"], e.get("reason")) for k, e in self.s.entries.items()}))

    def settled(self):
        return all(e["state"] in g.ENDED + ("held", "blocked") for e in self.s.entries.values())

    def events(self):
        return [json.loads(l) for l in (self.s.q / "events.jsonl").read_text().splitlines()]

    def no_shared_gpus(self, outside=()):
        held = [i for e in self.s.entries.values() if e["state"] in g.LIVE for i in e["gpus_held"]]
        self.assertEqual(len(held), len(set(held)), f"two entries share a GPU: {held}")
        self.assertFalse(set(held) & set(outside), "launched onto a GPU busy outside the queue")


class Sharing(QueueTest):
    def test_no_two_entries_hold_one_gpu_and_outside_busy_gpus_are_left_alone(self):
        self.set_gpus({0: 0, 1: 30000, 2: 30000, 3: 0})  # GPUs 1, 2 busy outside the queue
        buf = io.StringIO()
        with redirect_stdout(buf):  # a reservation on an exact list
            g.main(["reserve", "--label", "reserve3", "--owner", "sess-a", "--gpu-list", "3", "--spec", str(self.spec), "--line", LINE])
        r = buf.getvalue().strip()
        ids = [self.add(f"pair{i}", "sleep 0.4", gpus="2") for i in range(2)] + \
              [self.add(f"one{i}", "sleep 0.3", gpus="1") for i in range(2)] + \
              [self.add("list0", "sleep 0.3", gpus=None, gpu_list="0")]  # an exact list
        self.run_until(lambda: all(self.state(i) == "done" for i in ids[2:]), check=lambda: self.no_shared_gpus({1, 2}))
        for i in ids:  # only GPU 0 is free: 3 is reserved, 1 and 2 are busy outside the queue
            for a in self.s.entries[i]["attempts"]:
                self.assertEqual(a["gpus"], [0])
        self.assertTrue(all(self.state(i) == "queued" for i in ids[:2]))  # never fit while 1 busy + 3 reserved
        self.set_gpus({0: 0, 1: 0, 2: 0, 3: 0})  # outside job ends
        self.run_until(lambda: all(self.state(i) == "done" for i in ids[:2]), check=lambda: self.no_shared_gpus())
        self.assertEqual(self.state(r), "reserved")
        self.cli("release", r, "--by", "sess-a")
        self.run_until(lambda: self.state(r) == "released")


class Approval(QueueTest):
    def test_unapproved_entries_never_start_and_start_once_approved(self):
        self.write_spec("Draft (2026-12-08), until Phil confirms; then Approved")
        draft = self.add("draft-spec")
        for _ in range(3):
            self.s.tick()
        self.assertEqual(self.state(draft), "blocked")
        self.assertIn("Status is not Approved", self.s.entries[draft]["reason"])
        self.assertEqual(self.s.entries[draft]["attempts"], [])
        self.write_spec("Approved (2026-12-08)", line="some other expensive step entirely, approved 2026-12-08")
        self.s.tick()
        self.assertEqual(self.state(draft), "blocked")
        self.assertIn("no whole line", self.s.entries[draft]["reason"])
        self.write_spec("Approved (2026-12-08)")
        self.run_until(lambda: self.state(draft) == "done")

    def test_a_fragment_of_the_section_or_a_none_section_does_not_approve(self):
        self.write_spec("Approved (2026-12-08)", line="- " + LINE + " and some more words after it")
        frag = self.add("fragment")  # LINE is only part of the section's one line
        self.s.tick()
        self.assertEqual(self.state(frag), "blocked")
        self.write_spec("Approved (2026-12-08)", line="None. " + LINE)
        self.s.tick()
        self.assertEqual(self.state(frag), "blocked")
        self.assertIn("no Expensive steps", self.s.entries[frag]["reason"])
        self.write_spec("Approved (2026-12-08)", line="- " + LINE)  # the same line as a bullet: approved
        self.run_until(lambda: self.state(frag) == "done")

    def test_chat_approval_starts_and_is_marked_as_chat(self):
        self.spec.unlink()
        e = self.add("chat", chat='"yes run it" (Phil, 2026-12-08 9:15 PM PST)')
        self.run_until(lambda: self.state(e) == "done")
        start = [x for x in self.events() if x["ev"] == "start"][0]
        self.assertEqual(start["approval"], "chat")

    def test_chat_approval_without_date_and_time_is_refused(self):
        with self.assertRaises(SystemExit):
            self.add("chat", chat="yes run it")


class Commit(QueueTest):
    def test_job_runs_at_the_branch_head_at_launch_in_a_fresh_worktree(self):
        origin, repo = self.tmp / "origin.git", self.tmp / "repo"
        git("init", "-q", "--bare", "-b", "main", str(origin))
        git("clone", "-q", str(origin), str(repo))
        git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "one", cwd=repo)
        git("push", "-q", "origin", "HEAD:feat", cwd=repo)
        out = self.tmp / "ran_at.txt"
        self.set_gpus({0: 30000})  # nothing free yet
        e = self.add("head", f"git rev-parse HEAD > {out}; test -z \"$(git status --porcelain)\"", repo=str(repo), branch="feat")
        self.s.tick()
        git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "two", cwd=repo)
        git("push", "-q", "origin", "HEAD:feat", cwd=repo)  # the head moves after the entry was added
        new_head = git("rev-parse", "HEAD", cwd=repo)
        self.set_gpus({0: 0})
        self.run_until(lambda: self.state(e) == "done")
        self.assertEqual(out.read_text().strip(), new_head)
        start = [x for x in self.events() if x["ev"] == "start"][0]
        self.assertEqual(start["sha"], new_head)
        self.assertNotEqual(self.s.entries[e]["attempts"][0]["worktree"], str(repo))
        self.assertFalse(Path(self.s.entries[e]["attempts"][0]["worktree"]).exists())  # removed after done


class Ordering(QueueTest):
    def test_arrival_order_with_one_gpu(self):
        self.set_gpus({0: 0})
        ids = [self.add(f"j{i}", "sleep 0.2") for i in range(3)]
        self.run_until(lambda: all(self.state(i) == "done" for i in ids))
        starts = [x["id"] for x in self.events() if x["ev"] == "start"]
        self.assertEqual(starts, ids)

    def test_smaller_later_entry_uses_gpus_the_front_cannot_use_yet(self):
        self.set_gpus({0: 0, 1: 0, 2: 30000})
        big = self.add("big", gpus="3")
        small = self.add("small", "sleep 0.2", gpus="1")
        self.run_until(lambda: self.state(small) == "done")
        self.assertEqual(self.state(big), "queued")

    def test_hold_stops_anything_behind_from_jumping_ahead(self):
        self.set_gpus({0: 0, 1: 0, 2: 30000})
        big = self.add("big", gpus="3", hold=True)
        small = self.add("small", gpus="1")
        for _ in range(3):
            self.s.tick()
        self.assertEqual(self.state(small), "queued")
        self.assertIn("holds its place", self.s.entries[small]["reason"])
        self.set_gpus({0: 0, 1: 0, 2: 0})
        self.run_until(lambda: self.state(small) == "done")
        starts = [x["id"] for x in self.events() if x["ev"] == "start"]
        self.assertEqual(starts[0], big)

    def test_a_hold_entry_waiting_on_its_after_still_stops_those_behind(self):
        first = self.add("first", "sleep 0.5")
        held = self.add("hold-after", gpus="1", after=[first], hold=True)
        behind = self.add("behind", gpus="1")
        self.s.tick()
        self.s.tick()
        self.assertEqual(self.state(behind), "queued")
        self.assertIn("holds its place", self.s.entries[behind]["reason"])
        self.run_until(lambda: self.state(behind) == "done")
        starts = [x["id"] for x in self.events() if x["ev"] == "start"]
        self.assertEqual(starts, [first, held, behind])

    def test_move_up_needs_phils_words_and_reorders(self):
        self.set_gpus({0: 30000})
        a, b = self.add("a"), self.add("b")
        self.s.tick()
        with self.assertRaises(SystemExit):
            self.cli("move-up", b)
        self.cli("move-up", b, "--phil-said", "b first (Phil, 2026-12-08 9:20 PM PST)")
        self.set_gpus({0: 0})
        self.run_until(lambda: self.state(a) == "done")
        starts = [x["id"] for x in self.events() if x["ev"] == "start"]
        self.assertEqual(starts, [b, a])


class After(QueueTest):
    def test_after_waits_for_exit_0_and_holds_on_failure(self):
        ok = self.add("ok", "sleep 0.3")
        bad = self.add("bad", "exit 3")
        after_ok = self.add("after-ok", after=[ok])
        after_bad = self.add("after-bad", after=[bad])
        after_after_bad = self.add("after-after-bad", after=[after_bad])
        unknown = self.add("after-unknown", after=["no-such-entry-ffff"])
        self.s.tick()
        self.assertEqual(self.state(after_ok), "queued")  # ok still running
        self.run_until(lambda: self.state(after_ok) == "done" and self.state(after_after_bad) == "held")
        self.assertEqual(self.state(after_bad), "held")
        self.assertEqual(self.state(unknown), "queued")  # missing state = not finished, never started
        self.assertEqual(self.s.entries[unknown]["attempts"], [])
        self.cli("release-held", after_bad, "--by", "someone-else")
        self.s.tick()
        self.assertEqual(self.state(after_bad), "held")  # only the owner or Phil
        self.cli("release-held", after_bad, "--by", "sess-a")  # the owner lets it go ahead without bad
        self.run_until(lambda: self.state(after_bad) == "done")
        self.run_until(lambda: self.state(after_after_bad) in ("held", "done"))
        self.assertEqual(self.state(after_after_bad), "held")  # its own after was held, so it still needs a release
        self.cli("drop", after_after_bad, "--phil-said", "drop it (Phil, 2026-12-08 9:30 PM PST)")
        self.s.tick()
        self.assertEqual(self.state(after_after_bad), "dropped")


class Retry(QueueTest):
    def test_retry_command_runs_once_after_a_failure(self):
        good = self.add("retry-ok", "exit 1", retry="true")
        bad = self.add("retry-bad", "exit 1", retry="exit 2")
        self.run_until(lambda: self.state(good) == "done" and self.state(bad) == "failed")
        self.assertEqual([a["exit"] for a in self.s.entries[good]["attempts"]], [1, 0])
        self.assertEqual([a["exit"] for a in self.s.entries[bad]["attempts"]], [1, 2])
        for _ in range(3):
            self.s.tick()
        self.assertEqual(len(self.s.entries[bad]["attempts"]), 2)  # never a third run


class Restart(QueueTest):
    def test_restarting_the_scheduler_neither_loses_nor_relaunches_a_running_job(self):
        marker = self.tmp / "runs.txt"
        e = self.add("long", f"echo ran >> {marker}; sleep 1.5; exit 0")
        self.s.tick()
        self.assertEqual(self.state(e), "running")
        self.s = sch.Scheduler()  # a fresh process: no child handles, state from disk only
        self.assertEqual(self.state(e), "running")
        self.run_until(lambda: self.state(e) == "done")
        self.assertEqual(marker.read_text().splitlines(), ["ran"])
        self.assertEqual([a["exit"] for a in self.s.entries[e]["attempts"]], [0])


class Cancel(QueueTest):
    def test_only_the_owner_or_phil_cancels_and_cancel_stops_the_job(self):
        e = self.add("forever", "sleep 60")
        self.s.tick()
        self.cli("cancel", e, "--by", "not-the-owner")
        self.s.tick()
        self.assertEqual(self.state(e), "running")
        self.cli("cancel", e, "--by", "sess-a")
        self.run_until(lambda: self.state(e) == "cancelled", timeout=10)
        self.assertNotEqual(self.s.entries[e]["attempts"][0]["exit"], 0)


    def test_cancel_also_stops_a_child_the_job_started_in_its_own_session(self):
        pidf = self.tmp / "grandchild.pid"
        e = self.add("smoke-like", f"setsid sleep 60 & echo $! > {pidf}; wait")  # as a smoke ARM starts training
        self.run_until(lambda: pidf.exists() and pidf.read_text().strip() != "")
        gc = int(pidf.read_text())
        self.cli("cancel", e, "--by", "sess-a")
        self.run_until(lambda: self.state(e) == "cancelled", timeout=10)
        time.sleep(0.3)
        self.assertFalse(sch.alive(gc) and "sleep" in Path(f"/proc/{gc}/cmdline").read_text(), "grandchild survived the cancel")


class Reboot(QueueTest):
    def test_a_live_pid_from_an_earlier_boot_is_not_taken_for_the_wrapper(self):
        e = self.add("gone", "sleep 30")
        run = self.s.local / "run"
        self.run_until(lambda: self.s.entries[e]["attempts"] and self.s.entries[e]["attempts"][0].get("job_pid"))
        att = self.s.entries[e]["attempts"][0]
        os.killpg(att["job_pid"], 9)
        end = time.time() + 10
        while not (run / f"{e}-1.exit").exists() and time.time() < end:
            time.sleep(0.05)
        (run / f"{e}-1.exit").unlink()  # as if the box went down before the exit code reached disk
        self.s.children.clear()
        att.update(wrapper_pid=os.getpid(), boot="an-earlier-boot")  # a live pid, but from another boot
        self.s.tick()
        self.assertEqual(self.state(e), "failed")
        self.assertIsNone(self.s.entries[e]["attempts"][0]["exit"])
        self.assertEqual(len(self.s.entries[e]["attempts"]), 1)  # never relaunched


class Visibility(QueueTest):
    def test_events_and_status_say_what_ran_where(self):
        e = self.add("visible", "echo hello; exit 0", gpus=None, gpu_list="2")
        self.run_until(lambda: self.state(e) == "done")
        for _ in range(3):
            self.s.tick()
        starts = [x for x in self.events() if x["ev"] == "start"]
        ends = [x for x in self.events() if x["ev"] == "end"]
        self.assertEqual((len(starts), len(ends)), (1, 1))
        start, end = starts[0], ends[0]
        self.assertEqual((start["gpus"], start["owner"]), ([2], "sess-a"))
        self.assertTrue(Path(start["log"]).is_relative_to(self.s.q))
        self.assertEqual(Path(start["log"]).read_text().strip(), "hello")  # copied to the mount
        self.assertEqual(end["exit"], 0)
        status = json.loads((self.s.q / "status.json").read_text())
        self.assertEqual([(x["id"], x["state"]) for x in status["entries"]], [(e, "done")])

    def test_the_job_sees_only_its_gpus(self):
        out = self.tmp / "cvd.txt"
        e = self.add("cvd", f"echo $CUDA_VISIBLE_DEVICES $GPUQ_GPUS > {out}", gpus="2")
        self.run_until(lambda: self.state(e) == "done")
        self.assertEqual(out.read_text().split(), ["0,1", "0,1"])


class AddNano(QueueTest):
    def test_add_nano_makes_one_pair_entry_per_arm_after_its_smoke(self):
        origin, repo = self.tmp / "origin.git", self.tmp / "repo"
        git("init", "-q", "--bare", "-b", "main", str(origin))
        git("clone", "-q", str(origin), str(repo))
        (repo / "scripts" / "nano").mkdir(parents=True)
        (repo / "scripts" / "nano" / "run_nano_arms.sh").write_text(
            '[ "$NANO_LIST" = 1 ] || exit 9\ncase "$QUEUE" in smokeq) echo a:64:0; echo b:64:0;; realq) echo a:8:0; echo b:8:0;; *) exit 1;; esac\n')
        git("add", "-A", cwd=repo)
        git("-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "x", cwd=repo)
        git("push", "-q", "origin", "HEAD:feat/merlinonc-nano", cwd=repo)
        buf = io.StringIO()
        with redirect_stdout(buf):
            g.main(["add-nano", "--queue", "realq", "--smoke", "smokeq", "--owner", "sess-a", "--repo", str(repo),
                    "--spec", str(self.spec), "--line", LINE])
        ids = buf.getvalue().split()
        self.set_gpus({0: 30000})
        self.s.tick()
        es = [self.s.entries[i] for i in ids]
        self.assertEqual(len(es), 4)
        self.assertEqual([e["gpus"] for e in es], [{"count": 2}] * 4)
        self.assertEqual([e["after"] for e in es[:2]], [[], []])
        self.assertEqual([sorted(e["after"]) for e in es[2:]], [sorted(ids[:2])] * 2)
        self.assertEqual(es[2]["command"], "QUEUE=realq ARM=a:8:0 PAIRS=$GPUQ_GPUS bash scripts/nano/run_nano_arms.sh")
        self.assertEqual([e["seq"] for e in es], sorted(e["seq"] for e in es))  # arrival order kept
        with self.assertRaises(SystemExit):
            g.main(["add-nano", "--queue", "nope", "--owner", "s", "--repo", str(repo), "--spec", str(self.spec), "--line", LINE])


if __name__ == "__main__":
    unittest.main()
