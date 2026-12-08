#!/usr/bin/env python3
"""gpuq: one queue for GPU jobs on a box. Stdlib only.
Spec: planning/research-skills/gpu-experiment-queue.md (mount). The scheduler (scheduler.py, one per box, in a
screen as pmayankees) is the only thing that starts queued jobs; this command only files requests for it.

    gpuq.py add --label L --owner SESSION --gpus 2 | --gpu-list 3 --repo ~/code/R --branch B --command '...' \
                (--spec planning/<repo>/<spec>.md --line '<its Expensive-step line>' | --chat-approval '<quote> (Phil, YYYY-MM-DD H:MM PM PST)') \
                [--after ID ...] [--retry-command '...'] [--hold] [--cwd DIR instead of --repo/--branch]
    gpuq.py add-nano --queue Q [--smoke SMOKEQ] --owner S --repo ~/code/contrastive-3d-onc [--branch feat/merlinonc-nano] <approval>
    gpuq.py reserve --label L --owner S --gpu-list 3 | --gpus 1 <approval>      # holds GPUs until released
    gpuq.py release ID --by S | --phil-said '...'        # end a reservation
    gpuq.py cancel ID --by S | --phil-said '...'         # stop a running job
    gpuq.py drop ID --by S | --phil-said '...'           # remove a queued, blocked or held entry
    gpuq.py release-held ID --by S | --phil-said '...'   # a held entry goes back in line
    gpuq.py move-up ID [--before ID2] --phil-said '...'  # only on Phil's word
    gpuq.py list

Jobs run in the order they arrive. A job starts when its GPUs are free (a GPU using more than 1 GB outside the
queue counts as taken), every --after entry has exited 0, and its approval checks out: the spec's Status line
says Approved and one whole line of its "## Expensive steps" section equals --line (a fragment does not count). Each job runs at the branch head at
launch, in a fresh worktree, with CUDA_VISIBLE_DEVICES and GPUQ_GPUS set to its GPUs. A later entry may start on
GPUs an earlier one cannot use yet; an entry marked --hold that has not started stops everything behind it.

State, per host, on the mount: $GPUQ_ROOT/<host>/ (entries/*.json, requests/, events.jsonl, status.json, logs/).
GPUQ_ROOT defaults to planning/gpuq on the mount; GPUQ_HOST to this machine's name.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

PLANNING = Path("/mnt/su-vista-uscentral1/chaudhari_lab/phil/planning")
OUTSIDE_BUSY_MIB = 1000
LIVE = ("running", "reserved", "cancelling")  # states that hold GPUs
WAITING = ("queued", "blocked")  # states the scheduler may still start
ENDED = ("done", "failed", "cancelled", "dropped", "released")
CHAT_STAMP = re.compile(r"\d{4}-\d{2}-\d{2}.*\d{1,2}:\d{2}")


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def root() -> Path:
    return Path(os.environ.get("GPUQ_ROOT", PLANNING / "gpuq"))


def host() -> str:
    return os.environ.get("GPUQ_HOST", socket.gethostname())


def qdir() -> Path:
    return root() / host()


def write_json(path: Path, data) -> None:
    """Whole-file write through a temp file and rename, so readers never see half a file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f, indent=1)
    os.replace(tmp, path)


def read_json(path: Path, default=None):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default


def load_entries(q: Path | None = None) -> dict:
    q = q or qdir()
    out = {}
    for p in sorted((q / "entries").glob("*.json")):
        e = read_json(p)
        if e and "id" in e:
            out[e["id"]] = e
    return out


def file_request(op: str, **fields) -> Path:
    """Requests are files the scheduler applies in name order (arrival order) and then deletes."""
    req = {"op": op, "at": now_iso(), **fields}
    p = qdir() / "requests" / f"{time.time_ns():020d}-{secrets.token_hex(3)}.json"
    write_json(p, req)
    return p


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")[:40] or "job"


def new_id(label: str) -> str:
    return f"{slug(label)}-{secrets.token_hex(2)}"


def spec_path(spec: str) -> Path:
    p = Path(os.path.expanduser(spec))
    return p if p.is_absolute() else PLANNING / (spec[len("planning/"):] if spec.startswith("planning/") else spec)


def norm(text: str) -> str:
    return " ".join(text.split())


def check_approval(approval: dict) -> tuple[bool, str]:
    """(ok, why). A spec approval holds only while the spec's Status says Approved and its Expensive steps
    section still contains the entry's line. A chat approval is taken as given (shown as such)."""
    if approval.get("chat"):
        return True, "chat approval"
    try:
        text = spec_path(approval["spec"]).read_text()
    except (OSError, KeyError):
        return False, f"not approved: spec not found ({approval.get('spec')})"
    if not re.search(r"^Status:\s*Approved\b", text, re.M):
        return False, "not approved: spec Status is not Approved"
    m = re.search(r"^## Expensive steps\s*$(.*?)(?=^## |\Z)", text, re.M | re.S)
    lines = [bullet_text(x) for x in (m.group(1).splitlines() if m else []) if x.strip()]
    if not lines or lines[0].lower().startswith("none"):
        return False, "not approved: the spec lists no Expensive steps"
    if bullet_text(approval.get("line", "")) not in lines:
        return False, "not approved: no whole line of the spec's Expensive steps matches this entry's line"
    return True, "spec approval"


def bullet_text(line: str) -> str:
    """A line of a spec section, normalised: bullet or number marker and spacing removed."""
    return norm(re.sub(r"^\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?", "", line))


def validate_approval(a: argparse.Namespace) -> dict:
    if a.chat_approval:
        if not CHAT_STAMP.search(a.chat_approval):
            sys.exit("--chat-approval must quote Phil's words with date and time, e.g. '\"yes run it\" (Phil, 2026-12-08 9:15 PM PST)'")
        return {"chat": a.chat_approval}
    if not (a.spec and a.line):
        sys.exit("give --spec and --line (the spec's Expensive-step line), or --chat-approval")
    if len(norm(a.line)) < 20:
        sys.exit("--line must be the whole Expensive-step line, not a fragment")
    ok, why = check_approval({"spec": a.spec, "line": a.line})
    if not ok:
        print(f"warning: {why}; the entry will wait as blocked until it is", file=sys.stderr)
    return {"spec": a.spec, "line": a.line}


def gpu_ask(a: argparse.Namespace) -> dict:
    if a.gpu_list:
        return {"list": sorted({int(x) for x in a.gpu_list.split(",")})}
    if a.gpus:
        return {"count": int(a.gpus)}
    sys.exit("give --gpus N or --gpu-list a,b")


def make_entry(a: argparse.Namespace, kind: str, command: str | None, label: str, eid: str | None = None,
               after: list[str] | None = None, gpus: dict | None = None) -> dict:
    e = {"id": eid or new_id(label), "label": label, "kind": kind, "owner": a.owner,
         "gpus": gpus or gpu_ask(a), "approval": validate_approval(a), "after": after if after is not None else (a.after or []),
         "hold": bool(getattr(a, "hold", False)), "command": command,
         "retry_command": getattr(a, "retry_command", None)}
    if kind == "job":
        if getattr(a, "repo", None):
            e["repo"] = os.path.abspath(os.path.expanduser(a.repo))
            if not a.branch:
                sys.exit("--repo needs --branch")
            e["branch"] = a.branch
        elif getattr(a, "cwd", None):
            e["cwd"] = os.path.abspath(os.path.expanduser(a.cwd))
        else:
            sys.exit("give --repo and --branch (runs at the branch head), or --cwd")
    return e


def nano_jobs(repo: str, branch: str, queue: str) -> list[str]:
    """The queue's CONFIG:RUNG:SEED list from run_nano_arms.sh at origin/<branch> (NANO_LIST=1)."""
    subprocess.run(["git", "-C", repo, "fetch", "-q", "origin"], check=True, timeout=180,
                   env=os.environ | {"GIT_TERMINAL_PROMPT": "0"})
    text = subprocess.run(["git", "-C", repo, "show", f"origin/{branch}:scripts/nano/run_nano_arms.sh"],
                          check=True, capture_output=True, text=True).stdout
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as f:
        f.write(text)
    try:
        out = subprocess.run(["bash", f.name], env=os.environ | {"NANO_LIST": "1", "QUEUE": queue},
                             capture_output=True, text=True)
    finally:
        os.unlink(f.name)
    if out.returncode != 0:
        sys.exit(f"launcher does not know queue {queue}: {out.stderr.strip()}")
    return out.stdout.split()


def cmd_add_nano(a: argparse.Namespace) -> None:
    repo = os.path.abspath(os.path.expanduser(a.repo))
    ids, smoke_ids = [], []
    for queue, after in ([(a.smoke, a.after or [])] if a.smoke else []) + [(a.queue, None)]:
        for job in nano_jobs(repo, a.branch, queue):
            cmd = f"QUEUE={queue} ARM={job} PAIRS=$GPUQ_GPUS bash scripts/nano/run_nano_arms.sh"
            e = make_entry(a, "job", cmd, f"{queue} {job}", gpus={"count": 1 if job == "floor" else 2},
                           after=list(after) if after is not None else (smoke_ids or list(a.after or [])))
            e["repo"], e["branch"] = repo, a.branch
            file_request("add", entry=e)
            ids.append(e["id"])
            if queue == a.smoke:
                smoke_ids.append(e["id"])
    print("\n".join(ids))


def authority(a: argparse.Namespace) -> dict:
    if not (a.by or a.phil_said):
        sys.exit("give --by <owner session> or --phil-said '<Phil's words>'")
    return {"by": a.by, "phil_said": a.phil_said}


def cmd_list(_a) -> None:
    entries = load_entries()
    pending = sorted((qdir() / "requests").glob("*.json"))
    status = read_json(qdir() / "status.json", {})
    print(f"host {host()} · scheduler heartbeat {status.get('heartbeat', 'never')} · {len(pending)} request(s) not yet applied")
    for e in sorted(entries.values(), key=lambda e: e.get("seq", 0)):
        if e["state"] in ENDED and e.get("ended_at", "") < time.strftime("%Y-%m-%d", time.gmtime(time.time() - 86400)):
            continue  # ended over a day ago
        att = (e.get("attempts") or [{}])[-1]
        print(f"{e['state']:<10} {e['id']:<46} gpus={','.join(map(str, e.get('gpus_held') or [])) or e['gpus']} "
              f"owner={e['owner']} sha={(att.get('sha') or '')[:7]} {e.get('reason', '')}")


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def approval_args(p):
        p.add_argument("--spec")
        p.add_argument("--line")
        p.add_argument("--chat-approval")
        p.add_argument("--owner", required=True)
        p.add_argument("--after", action="append")

    p = sub.add_parser("add")
    approval_args(p)
    p.add_argument("--label", required=True)
    p.add_argument("--gpus")
    p.add_argument("--gpu-list")
    p.add_argument("--repo")
    p.add_argument("--branch")
    p.add_argument("--cwd")
    p.add_argument("--command", required=True)
    p.add_argument("--retry-command")
    p.add_argument("--hold", action="store_true")
    p = sub.add_parser("add-nano")
    approval_args(p)
    p.add_argument("--queue", required=True)
    p.add_argument("--smoke")
    p.add_argument("--repo", default="~/code/contrastive-3d-onc")
    p.add_argument("--branch", default="feat/merlinonc-nano")
    p.add_argument("--hold", action="store_true")
    p = sub.add_parser("reserve")
    approval_args(p)
    p.add_argument("--label", required=True)
    p.add_argument("--gpus")
    p.add_argument("--gpu-list")
    p.add_argument("--hold", action="store_true")
    for name in ("release", "cancel", "drop", "release-held", "move-up"):
        p = sub.add_parser(name)
        p.add_argument("id")
        p.add_argument("--by")
        p.add_argument("--phil-said")
        if name == "move-up":
            p.add_argument("--before")
    sub.add_parser("list")
    a = ap.parse_args(argv)

    if a.cmd == "add":
        e = make_entry(a, "job", a.command, a.label)
        file_request("add", entry=e)
        print(e["id"])
    elif a.cmd == "add-nano":
        cmd_add_nano(a)
    elif a.cmd == "reserve":
        e = make_entry(a, "reservation", None, a.label)
        file_request("add", entry=e)
        print(e["id"])
    elif a.cmd == "move-up":
        if not a.phil_said:
            sys.exit("move-up needs --phil-said '<Phil's words>': only Phil reorders the queue")
        file_request("move-up", id=a.id, before=a.before, phil_said=a.phil_said)
    elif a.cmd == "list":
        cmd_list(a)
    else:
        file_request(a.cmd, id=a.id, **authority(a))


if __name__ == "__main__":
    main()
