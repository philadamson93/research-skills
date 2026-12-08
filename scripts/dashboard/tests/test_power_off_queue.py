"""power_off.py refuses while this box's GPU queue has entries (spec planning/research-skills/gpu-experiment-queue.md).

    python3 -m unittest discover -s scripts/dashboard/tests -v
"""
from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import power_off  # noqa: E402


class GpuQueueBusy(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        power_off.GPUQ_ROOT = self.root
        self.q = self.root / "box"
        (self.q / "entries").mkdir(parents=True)
        (self.q / "requests").mkdir()

    def entry(self, eid, state):
        (self.q / "entries" / f"{eid}.json").write_text(json.dumps({"id": eid, "state": state}))

    def test_quiet_when_every_entry_has_ended_or_there_is_no_queue(self):
        self.assertIsNone(power_off.gpu_queue_busy("no-queue-here"))
        for i, s in enumerate(power_off.GPUQ_ENDED):
            self.entry(f"e{i}", s)
        self.assertIsNone(power_off.gpu_queue_busy("box"))

    def test_busy_while_entries_wait_or_run_or_requests_are_pending(self):
        self.entry("a", "queued")
        self.entry("b", "running")
        self.entry("c", "done")
        (self.q / "requests" / "1-x.json").write_text("{}")
        why = power_off.gpu_queue_busy("box")
        self.assertEqual(why, "GPU queue: 1 not yet applied, 1 queued, 1 running")


class StillBusy(unittest.TestCase):
    def test_vm_off_sees_the_queue(self):
        root = Path(tempfile.mkdtemp())
        power_off.GPUQ_ROOT = root
        q = root / power_off.socket.gethostname()
        (q / "entries").mkdir(parents=True)
        (q / "entries" / "a.json").write_text(json.dumps({"id": "a", "state": "queued"}))
        saved = power_off.snap.live_agents, power_off.snap.machine_state
        power_off.snap.live_agents, power_off.snap.machine_state = (lambda: {}), (lambda: {"jobs": []})
        try:
            self.assertEqual(power_off.still_busy(None), ["GPU queue: 1 queued"])
            (q / "entries" / "a.json").write_text(json.dumps({"id": "a", "state": "done"}))
            self.assertEqual(power_off.still_busy(None), [])
        finally:
            power_off.snap.live_agents, power_off.snap.machine_state = saved


if __name__ == "__main__":
    unittest.main()
