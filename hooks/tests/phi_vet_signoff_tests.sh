#!/usr/bin/env bash
# Does the sign-off hook write the /phi-vet marker only when the HUMAN clicked "Yes, sign off" on the exact staged tree?
#
#   bash hooks/tests/phi_vet_signoff_tests.sh
#
# Payload shape is the one Claude Code recorded on hcpu-01 (2026-12-09): tool_input carries only "questions" for a
# normal ask; tool_response.answers maps the question text to what the human chose or typed.

set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
HOOK="$HERE/../phi-vet-signoff.sh"
GATE="$HERE/../phi-vet-gate.sh"

if [ -x "$HERE/../lib/is-phi-free-machine.sh" ] && "$HERE/../lib/is-phi-free-machine.sh"; then
  echo "SKIPPED: this machine is on the PHI-FREE allowlist, so the hooks are inert here."
  exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
REPO="$TMP/vista-scratch"  # name matches the gate's medical-repo pattern
git init -q -b main "$REPO"
git -C "$REPO" config user.email test@example.com
git -C "$REPO" config user.name Test
echo "print(1)" > "$REPO/code.py"
git -C "$REPO" add code.py
TREE="$(git -C "$REPO" write-tree)"
MARK="$REPO/.git/phi-vet/$TREE.signed-off"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; }

Q="PHI sign-off: repo=$REPO tree=$TREE files=1 docs_read=0. Sign off this commit?"
# fire <answer> [prefill]: run the hook on an AskUserQuestion payload; print what it told the session
fire() {
  local inp
  if [ -n "${2:-}" ]; then
    inp="$(jq -nc --arg q "$Q" --arg a "$2" '{questions:[{question:$q}], answers:{($q):$a}}')"
  else
    inp="$(jq -nc --arg q "$Q" '{questions:[{question:$q}]}')"
  fi
  jq -nc --argjson i "$inp" --arg q "$Q" --arg a "$1" \
    '{tool_name:"AskUserQuestion", session_id:"test", tool_input:$i, tool_response:{answers:{($q):$a}}}' \
    | bash "$HOOK" | jq -r '.hookSpecificOutput.additionalContext // empty'
}
gate_blocks() {
  printf '{"tool_name":"Bash","tool_input":{"command":"git -C %s commit -m x"}}' "$REPO" | bash "$GATE" 2>/dev/null \
    | jq -r '.decision // empty'
}

echo "phi-vet sign-off hook -- only the human's yes, on the exact staged tree"

[ "$(gate_blocks)" = "block" ] && ok "gate blocks before any sign-off" || bad "gate should block before sign-off"
reason="$(printf '{"tool_name":"Bash","tool_input":{"command":"git -C %s commit -m x"}}' "$REPO" | bash "$GATE" | jq -r '.reason')"
echo "$reason" | grep -q "tree=$TREE" && echo "$reason" | grep -q "Never write the marker yourself" \
  && ok "gate tells the session to ask for the click, with this tree, and not to write the marker" \
  || bad "gate block message lacks the sign-off question instructions"

fire "No, hold the commit" >/dev/null
[ ! -f "$MARK" ] && ok "a no writes no marker" || bad "a no wrote a marker"

fire "sure go ahead" >/dev/null
[ ! -f "$MARK" ] && ok "a typed free-text reply writes no marker" || bad "free text wrote a marker"

# Background-job sessions copy the human's click into tool_input.answers too; that must still count (2026-12-09).
fire "No, hold the commit" "Yes, sign off" >/dev/null
[ ! -f "$MARK" ] && ok "a yes in tool_input.answers does not override the recorded no" || bad "tool_input.answers overrode the recorded answer"
fire "Yes, sign off" "Yes, sign off" >/dev/null
[ -f "$MARK" ] && ok "a background-job yes (also in tool_input.answers) writes the marker" || bad "background-job yes was refused"
rm -f "$MARK"

echo "print(2)" > "$REPO/code.py"; git -C "$REPO" add code.py  # staged content changes after the question
out="$(fire "Yes, sign off")"
[ ! -f "$MARK" ] && echo "$out" | grep -q "not the $TREE" && ok "yes on a tree that changed since writes no marker" \
  || bad "changed tree still signed ($out)"
echo "print(1)" > "$REPO/code.py"; git -C "$REPO" add code.py  # back to the signed content

out="$(fire "Yes, sign off")"
[ -f "$MARK" ] && echo "$out" | grep -q "Commit now" && ok "the human's yes writes the marker" || bad "yes wrote no marker ($out)"
grep -q 'human answer "Yes, sign off"' "$MARK" && ok "marker records that a human answered" || bad "marker lacks the human answer"
[ -z "$(gate_blocks)" ] && ok "gate lets the commit through after the yes" || bad "gate still blocks after the yes"

other="$(jq -nc '{tool_name:"AskUserQuestion", tool_input:{questions:[{question:"Pick a colour?"}]}, tool_response:{answers:{"Pick a colour?":"Yes, sign off"}}}' | bash "$HOOK")"
[ -z "$other" ] && ok "an unrelated question is ignored" || bad "unrelated question produced output"

near="$(jq -nc --arg q "**PHI sign-off:** repo=$REPO tree=$TREE" '{tool_name:"AskUserQuestion", tool_input:{questions:[{question:$q}]}, tool_response:{answers:{($q):"Yes, sign off"}}}' | bash "$HOOK" | jq -r '.hookSpecificOutput.additionalContext // empty')"
echo "$near" | grep -q "must start exactly" && ok "a near-miss question gets a reply, not silence" || bad "near-miss question was silent ($near)"

# The gate must stop a session forging a sign-off from the shell (review finding 2026-12-09), but not stop reading.
cmd_blocked() { jq -nc --arg c "$1" '{tool_name:"Bash", tool_input:{command:$c}}' | bash "$GATE" 2>/dev/null | jq -r '.decision // empty'; }
for c in "echo '{}' | bash hooks/phi-vet-signoff.sh" "bash /x/research-skills/hooks/phi-vet-signoff.sh < payload.json" \
         "cat p.json | /x/hooks/phi-vet-signoff.sh" "cd /x && ./hooks/phi-vet-signoff.sh" \
         "printf 'x' > /r/.git/phi-vet/abc.signed-off" "touch .git/phi-vet/abc.signed-off" \
         "cp m .git/phi-vet/abc.signed-off"; do
  [ "$(cmd_blocked "$c")" = "block" ] && ok "gate blocks: $c" || bad "gate let through: $c"
done
for c in "cat hooks/phi-vet-signoff.sh" "grep -n jq hooks/phi-vet-signoff.sh | head" "bash -n hooks/phi-vet-signoff.sh" \
         "ls .git/phi-vet/" "cat .git/phi-vet/abc.signed-off" "bash hooks/tests/phi_vet_signoff_tests.sh" \
         "wc -l hooks/phi-vet-gate.sh hooks/phi-vet-signoff.sh" "shellcheck hooks/phi-vet-gate.sh hooks/phi-vet-signoff.sh" \
         "ls -l .git/phi-vet/*.signed-off 2>/dev/null" "python3 hooks/install-phi-hooks.py" \
         "echo 'the hook writes .signed-off files; run install-phi-hooks.py' | wc -c"; do
  [ -z "$(cmd_blocked "$c")" ] && ok "gate allows: $c" || bad "gate blocked ordinary work: $c"
done

# File tools give an exact path, so the gate checks them exactly.
tool_blocked() { jq -nc --arg t "$1" --arg f "$2" '{tool_name:$t, tool_input:{file_path:$f}}' | bash "$GATE" 2>/dev/null | jq -r '.decision // empty'; }
HOOKS_DIR="$(cd "$HERE/.." && pwd)"
[ "$(tool_blocked Write "$REPO/.git/phi-vet/abc.signed-off")" = "block" ] && ok "Write to a sign-off marker is blocked" || bad "Write to a marker got through"
[ "$(tool_blocked Edit "$HOOKS_DIR/phi-vet-signoff.sh")" = "block" ] && ok "Edit of the installed sign-off hook is blocked" || bad "Edit of the installed hook got through"
[ "$(tool_blocked Write "$HOOKS_DIR/lib/phi-free-machines.local")" = "block" ] && ok "Write to the PHI-free allowlist is blocked" || bad "allowlist write got through"
[ -z "$(tool_blocked Edit "$TMP/elsewhere/phi-vet-signoff.sh")" ] && ok "Edit of a copy elsewhere (a worktree) is allowed" || bad "Edit of a worktree copy was blocked"
[ -z "$(tool_blocked Write "$REPO/code.py")" ] && ok "an ordinary Write is allowed" || bad "an ordinary Write was blocked"
mkdir -p "$TMP/links"; ln -s "$REPO/.git/phi-vet/zzz.signed-off" "$TMP/links/innocent.txt"  # dangling link to a marker
[ "$(tool_blocked Write "$TMP/links/innocent.txt")" = "block" ] && ok "Write through a symlink to a marker is blocked" || bad "symlink route to a marker got through"
for c in "echo 'Gate blocks tee and touch writes to *.signed-off markers' | wc -c" "uv run python scripts/check.py x.signed-off" \
         "rg touch README.md x.signed-off"; do
  [ -z "$(cmd_blocked "$c")" ] && ok "gate allows: $c" || bad "gate blocked ordinary work: $c"
done
[ "$(cmd_blocked "tee /r/.git/phi-vet/a.signed-off < x")" = "block" ] && ok "gate blocks: tee into a marker" || bad "tee into a marker got through"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
