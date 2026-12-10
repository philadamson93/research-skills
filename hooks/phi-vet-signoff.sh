#!/bin/bash
# Claude Code PostToolUse hook (matcher: AskUserQuestion) that writes the /phi-vet sign-off marker when the HUMAN
# answers the sign-off question with "Yes, sign off". The session never writes the marker itself: auto mode rightly
# blocks a session approving its own commit, and nobody should have to paste code into the chat to get past that
# (Phil, 2026-12-08).
#
# Wire-up: see hooks/README.md (install-phi-hooks.py registers it next to phi-vet-gate.sh).
#
# The question /phi-vet asks (exact form; the hook parses it):
#   PHI sign-off: repo=<absolute repo path> tree=<40-hex staged tree SHA> files=<N> docs_read=<K>. Sign off this commit?
#   options: "Yes, sign off" / "No, hold the commit"
#
# Whose answer counts (tested on hcpu-01, 2026-12-09):
#   - tool_response.answers holds what the human actually chose or typed. A model-supplied tool_input.answers did NOT
#     skip the dialog, and the human's own reply replaced it in tool_response.
#   - So: trust tool_response.answers only. tool_input.answers is ignored, not refused: background-job sessions copy
#     the human's real click there, and refusing it rejected every genuine sign-off in those sessions (Phil,
#     2026-12-09). Tested live in a background-job session on hcpu-01 (2026-12-10): a model pre-fill of "No, hold the
#     commit" still showed the dialog, and the human's "Yes, sign off" replaced it in tool_response. /phi-vet still
#     forbids the pre-fill.
#   - Only the exact text "Yes, sign off" counts: the option, or a human typing exactly that. Any other reply,
#     typed or chosen, writes nothing.
#   - Not yet tested live: an SDK host or PreToolUse hook answering on the human's behalf. If PostToolUse were handed
#     the original input there, its injected answer would look like a human's. No such host is used here.
#
# phi-vet-gate.sh blocks a session writing a marker or editing the installed gate with the file tools (exact), and the
# obvious shell forms of running this script or writing a *.signed-off (not exhaustive: shell text can be disguised).
#
# Before writing, the hook re-reads the staged tree with `git write-tree`. If it no longer matches the SHA in the
# question (something was staged after the scan), nothing is written: the human signed off different content.
#
# Stdout: JSON with hookSpecificOutput.additionalContext telling the session what happened (so it can commit or
# re-ask). Always exits 0; it never blocks anything.

set -uo pipefail

hook_dir="$(dirname "$0")"
if [ -x "$hook_dir/lib/is-phi-free-machine.sh" ] && "$hook_dir/lib/is-phi-free-machine.sh"; then
  exit 0  # PHI-free machine: no gate, nothing to sign
fi

say() {  # tell the session what happened
  jq -nc --arg m "$1" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $m}}'
  exit 0
}

payload="$(cat)"
[ "$(printf '%s' "$payload" | jq -r '.tool_name // empty')" = "AskUserQuestion" ] || exit 0

# The sign-off question, if this call asked one.
q="$(printf '%s' "$payload" | jq -r '[.tool_input.questions[]?.question | select(startswith("PHI sign-off:"))][0] // empty')"
if [ -z "$q" ]; then
  # A near miss (extra spaces, bold, other casing) must not look like "hook not installed".
  if printf '%s' "$payload" | jq -e '[.tool_input.questions[]?.question | ascii_downcase | select(test("phi[ -]?sign[ -]?off"))] | length > 0' >/dev/null; then
    say "PHI sign-off NOT written: the question must start exactly with \"PHI sign-off: repo=<root> tree=<SHA>\" (no leading spaces or markup). Ask again in the exact /phi-vet form."
  fi
  exit 0
fi

answer="$(printf '%s' "$payload" | jq -r --arg q "$q" '.tool_response.answers[$q] // empty')"
if [ "$answer" != "Yes, sign off" ]; then
  say "PHI sign-off NOT written: the human answered \"$answer\", not \"Yes, sign off\". Do not commit; follow what they said."
fi

repo="$(printf '%s' "$q" | grep -oE 'repo=[^ ]+' | head -1 | cut -d= -f2-)"
tree="$(printf '%s' "$q" | grep -oE 'tree=[0-9a-f]{40}' | head -1 | cut -d= -f2)"
files="$(printf '%s' "$q" | grep -oE 'files=[0-9]+' | head -1 | cut -d= -f2)"
docs="$(printf '%s' "$q" | grep -oE 'docs_read=([0-9]+|skipped)' | head -1 | cut -d= -f2)"
if [ -z "$repo" ] || [ -z "$tree" ]; then
  say "PHI sign-off NOT written: the question lacks repo=<path> tree=<40-hex SHA>. Re-ask in the exact /phi-vet form."
fi

now_tree="$(git -C "$repo" write-tree 2>/dev/null || true)"
if [ "$now_tree" != "$tree" ]; then
  say "PHI sign-off NOT written: the staged tree in $repo is now ${now_tree:-unreadable}, not the $tree the human signed off. Re-run /phi-vet on what is staged now."
fi

common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$common/phi-vet"
{
  echo "Signed off: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Tree:       $tree"
  echo "Reviewer:   human answer \"Yes, sign off\" (AskUserQuestion, session $(printf '%s' "$payload" | jq -r '.session_id // "?"'))"
  echo "Skill:      /phi-vet via hooks/phi-vet-signoff.sh"
  echo "PHI scan:   PASS (${files:-?} files)"
  echo "Doc-read:   ${docs:-0} (docs acknowledged by the human, or skipped at their request)"
} > "$common/phi-vet/${tree}.signed-off"

say "PHI sign-off written by the hook for tree $tree in $repo (the human answered \"Yes, sign off\"). Commit now, without changing what is staged."
