#!/usr/bin/env python3
"""gpuq scheduler: the one process per box that starts queued GPU jobs. Stdlib only.
Spec: planning/research-skills/gpu-experiment-queue.md (mount). Run in a screen as pmayankees:

    screen -dmS gpuq python3 /mnt/su-vista-uscentral1/chaudhari_lab/phil/planning/gpuq/bin/scheduler.py

About once a minute it applies new requests (gpuq.py add / cancel / ...), records jobs that have exited, then
walks waiting entries in arrival order and starts each one whose GPUs are free, whose --after entries all exited
0 and whose approval still checks out. Each job runs under a small wrapper in its own session that writes the
exit code to a file, so a restarted scheduler picks running jobs back up instead of losing or relaunching them.
Job output goes to local disk (~/gpuq/<host>/logs) and is copied to the mount every tick: gcsfuse can leave a log
written straight to the mount at 0 bytes until the job closes it.

Only this process writes entries/, events.jsonl and status.json.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gpuq as g  # noqa: E402

BAD_DEP = ("failed", "cancelled", "dropped", "held")  # an after on one of these holds the entry

KILL_AFTER_S = 120  # SIGKILL a cancelled job still alive this long after SIGTERM
GIT_TIMEOUT_S = 180
GIT_ENV = os.environ | {"GIT_TERMINAL_PROMPT": "0"}  # a credentials prompt must fail, not hang the tick loop


def boot_id() -> str:
    try:
        return Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        return ""


def git(*args: str) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(["git", *args], capture_output=True, text=True, timeout=GIT_TIMEOUT_S, env=GIT_ENV)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(args, 124, "", f"git {args[2] if len(args) > 2 else ''} timed out")


def process_groups(pid: int) -> set[int]:
    """The process groups of pid and all its descendants (a smoke run starts training under its own setsid),
    never our own group and never 0."""
    kids: dict[int, list[int]] = {}
    pgid: dict[int, int] = {}
    for d in Path("/proc").iterdir():
        if not d.name.isdigit():
            continue
        try:
            fields = (d / "stat").read_text().rsplit(")", 1)[1].split()
        except (OSError, IndexError):
            continue
        kids.setdefault(int(fields[1]), []).append(int(d.name))
        pgid[int(d.name)] = int(fields[2])
    out, todo = set(), [pid]
    while todo:
        p = todo.pop()
        if p in pgid:
            out.add(pgid[p])
        todo += kids.get(p, [])
    out.add(pid)  # the job leads its own group (setsid), even once it has exited and left children behind
    return {x for x in out if x > 0 and x != os.getpgid(0)}


def kill_job(pid: int | None, sig: int) -> bool:
    """Signal the job's whole tree. False if the pid is not known yet (reap() tries again)."""
    if not pid or pid <= 0:
        return False
    sent = False
    for grp in process_groups(pid):
        try:
            os.killpg(grp, sig)
            sent = True
        except (ProcessLookupError, PermissionError):
            pass
    return sent


def read_gpus() -> dict[int, int]:
    """{gpu index: MiB in use}. GPUQ_FAKE_GPUS=<json file> stands in for nvidia-smi in tests."""
    fake = os.environ.get("GPUQ_FAKE_GPUS")
    if fake:
        return {int(k): int(v) for k, v in json.loads(Path(fake).read_text()).items()}
    out = subprocess.run(["nvidia-smi", "--query-gpu=index,memory.used", "--format=csv,noheader,nounits"],
                         capture_output=True, text=True, check=True).stdout
    return {int(i): int(m) for i, m in (line.split(",") for line in out.strip().splitlines())}


def alive(pid: int | None) -> bool:
    if not pid:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


class Scheduler:
    def __init__(self, q: Path | None = None, local: Path | None = None):
        self.q = q or g.qdir()
        self.local = local or Path(os.environ.get("GPUQ_LOCAL", Path.home() / "gpuq" / g.host()))
        for d in (self.q / "entries", self.q / "requests", self.q / "logs",
                  self.local / "run", self.local / "logs", self.local / "worktrees"):
            d.mkdir(parents=True, exist_ok=True)
        self.entries = g.load_entries(self.q)
        self.children: dict[str, subprocess.Popen] = {}  # wrapper handles, to reap them; lost on restart

    # ---- bookkeeping ----
    def save(self, e: dict) -> None:
        g.write_json(self.q / "entries" / f"{e['id']}.json", e)

    def event(self, ev: str, e: dict | None = None, **fields) -> None:
        rec = {"t": g.now_iso(), "ev": ev, **({"id": e["id"], "owner": e["owner"], "label": e["label"]} if e else {}), **fields}
        with open(self.q / "events.jsonl", "a") as f:
            f.write(json.dumps(rec) + "\n")

    def set_state(self, e: dict, state: str, reason: str = "", **fields) -> None:
        changed = e.get("state") != state or e.get("reason", "") != reason
        e.update(state=state, reason=reason, **fields)
        if state in g.ENDED:
            e.setdefault("ended_at", g.now_iso())
        if changed:
            self.save(e)
            self.event(state, e, reason=reason, **fields)

    def may(self, e: dict, req: dict) -> bool:
        return bool(req.get("phil_said")) or (req.get("by") and req.get("by") == e["owner"])

    # ---- requests ----
    def apply_requests(self) -> None:
        for p in sorted((self.q / "requests").glob("*.json")):
            req = g.read_json(p)
            if req is None:  # being written; next tick
                continue
            try:
                self.apply(req, seq=int(p.name.split("-")[0]))
            finally:
                p.unlink(missing_ok=True)

    def apply(self, req: dict, seq: int) -> None:
        op = req["op"]
        if op == "add":
            e = req["entry"]
            if e["id"] in self.entries:
                return
            e.update(seq=seq, added_at=req["at"], state="queued", reason="", attempts=[], gpus_held=[])
            self.entries[e["id"]] = e
            self.save(e)
            self.event("added", e, gpus=e["gpus"], after=e["after"],
                       approval="chat" if e["approval"].get("chat") else "spec")
            return
        e = self.entries.get(req.get("id"))
        if e is None:
            self.event("rejected", None, op=op, id=req.get("id"), reason="no such entry")
            return
        if op == "move-up":
            if not req.get("phil_said"):
                self.event("rejected", e, op=op, reason="move-up needs Phil's words")
                return
            waiting = [x["seq"] for x in self.entries.values() if x["state"] in g.WAITING + ("held",)]
            other = self.entries.get(req.get("before") or "")
            e["seq"] = (other["seq"] if other else min(waiting + [e["seq"]])) - 1  # integers: ns stamps lose 0.5 as floats
            self.save(e)
            self.event("moved-up", e, before=req.get("before"), phil_said=req["phil_said"])
            return
        if not self.may(e, req):
            self.event("rejected", e, op=op, by=req.get("by"), reason="only the owner or Phil")
            return
        who = {"by": req.get("by"), "phil_said": req.get("phil_said")}
        if op == "drop" and e["state"] in g.WAITING + ("held",):
            self.set_state(e, "dropped", "", **who)
        elif op == "release-held" and e["state"] == "held":
            failed = [d for d in e["after"] if self.entries.get(d, {}).get("state") in BAD_DEP]
            e["waived"] = sorted(set(e.get("waived", [])) | set(failed))  # go ahead without these
            self.set_state(e, "queued", "released from held", **who)
        elif op == "release" and e["state"] == "reserved":
            self.set_state(e, "released", "", gpus_held=[], **who)
        elif op == "cancel" and e["state"] == "running":
            att = e["attempts"][-1]
            att["termed"] = kill_job(att.get("job_pid"), signal.SIGTERM)  # pid not known yet: reap() sends it
            self.set_state(e, "cancelling", "", cancel_at=time.time(), **who)
        else:
            self.event("rejected", e, op=op, reason=f"not possible while {e['state']}")

    # ---- running jobs ----
    def files(self, e: dict, n: int) -> dict[str, Path]:
        stem = f"{e['id']}-{n}"
        return {"script": self.local / "run" / f"{stem}.sh", "exit": self.local / "run" / f"{stem}.exit",
                "pid": self.local / "run" / f"{stem}.pid", "log": self.local / "logs" / f"{stem}.log",
                "mount_log": self.q / "logs" / f"{stem}.log", "wt": self.local / "worktrees" / stem}

    def copy_log(self, f: dict[str, Path]) -> None:
        try:
            if f["log"].exists() and (not f["mount_log"].exists() or f["log"].stat().st_size != f["mount_log"].stat().st_size):
                shutil.copyfile(f["log"], f["mount_log"])
        except OSError:
            pass

    def reap(self) -> None:
        for e in list(self.entries.values()):
            if e["state"] not in ("running", "cancelling"):
                continue
            att = e["attempts"][-1]
            f = self.files(e, att["n"])
            if not att.get("job_pid") and f["pid"].exists():
                txt = f["pid"].read_text().strip()
                if txt.isdigit() and int(txt) > 0:  # an empty file is being written: read it next tick
                    att["job_pid"] = int(txt)
                    self.save(e)
            if e["state"] == "cancelling" and not att.get("termed") and kill_job(att.get("job_pid"), signal.SIGTERM):
                att["termed"] = True  # a cancel filed before the job's pid was known
                self.save(e)
            self.copy_log(f)
            child = self.children.get(e["id"])
            if child is not None:
                child.poll()
            if f["exit"].exists():
                rc = int(f["exit"].read_text().strip() or -1)
            elif att.get("boot", boot_id()) == boot_id() and (alive(att.get("wrapper_pid")) or alive(att.get("job_pid"))):
                # job_pid too: a scheduler that died after starting the wrapper but before saving its pid
                if e["state"] == "cancelling" and time.time() - e.get("cancel_at", 0) > KILL_AFTER_S:
                    kill_job(att.get("job_pid"), signal.SIGKILL)
                continue
            else:
                # wrapper gone without an exit file: box rebooted (a reused pid from an earlier boot doesn't count),
                # or the scheduler stopped between recording the attempt and starting it. Never relaunched.
                rc = None
            self.children.pop(e["id"], None)
            att.update(end=g.now_iso(), exit=rc)
            self.event("end", e, attempt=att["n"], exit=rc, gpus=e["gpus_held"], log=str(f["mount_log"]))
            if e["state"] == "cancelling":
                self.set_state(e, "cancelled", "", gpus_held=[])
            elif rc == 0:
                self.set_state(e, "done", "", gpus_held=[])
                if att.get("worktree"):
                    git("-C", e["repo"], "worktree", "remove", "--force", att["worktree"])
            elif e.get("retry_command") and not e.get("retrying"):
                self.set_state(e, "queued", f"retrying with the retry command after exit {rc}", gpus_held=[], retrying=True)
            else:
                self.set_state(e, "failed", f"exit {rc}" + (" after its retry" if e.get("retrying") else ""), gpus_held=[])

    # ---- starting jobs ----
    def free_gpus(self, gpus: dict[int, int]) -> list[int]:
        ours = {i for e in self.entries.values() if e["state"] in g.LIVE for i in e.get("gpus_held", [])}
        return sorted(i for i, mib in gpus.items() if i not in ours and mib <= g.OUTSIDE_BUSY_MIB)

    @staticmethod
    def fit(ask: dict, free: list[int]) -> list[int] | None:
        if "list" in ask:
            return ask["list"] if set(ask["list"]) <= set(free) else None
        return free[: ask["count"]] if len(free) >= ask["count"] else None

    def launch(self, e: dict, gpus: list[int]) -> None:
        n = len(e["attempts"]) + 1
        f = self.files(e, n)
        att = {"n": n, "gpus": gpus, "start": g.now_iso(), "sha": None, "worktree": None}
        if e["kind"] == "reservation":
            e["attempts"].append(att)
            self.set_state(e, "reserved", "", gpus_held=gpus)
            self.event("start", e, attempt=n, gpus=gpus, sha=None, log=None)
            return
        cwd = e.get("cwd")
        if e.get("repo"):
            fetch = git("-C", e["repo"], "fetch", "-q", "origin")
            sha = git("-C", e["repo"], "rev-parse", f"origin/{e['branch']}").stdout.strip()
            if fetch.returncode != 0 or not sha:
                self.set_state(e, e["state"], f"git fetch failed, will retry: {fetch.stderr.strip()[:200]}")
                return
            shutil.rmtree(f["wt"], ignore_errors=True)
            # --force: reuse our own path even if git still lists it (no prune of the user's other worktrees)
            wt = git("-C", e["repo"], "worktree", "add", "-q", "--force", "--detach", str(f["wt"]), sha)
            if wt.returncode != 0:
                self.set_state(e, e["state"], f"worktree failed, will retry: {wt.stderr.strip()[:200]}")
                return
            att.update(sha=sha, worktree=str(f["wt"]))
            cwd = str(f["wt"])
        command = e["retry_command"] if e.get("retrying") else e["command"]
        f["script"].write_text(f"cd {shlex.quote(cwd)} || exit 97\n{command}\n")
        for k in ("exit", "pid"):
            f[k].unlink(missing_ok=True)
        q = {k: shlex.quote(str(v)) for k, v in f.items()}
        # the job gets its own session (setsid), so cancel kills it and not the wrapper, which still writes the exit code
        wrapper = (f"setsid bash {q['script']} > {q['log']} 2>&1 < /dev/null & echo $! > {q['pid']}; wait $!; rc=$?; "
                   f"echo $rc > {q['exit']}.tmp && mv {q['exit']}.tmp {q['exit']}")
        env = os.environ | {"CUDA_VISIBLE_DEVICES": ",".join(map(str, gpus)), "GPUQ_GPUS": ",".join(map(str, gpus)),
                            "GPUQ_ENTRY": e["id"]}
        # record the attempt before starting it: a scheduler that dies in between finds it and never relaunches it
        att.update(wrapper_pid=None, boot=boot_id(), command=command, log=str(f["mount_log"]))
        e["attempts"].append(att)
        self.set_state(e, "running", "", gpus_held=gpus)
        child = subprocess.Popen(["bash", "-c", wrapper], env=env, start_new_session=True,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.children[e["id"]] = child
        att["wrapper_pid"] = child.pid
        self.save(e)
        self.event("start", e, attempt=n, gpus=gpus, sha=att["sha"], log=str(f["mount_log"]),
                   approval="chat" if e["approval"].get("chat") else "spec")

    def schedule(self, gpus: dict[int, int]) -> None:
        """Walk waiting entries in order. An entry marked hold that has not started (whatever it waits on: GPUs, an
        after, approval, a failed fetch, or the owner while held) stops every entry behind it from starting."""
        free = self.free_gpus(gpus)
        hold_wall = None
        for e in sorted((x for x in self.entries.values() if x["state"] in g.WAITING + ("held",)), key=lambda x: x["seq"]):
            if e["state"] != "held":
                free = self.consider(e, free, hold_wall)
            if e.get("hold") and e["state"] in g.WAITING + ("held",) and not hold_wall:
                hold_wall = e["id"]

    def consider(self, e: dict, free: list[int], hold_wall: str | None) -> list[int]:
        """Start e if it may start now; returns the GPUs still free."""
        waived = set(e.get("waived", []))
        deps = [(d, self.entries.get(d, {}).get("state")) for d in e["after"] if d not in waived]
        bad = [d for d, s in deps if s in BAD_DEP]
        if bad:
            self.set_state(e, "held", f"after {', '.join(bad)}, which did not finish")
            return free
        if any(s != "done" for _, s in deps):  # queued, running or not (yet) known: not finished
            self.set_state(e, "queued", "waiting for " + ", ".join(d for d, s in deps if s != "done"))
            return free
        ok, why = g.check_approval(e["approval"])
        if not ok:
            self.set_state(e, "blocked", why)
            return free
        if hold_wall:
            self.set_state(e, "queued", f"behind {hold_wall}, which holds its place")
            return free
        pick = self.fit(e["gpus"], free)
        if pick is None:
            self.set_state(e, "queued", f"waiting for GPUs {e['gpus']}")
            return free
        self.launch(e, pick)
        return [i for i in free if i not in pick] if e["state"] in g.LIVE else free

    def write_status(self, gpus: dict[int, int]) -> None:
        g.write_json(self.q / "status.json", {
            "host": g.host(), "heartbeat": g.now_iso(), "gpus": gpus,
            "entries": [{k: e.get(k) for k in ("id", "label", "owner", "state", "reason", "gpus", "gpus_held", "seq",
                                                "after", "hold", "added_at", "ended_at")}
                        | {"approval": "chat" if e["approval"].get("chat") else e["approval"].get("spec"),
                           "attempts": [{k: a.get(k) for k in ("n", "gpus", "start", "end", "exit", "sha", "log")}
                                        for a in e["attempts"]]}
                        for e in sorted(self.entries.values(), key=lambda e: e["seq"])]})

    def tick(self) -> None:
        self.apply_requests()
        self.reap()
        gpus = read_gpus()
        self.schedule(gpus)
        self.write_status(gpus)


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--interval", type=float, default=60)
    ap.add_argument("--once", action="store_true")
    a = ap.parse_args()
    s = Scheduler()
    lock = open(s.local / "scheduler.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        sys.exit(f"another gpuq scheduler is running on {g.host()}")
    print(f"gpuq scheduler on {g.host()}: state {s.q}, local {s.local}", flush=True)
    while True:
        try:
            s.tick()
        except Exception as exc:  # keep the queue alive; the error goes to the events file
            s.event("scheduler-error", None, error=repr(exc)[:500])
            print(f"{g.now_iso()} error: {exc!r}", flush=True)
        if a.once:
            break
        time.sleep(a.interval)


if __name__ == "__main__":
    main()
