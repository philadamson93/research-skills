"""Register the two PHI hooks in ~/.claude/settings.json on this machine; safe to re-run.

    python3 ~/code/research-skills/hooks/install-phi-hooks.py      # then restart Claude Code sessions

- phi-vet-gate.sh     PreToolUse (Bash and the file tools): blocks `git commit` in medical-data repos until the staged
                      tree is signed off, and blocks a session writing a sign-off marker or editing the installed gate.
- phi-vet-signoff.sh  PostToolUse (AskUserQuestion): writes that sign-off when the human answers "Yes, sign off".

Run it from the main research-skills clone, not a worktree: the paths it registers must outlive any branch.
It backs up settings.json first, keeps every other setting and hook, and drops any leftover AskUserQuestion probe
hook (ask_probe.sh) from the 2026-12-09 test. Sessions read hooks when they start, so restart running sessions.
"""
import json
import shutil
import subprocess
import time
from pathlib import Path

HOOKS = Path(__file__).resolve().parent
SETTINGS = Path.home() / ".claude" / "settings.json"
WANT = [("PreToolUse", "Bash|Write|Edit|MultiEdit|NotebookEdit", HOOKS / "phi-vet-gate.sh"),
        ("PostToolUse", "AskUserQuestion", HOOKS / "phi-vet-signoff.sh")]

git_dir = subprocess.run(["git", "-C", str(HOOKS), "rev-parse", "--absolute-git-dir"], capture_output=True, text=True).stdout.strip()
common = subprocess.run(["git", "-C", str(HOOKS), "rev-parse", "--path-format=absolute", "--git-common-dir"],
                        capture_output=True, text=True).stdout.strip()
if git_dir != common:
    raise SystemExit(f"run this from the main research-skills clone, not a worktree ({HOOKS})")
if shutil.which("jq") is None:
    raise SystemExit("jq is not on PATH; both hooks need it")
for _, _, script in WANT + [(None, None, HOOKS / "lib" / "is-phi-free-machine.sh")]:
    if not script.exists():
        raise SystemExit(f"missing {script}")
    script.chmod(0o755)

d = json.loads(SETTINGS.read_text()) if SETTINGS.exists() else {}
phi_free = subprocess.run([str(HOOKS / "lib" / "is-phi-free-machine.sh")], capture_output=True).returncode == 0
if SETTINGS.exists():
    backup = SETTINGS.with_name(f"settings.json.bak-{time.strftime('%Y%m%dT%H%M%S')}-{time.time_ns() % 10**9}")
    shutil.copy(SETTINGS, backup)
hooks = d.setdefault("hooks", {})
for event in list(hooks):  # drop the temporary probe and any older copy of these two hooks (other paths)
    for m in hooks[event]:
        m["hooks"] = [h for h in m.get("hooks", []) if not str(h.get("command", "")).endswith(
            ("/ask_probe.sh", "/phi-vet-gate.sh", "/phi-vet-signoff.sh"))]
    hooks[event] = [m for m in hooks[event] if m["hooks"]]
for event, matcher, script in WANT:
    hooks.setdefault(event, []).append({"matcher": matcher, "hooks": [{"type": "command", "command": str(script)}]})
hooks = {k: v for k, v in hooks.items() if v}
d["hooks"] = hooks
tmp = SETTINGS.with_name("settings.json.tmp-install-phi-hooks")
tmp.write_text(json.dumps(d, indent=2) + "\n")
tmp.replace(SETTINGS)  # all or nothing: a crash leaves the old file, never half a file
print("PHI hooks registered:", ", ".join(f"{e}/{m} -> {s.name}" for e, m, s in WANT))
print("This machine is PHI-free, so both hooks stay inert here." if phi_free else
      "This machine may hold PHI: both hooks are active. Restart running Claude Code sessions to load them.")
