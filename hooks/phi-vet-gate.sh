#!/bin/bash
# Claude Code PreToolUse hook that hard-gates `git commit` in medical-data
# research repos until /phi-vet has signed off on the current staged tree.
#
# Wire-up: see hooks/README.md.
#
# Contract:
#   Stdin   — Claude Code PreToolUse JSON event
#             ({"tool_name":"Bash","tool_input":{"command":"...", ...}, ...})
#   Stdout  — empty on allow; JSON {"decision":"block","reason":...} on block.
#   Exit 0  — pass control back to the harness (allow or block via stdout JSON)
#   Exit !=0 — surface stderr as the block reason (fallback path)
#
# Behavior:
#   1. File tools (Write/Edit/MultiEdit/NotebookEdit): block a write to a *.signed-off or to the installed gate;
#      allow everything else. Other non-Bash tools: allow.
#   2. Allow Bash commands that aren't a `git commit`.
#   3. Allow when cwd is NOT a medical-data research repo (heuristic below).
#   4. Block when staged tree has no matching sign-off marker, instructing
#      Claude to invoke `/phi-vet` (PHI scan + explicit doc-read sign-off) and
#      ask the human to sign off; phi-vet-signoff.sh writes the marker on their yes.

set -euo pipefail

# ---- 0. machine gate (fail-closed PHI-FREE allowlist) ----------------------
# This gate is active EVERYWHERE EXCEPT machines explicitly on the PHI-FREE
# allowlist (see lib/is-phi-free-machine.sh). On a PHI-free machine (e.g. a
# planner-only laptop with no PHI), the hook is inert and commits proceed.
# Fail-closed: if the helper is missing/unreadable, we DON'T exit here, so the
# gate stays active (assume PHI). Run cheaply before touching stdin.
hook_dir="$(dirname "$0")"
if [ -x "$hook_dir/lib/is-phi-free-machine.sh" ] && "$hook_dir/lib/is-phi-free-machine.sh"; then
  exit 0
fi

# ---- 1. parse stdin --------------------------------------------------------

payload="$(cat)"

tool_name="$(printf '%s' "$payload" | jq -r '.tool_name // empty')"

block() { jq -nc --arg r "$1" '{decision: "block", reason: $r}'; exit 0; }

# ---- 1a. only the human's click may sign off: file tools ----------------------
# The marker is written by phi-vet-signoff.sh when the human answers the /phi-vet sign-off question. File tools give
# an exact path, so this check is exact: no Write/Edit to a *.signed-off, and none to the INSTALLED hooks or the
# PHI-free allowlist next to this script (editing copies in a worktree is normal development and stays allowed).
case "$tool_name" in
  Write|Edit|MultiEdit|NotebookEdit)
    fp="$(printf '%s' "$payload" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty')"
    [ -n "$fp" ] || exit 0
    real_fp="$(realpath -m "$fp" 2>/dev/null || echo "$fp")"  # -m also resolves a dangling symlink to its target
    case "$fp|$real_fp" in
      *.signed-off\|*|*.signed-off) block "PHI gate: never write a /phi-vet sign-off marker yourself. Ask the human the sign-off question; phi-vet-signoff.sh writes the marker on their 'Yes, sign off'." ;;
    esac
    real_hooks="$(realpath -m "$hook_dir" 2>/dev/null || echo "$hook_dir")"
    case "$real_fp" in
      "$real_hooks/phi-vet-gate.sh"|"$real_hooks/phi-vet-signoff.sh"|"$real_hooks/lib/is-phi-free-machine.sh"|"$real_hooks/lib/phi-free-machines.local")
        block "PHI gate: $fp is part of the installed PHI gate. Change it on a branch in a worktree and land it, never in place." ;;
    esac
    exit 0 ;;
  Bash) ;;
  *) exit 0 ;;
esac

cmd="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty')"
[ -n "$cmd" ] || exit 0

# ---- 1b. only the human's click may sign off: the shell -----------------------
# Shell text can't be checked exactly, so these catch only the obvious forms (running the sign-off hook, or writing
# straight into a *.signed-off); a session set on forging could get round them. They guard against slips, not a
# determined forger: what holds is that only the human's answer makes the hook write, and the skill forbids the rest.
if printf '%s' "$cmd" | grep -qE '(^|[;&|(])[[:space:]]*((bash|sh|source|exec|\.)[[:space:]]+)?[^[:space:];&|]*phi-vet-signoff\.sh([[:space:];&|<]|$)'; then
  block "PHI gate: only the human may sign off. phi-vet-signoff.sh runs by itself when the human answers the /phi-vet sign-off question; never run it from the shell. Ask the sign-off question instead."
fi
if printf '%s' "$cmd" | grep -qE '(^|[^0-9&>])>{1,2}[[:space:]]*[^[:space:];&|]*\.signed-off|(^|[;&|(])[[:space:]]*(tee|touch)\b[^;&|]*\.signed-off|(^|[;&|(])[[:space:]]*(cp|mv|ln|install)\b[^;&|]*\.signed-off[[:space:]]*($|[;&|])'; then
  block "PHI gate: never write a /phi-vet sign-off marker yourself. Ask the human the sign-off question; phi-vet-signoff.sh writes the marker on their 'Yes, sign off'."
fi

# Match `git commit` only when it's at a command position — start of string or
# after a real shell separator (`;`, `&`, `|`, newline). Whitespace alone is
# NOT a separator (otherwise `git log --format="...git commit..."` would match).
# We accept:
#   git commit ...
#   git -C <path> commit ...
#   /path/to/git commit ...
#   ls && git commit ...
# We reject:
#   git commit-tree ...                        (subcommand is `commit-tree`)
#   git log --format='...git commit by ...'    (inside a string)
echo "$cmd" | grep -qE '(^|[;&|]|^[[:space:]]*)[[:space:]]*(git|/[^[:space:]]*/git)([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+commit([[:space:]]|$)' || exit 0

# ---- 2. detect medical-data research repo ---------------------------------

# Operate in the repo the commit will land in. If `git -C <path>` is used,
# extract the path; otherwise use $PWD.
repo_dir="$PWD"
extracted="$(echo "$cmd" | grep -oE 'git[[:space:]]+-C[[:space:]]+[^[:space:]]+' | head -1 | awk '{print $3}' || true)"
[ -n "$extracted" ] && repo_dir="$extracted"

# Must be inside a git work tree.
git_root="$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$git_root" ] || exit 0

# Heuristic: any of these signals trip the gate.
#  - CLAUDE.md mentions PHI/OMOP/NeuralFrame/DICOM/EHR/BigQuery keywords
#  - repo path matches a known medical-data repo name pattern
#  - a memory note about PHI exists (project-level CLAUDE.md or docs/)
is_medical=0
claude_md="$git_root/CLAUDE.md"
if [ -f "$claude_md" ]; then
  if grep -qiE '\b(PHI|OMOP|NeuralFrame|DICOM|EHR|BigQuery|patient[-_ ]data|de-?identif)' "$claude_md"; then
    is_medical=1
  fi
fi
repo_base="$(basename "$git_root")"
case "$repo_base" in
  vista-*|vista_*|meds-*|meds_*|ehr-*|ehr_*|path-extract|crc-extraction-agent|contrastive-3d-onc|MedExtractAgent|ehrshot*|hf_ehr)
    is_medical=1
    ;;
esac
if grep -rqlE 'PHI|patient[-_ ]data' "$git_root/docs" 2>/dev/null; then
  is_medical=1
fi
[ "$is_medical" -eq 1 ] || exit 0

# ---- 3. check for sign-off marker for the current staged tree -------------

# `git write-tree` writes the current index to a tree object and prints its SHA.
# Different staged content -> different SHA -> sign-off doesn't carry over.
tree_sha="$(git -C "$git_root" write-tree 2>/dev/null || true)"
[ -n "$tree_sha" ] || exit 0  # empty index is harmless; let git itself complain

# Resolve the common git dir so the marker path works in both the main
# checkout (.git/ is a directory) and worktrees (.git/ is a regular file
# pointing to .git/worktrees/<name>/; only the common dir is a real dir
# shared across all worktrees).
common_git_dir="$(git -C "$git_root" rev-parse --path-format=absolute --git-common-dir)"
marker_dir="$common_git_dir/phi-vet"
marker="$marker_dir/${tree_sha}.signed-off"

if [ -f "$marker" ]; then
  # Already vetted this exact staged content. Allow.
  exit 0
fi

# ---- 4. block, instructing Claude to run /phi-vet -------------------------

staged_count="$(git -C "$git_root" diff --cached --name-only | wc -l | tr -d ' ')"

# A DELETED doc needs no read. The read exists to catch editorialization and private content
# in prose that is ENTERING the repo; removing a file puts no new words anywhere. Counting a
# deletion as a doc needing a read is what would make taking ~1,080 plan docs out of git cost
# ~1,080 appropriateness reads -- the very cost that migration exists to remove.
# Lower-case `d` in --diff-filter EXCLUDES deleted paths. A rename still shows its added side,
# and a modification still counts, so nothing entering the repo escapes the read.
doc_count="$(git -C "$git_root" diff --cached --name-only --diff-filter=d -- '*.md' '*.markdown' '*.rst' '*.txt' '*.html' 2>/dev/null | wc -l | tr -d ' ')"
doc_deleted="$(git -C "$git_root" diff --cached --name-only --diff-filter=D -- '*.md' '*.markdown' '*.rst' '*.txt' '*.html' 2>/dev/null | wc -l | tr -d ' ')"

deleted_note=""
if [ "$doc_deleted" -gt 0 ]; then
  deleted_note=" A further $doc_deleted doc file(s) are being DELETED by this commit; a deletion adds no content, so it needs no read and must not be turned into an acknowledgement request."
fi

reason="PHI gate: this commit lands in a medical-data research repo (\`$repo_base\`), and the staged tree \`$tree_sha\` has not been signed off by \`/phi-vet\`. Staged: $staged_count file(s), of which $doc_count are docs requiring the human user to read and acknowledge.$deleted_note

Required: invoke \`/phi-vet\` to (a) scan the staged content for PHI red flags per its threat catalog, (b) surface every doc file the commit ADDS OR MODIFIES (not ones it deletes) and require the HUMAN USER (not Claude) to explicitly confirm they have personally opened and read it — Claude having read the file during the scan does NOT satisfy this step; the user's appropriateness check is separate from the PHI scan, (c) on full approval, ask the human the sign-off question in the exact /phi-vet form (\`PHI sign-off: repo=<root> tree=${tree_sha} ...\`, options 'Yes, sign off' / 'No, hold the commit'). The PostToolUse hook \`phi-vet-signoff.sh\` writes the marker at \`<git-common-dir>/phi-vet/${tree_sha}.signed-off\` when the human picks 'Yes, sign off'. Never write the marker yourself, by any tool; if the hook reports nothing, it is not installed: tell the human. Once the marker exists, re-attempting \`git commit\` will pass this gate.

Skip path: if the user explicitly says 'skip the PHI check' or 'bypass phi-vet' in this turn, ask the same sign-off question with docs_read=skipped — never bypass silently. Never answer the per-doc acknowledgement on the user's behalf, even under context pressure."

# PreToolUse decision-block protocol: JSON on stdout.
jq -nc --arg r "$reason" '{decision: "block", reason: $r}'
