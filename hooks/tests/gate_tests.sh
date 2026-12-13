#!/bin/bash
# Table-driven regression suite for the guardrail hooks. Part of the landing gate
# (see hooks/README.md). Run from anywhere:
#
#     bash hooks/tests/gate_tests.sh
#
# IMPORTANT: invoke it as `bash <this-file>` — never paste the test payloads onto
# a command line, or the LIVE mnt-delete/provision gates will trip on them.
#
# Exit 0 iff every assertion passes; nonzero (with a FAIL list) otherwise.
set -uo pipefail

HOOKS_DIR="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
# MNT_GATE_UNDER_TEST lets you run the suite against a work copy before it goes
# live (the gate runs straight from this checkout for every session). Keep the
# copy in hooks/ (e.g. hooks/mnt-delete-gate.wip.sh): it sources lib/ next to it.
MNT="${MNT_GATE_UNDER_TEST:-$HOOKS_DIR/mnt-delete-gate.sh}"
PROV="$HOOKS_DIR/provision-gate.sh"
REINJECT="$HOOKS_DIR/post-compact-reinject.sh"
PRECOMPACT="$HOOKS_DIR/precompact-wrapup-nudge.sh"

pass=0; fail=0; fails=()

# decision <hook> <command-string>  -> echoes "deny", "ask", or "silent"
decision() {
  local hook="$1" cmd="$2" out
  out="$(jq -nc --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}' | "$hook" 2>/dev/null)" || { echo error; return; }
  if   printf '%s' "$out" | grep -q '"permissionDecision":"deny"'; then echo deny
  elif printf '%s' "$out" | grep -q '"permissionDecision":"ask"';  then echo ask
  else echo silent; fi
}

# expect_bash <hook> <ask|silent> <label> <command>
expect_bash() {
  local hook="$1" want="$2" label="$3" cmd="$4" got
  got="$(decision "$hook" "$cmd")"
  if [ "$got" = "$want" ]; then pass=$((pass+1)); printf '  PASS [%-6s] %s\n' "$got" "$label"
  else fail=$((fail+1)); fails+=("$label (want=$want got=$got)"); printf '  FAIL want=%-6s got=%-6s %s\n' "$want" "$got" "$label"; fi
}

# expect_cwd <hook> <deny|ask|silent> <label> <command> <cwd>
# Like expect_bash but supplies the event's .cwd, so relative-path resolution
# (realpath against the tool's working directory) is exercised.
expect_cwd() {
  local hook="$1" want="$2" label="$3" cmd="$4" cwdv="$5" out got
  if ! out="$(jq -nc --arg c "$cmd" --arg w "$cwdv" '{tool_name:"Bash",tool_input:{command:$c},cwd:$w}' | "$hook" 2>/dev/null)"; then got=error
  elif printf '%s' "$out" | grep -q '"permissionDecision":"deny"'; then got=deny
  elif printf '%s' "$out" | grep -q '"permissionDecision":"ask"';  then got=ask
  else got=silent; fi
  if [ "$got" = "$want" ]; then pass=$((pass+1)); printf '  PASS [%-6s] %s\n' "$got" "$label"
  else fail=$((fail+1)); fails+=("$label (want=$want got=$got)"); printf '  FAIL want=%-6s got=%-6s %s\n' "$want" "$got" "$label"; fi
}

# expect_raw <hook> <ask|silent> <label> <raw-json-stdin>
expect_raw() {
  local hook="$1" want="$2" label="$3" json="$4" out got
  out="$(printf '%s' "$json" | "$hook" 2>/dev/null)"
  if printf '%s' "$out" | grep -q '"permissionDecision":"ask"'; then got=ask; else got=silent; fi
  if [ "$got" = "$want" ]; then pass=$((pass+1)); printf '  PASS [%-6s] %s\n' "$got" "$label"
  else fail=$((fail+1)); fails+=("$label (want=$want got=$got)"); printf '  FAIL want=%-6s got=%-6s %s\n' "$want" "$got" "$label"; fi
}

# expect_stdout <hook> <present|absent> <needle> <label> <raw-json-stdin>
expect_stdout() {
  local hook="$1" mode="$2" needle="$3" label="$4" json="$5" out got
  out="$(printf '%s' "$json" | "$hook" 2>/dev/null)"
  if printf '%s' "$out" | grep -q -- "$needle"; then got=present; else got=absent; fi
  if [ "$got" = "$mode" ]; then pass=$((pass+1)); printf '  PASS [%-7s] %s\n' "$got" "$label"
  else fail=$((fail+1)); fails+=("$label (want=$mode got=$got)"); printf '  FAIL want=%-7s got=%-7s %s\n' "$mode" "$got" "$label"; fi
}

echo "== mnt-delete-gate: real destructive /mnt -> ask =="
expect_bash "$MNT" ask    "rm -rf /mnt"                       'rm -rf /mnt/su-vista/x'
expect_bash "$MNT" ask    "quoted /mnt path w/ space"         'rm -rf "/mnt/su vista/x"'
expect_bash "$MNT" ask    "find /mnt -delete"                 'find /mnt/x -type f -delete'
expect_bash "$MNT" ask    "rsync --delete into /mnt"          'rsync -a --delete src/ /mnt/dst/'
expect_bash "$MNT" ask    "gsutil rm /mnt"                    'gsutil rm /mnt/bucket/f'
expect_bash "$MNT" ask    "dd of=/mnt"                        'dd if=/dev/zero of=/mnt/x bs=1M'
expect_bash "$MNT" ask    "rmdir /mnt (NEW)"                  'rmdir /mnt/empty'
expect_bash "$MNT" ask    "mv OUT of /mnt (NEW)"              'mv /mnt/x /tmp/x'
expect_bash "$MNT" ask    "redirect-overwrite > /mnt (NEW)"   ': > /mnt/x'
expect_bash "$MNT" ask    "heredoc THEN rm /mnt (regr fix)"   $'cat <<EOF\nhi\nEOF\nrm -rf /mnt/x'
expect_bash "$MNT" ask    "here-string THEN rm /mnt"          $'read x <<< y\nrm -rf /mnt/x'

echo "== mnt-delete-gate: benign -> silent =="
expect_bash "$MNT" silent "ls /mnt (read)"                    'ls -la /mnt'
expect_bash "$MNT" silent "rm elsewhere (no /mnt)"            'rm -rf ~/code/scratch'
expect_bash "$MNT" silent "/mntx not a token"                 'rm -rf /mntx/foo'
expect_bash "$MNT" silent "read FROM /mnt to /tmp"            'cat /mnt/a > /tmp/b'
expect_bash "$MNT" silent "append >> /mnt (not truncate)"     'echo x >> /mnt/log'
expect_bash "$MNT" silent "heredoc body MENTIONS rm /mnt"     $'codex exec - <<PROMPT\nreview: rm -rf /mnt/x; find /mnt -delete\nPROMPT'

echo "== provision-gate: real provisioning -> ask =="
expect_bash "$PROV" ask    "disks create --size"             'gcloud compute disks create foo --size=1500GB'
expect_bash "$PROV" ask    "instances create"               'gcloud compute instances create vm1 --machine-type=n1-standard-8'
expect_bash "$PROV" ask    "disks resize"                   'gcloud compute disks resize foo --size=2000GB'
expect_bash "$PROV" ask    "gcloud beta ... create (NEW)"   'gcloud beta compute instances create vm'
expect_bash "$PROV" ask    "gcloud --project ... (NEW)"     'gcloud --project p compute instances create vm'
expect_bash "$PROV" ask    "gsutil -m mb (NEW)"             'gsutil -m mb gs://new'
expect_bash "$PROV" ask    "terraform -chdir apply (NEW)"   'terraform -chdir=infra apply'
expect_bash "$PROV" ask    "terraform apply"                'terraform apply -auto-approve'
expect_bash "$PROV" ask    "gsutil mb"                      'gsutil mb gs://newbucket'
expect_bash "$PROV" ask    "help-decoy before apply (fix)" 'echo --help && terraform apply'
expect_bash "$PROV" ask    "apply THEN unrelated --help"   'terraform apply && echo --help'
expect_bash "$PROV" ask    "heredoc THEN terraform apply"  $'cat <<EOF\nx\nEOF\nterraform apply'

echo "== provision-gate: benign -> silent =="
expect_bash "$PROV" silent "instances list"                 'gcloud compute instances list'
expect_bash "$PROV" silent "terraform plan"                 'terraform plan'
expect_bash "$PROV" silent "disks create --help (scoped)"  'gcloud compute disks create --help'
expect_bash "$PROV" silent "instances create --dry-run"    'gcloud compute instances create vm --dry-run'
expect_bash "$PROV" silent "heredoc body MENTIONS create"  $'codex exec - <<PROMPT\nex: gcloud compute disks create foo\nPROMPT'

echo "== mnt-delete-gate: protected bucket root -> DENY =="
expect_bash "$MNT" deny   "rm whole mount root"              'rm -rf /mnt/su-vista-uscentral1'
expect_bash "$MNT" deny   "rm ro mount root"                 'rm -rf /mnt/su-vista-hot'
expect_bash "$MNT" deny   "rm /mnt itself"                   'rm -rf /mnt'
expect_bash "$MNT" deny   "mount root w/ trailing slash"     'rm -rf /mnt/su-vista-uscentral1/'

echo "== mnt-delete-gate: write-zone deletes -> silent (PASS) =="
ZP=/mnt/su-vista-uscentral1/chaudhari_lab/phil
expect_bash "$MNT" silent "delete in planning/"             "rm -rf $ZP/planning/boards/old.md"
expect_bash "$MNT" silent "delete in session-docs/"         "rm -rf $ZP/session-docs/note.md"
expect_bash "$MNT" silent "delete in plan-explainers/"      "rm -rf $ZP/plan-explainers/x.html"
expect_bash "$MNT" silent "delete in a tmp/ dir"            'rm -rf /mnt/su-vista-uscentral1/chaudhari_lab/tmp/scratch'
expect_bash "$MNT" ask    "delete on mount OUTSIDE a zone"  "rm -rf $ZP/reports/x"

echo "== mnt-delete-gate: target-bound (no longer nags on safe direction) =="
# These were false positives under the old whole-string co-occurrence gate. The
# target-bound gate resolves the destructive verb's actual argument, so a delete
# aimed off-mount is silent even when a sibling subcommand touches /mnt.
expect_bash "$MNT" silent "rm /tmp AND unrelated ls /mnt"   'rm -rf /tmp/x && ls /mnt'
expect_bash "$MNT" silent "mkdir /mnt zone AND rm /tmp"     'mkdir -p /mnt/su-vista-uscentral1/chaudhari_lab/phil/planning/boards && rm -rf /tmp/scratch'
expect_bash "$MNT" silent "mv INTO /mnt (dest, additive)"   'mv /tmp/x /mnt/'

echo "== mnt-delete-gate: symlink resolving onto /mnt (realpath, old gate MISSED) =="
# The old string-match gate waved these through: the command has no literal /mnt
# token, but the target resolves onto the mount through a symlink.
symd="$(mktemp -d)"
ln -s /mnt/su-vista-uscentral1/chaudhari_lab/phil/reports    "$symd/plans_link"
ln -s /mnt/su-vista-uscentral1/chaudhari_lab/phil/planning   "$symd/zone_link"
expect_bash "$MNT" ask    "rm -rf through symlink onto /mnt" "rm -rf $symd/plans_link"
expect_bash "$MNT" ask    "rm a child BELOW a symlink onto /mnt" "rm -rf $symd/plans_link/sub"
expect_bash "$MNT" ask    "rm a whole repo plan tree via zone symlink" "rm -rf $symd/zone_link/x"
expect_bash "$MNT" silent "rm ONE plan doc via zone symlink" "rm -rf $symd/zone_link/x/one-old-plan.md"
rm -rf "$symd"

echo "== mnt-delete-gate: planning tree is NOT blanket-PASS (docs/plans is a symlink now) =="
# Before 2026-09-18 the whole planning zone was allow-listed, so a delete that resolved into it
# passed silently. Once a repo's docs/plans became a symlink to planning/<repo>, that made
# `rm -rf docs/plans/` -- the catastrophe this gate exists to stop -- silent. Verified
# 2026-09-14 that the command really does destroy the tree (four files gone).
PLN=/mnt/su-vista-uscentral1/chaudhari_lab/phil/planning
expect_bash "$MNT" ask    "wipe the ENTIRE planning tree"    "rm -rf $PLN"
expect_bash "$MNT" ask    "wipe one repo's plan history"     "rm -rf $PLN/vista_bench"
expect_bash "$MNT" ask    "wipe a repo plan tree, trailing /" "rm -rf $PLN/vista_bench/"
expect_bash "$MNT" silent "delete ONE superseded plan"       "rm $PLN/vista_bench/old-plan.md"
expect_bash "$MNT" silent "delete one review doc"            "rm -rf $PLN/vista_bench/reviews/x.md"
expect_bash "$MNT" silent "boards and programs still routine" "rm $PLN/boards/old.md"

# The whole point: the same delete written through a repo checkout's symlink.
lnkd="$(mktemp -d)"; mkdir -p "$lnkd/docs"
ln -s "$PLN/vista_bench" "$lnkd/docs/plans"
expect_cwd  "$MNT" ask    "rm -rf docs/plans/ from inside a migrated repo" 'rm -rf docs/plans/' "$lnkd"
expect_cwd  "$MNT" silent "rm one plan from inside a migrated repo" 'rm docs/plans/old-plan.md' "$lnkd"
rm -rf "$lnkd"

echo "== mnt-delete-gate: destructive verb, target unparseable -> ask (fail closed) =="
# Codex audit caught these going SILENT under the first rewrite: a wrapper or a
# control token hides the verb from a naive scan, or the verb has no argument the
# scanner can bind. The fix equates "destructive verb, no parseable target" with
# "unsafe" -> ask, never silent.
RP=/mnt/su-vista-uscentral1/chaudhari_lab/phil/reports/x
expect_bash "$MNT" ask    "sudo -u root rm on mount"        "sudo -u root rm -rf $RP"
expect_bash "$MNT" ask    "sudo rm on mount"                "sudo rm -rf $RP"
expect_bash "$MNT" ask    "timeout N rm on mount"           "timeout 30 rm -rf $RP"
expect_bash "$MNT" ask    "negated ! rm on mount"           "! rm -rf $RP"
expect_bash "$MNT" ask    "grouped ( rm ) on mount"         "( rm -rf $RP )"
expect_bash "$MNT" ask    "mv -t OUT of mount"              "mv -t /tmp $RP"
expect_bash "$MNT" ask    "mv --target-directory= OUT"      "mv --target-directory=/tmp $RP"
expect_bash "$MNT" ask    "find -L ... -delete on mount"    'find -L /mnt/su-vista-uscentral1/chaudhari_lab/phil/reports -delete'
expect_bash "$MNT" ask    "multi-redirect, mount first"     ": > $RP > /tmp/out"

echo "== mnt-delete-gate: verb-anchored, so incidental mentions stay silent =="
# The scanner binds destructiveness to a verb in command position, not to the
# string "rm" appearing anywhere. These must NOT nag.
expect_bash "$MNT" silent "commit -m mentions rm"           'git commit -m "rm old files"'
expect_bash "$MNT" silent "grep -r rm as an argument"       'grep -r rm .'
expect_bash "$MNT" silent "dd reads FROM mount (no of=)"    'dd if=/mnt/su-vista-uscentral1/x of=/tmp/y'
expect_bash "$MNT" silent "find on mount, no -delete"       'find /mnt/su-vista-uscentral1 -name x'

echo "== mnt-delete-gate: plan's second exact no-nag example =="
expect_bash "$MNT" silent "cp INTO mount THEN rm scratch"   'cp x /mnt/su-vista-uscentral1/chaudhari_lab/phil/planning/ && rm scratch.txt'

echo "== mnt-delete-gate: an unapproved tmp segment is NOT a write-zone -> ask =="
# Only the explicitly-listed tmp roots pass. A 'tmp' segment anywhere else on the
# mount still asks (the first rewrite auto-passed any path with a tmp segment).
expect_bash "$MNT" ask    "deep .../production/tmp/ delete"  'rm -rf /mnt/su-vista-uscentral1/vistabench/production/tmp/checkpoints'

echo "== mnt-delete-gate: /mnt/localssd is local scratch, not the bucket =="
expect_bash "$MNT" silent "rm -rf job dirs on local SSD"      'rm -rf /mnt/localssd/torso192_regions /mnt/localssd/torso192_regions_smoke'
expect_bash "$MNT" ask    "find -delete on local SSD (find not allowlisted)" 'find /mnt/localssd/cache -name "*.pt" -delete'
expect_bash "$MNT" ask    "redirect onto local SSD (echo/> not allowlisted)" 'echo x > /mnt/localssd/job/marker.txt'
expect_bash "$MNT" ask    "glob inside a job dir (could follow a link)" 'rm -f /mnt/localssd/job/*.pt'
expect_bash "$MNT" ask    "glob dir + trailing slash via link" 'rm -rf /mnt/localssd/c3d_cache/*/'
expect_bash "$MNT" ask    "find on a globbed link dir"        'find /mnt/localssd/c3d_cache/l*/ -delete'
expect_bash "$MNT" ask    "overwrite through a globbed link"  'echo > /mnt/localssd/c3d_cache/link*'
expect_bash "$MNT" ask    "truncate a glob"                   'truncate -s0 /mnt/localssd/c3d_cache/*'
expect_bash "$MNT" ask    "rsync into a globbed dir"          'rsync -a --delete src/ /mnt/localssd/c3d_cache/l*/'
expect_bash "$MNT" ask    "glob then .. through a link"       'rm -rf /mnt/localssd/l*/../x'
expect_bash "$MNT" ask    "unset variable empties the SSD"    'rm -rf /mnt/localssd/$JOB_DIR'
expect_bash "$MNT" ask    "braced variable, quoted"           'rm -rf "/mnt/localssd/${CACHE}/"'
expect_bash "$MNT" ask    "command substitution"              'rm -rf /mnt/localssd/$(cat dir.txt)'
expect_bash "$MNT" ask    "backtick substitution"             'rm -rf /mnt/localssd/`cat dir.txt`'
expect_bash "$MNT" ask    "brace expansion into the bucket"   'rm -rf /mnt/localssd/{x,../su-vista-uscentral1}'
expect_bash "$MNT" ask    "brace expansion to the SSD root"   'rm -rf /mnt/localssd/{x,}'
expect_cwd  "$MNT" ask    "cd into bucket, relative rm (cwd on SSD)" 'cd /mnt/su-vista-uscentral1/chaudhari_lab && rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "pushd then relative rm (cwd on SSD)" 'pushd /mnt/su-vista-uscentral1/x && rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "absolute SSD path after a cd (cd excluded)"      'cd /tmp && rm -rf /mnt/localssd/job/old' '/mnt/localssd/job'
expect_bash "$MNT" ask    "rsync -a --delete into local SSD (rsync excluded)"  'rsync -a --delete src/ /mnt/localssd/job/'
expect_cwd  "$MNT" ask    "relative rm, CWD on local SSD (only absolute passes)" 'rm -rf old' '/mnt/localssd/job'
expect_bash "$MNT" ask    "unbalanced quote + SSD glob (no self-expansion)" 'rm -rf /mnt/localssd/* "x\"y"'
expect_cwd  "$MNT" ask    "env -C into bucket, relative rm"   'env -C /mnt/su-vista-uscentral1/chaudhari_lab rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "env --chdir= into bucket"          'env --chdir=/mnt/su-vista-uscentral1/chaudhari_lab rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "sudo -D into bucket"               'sudo -D /mnt/su-vista-uscentral1/chaudhari_lab rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "popd then relative rm"             'popd && rm -rf results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "~- (OLDPWD) target"                'rm -rf ~-/results' '/mnt/localssd/job'
expect_cwd  "$MNT" ask    "bare ~ target"                     'rm -rf ~' '/mnt/localssd/job'
# The exemption is whole-command: an SSD operand must not let another operand ride along.
expect_bash "$MNT" ask    "mv SSD file over a bucket file"    'mv /mnt/localssd/job/results.csv /mnt/su-vista-uscentral1/chaudhari_lab/phil/results.csv'
expect_bash "$MNT" ask    "mv -t bucket dir from SSD"         'mv -t /mnt/su-vista-uscentral1/chaudhari_lab/phil /mnt/localssd/job/results.csv'
expect_bash "$MNT" ask    "mv SSD file to an off-mount path"  'mv /mnt/localssd/job/out ~/link_to_bucket/'
expect_bash "$MNT" ask    "rsync dest hidden by trailing --log-file" 'rsync -a --delete /mnt/localssd/empty/ /mnt/su-vista-uscentral1/chaudhari_lab/phil/ --log-file /mnt/localssd/sync.log'
expect_bash "$MNT" ask    "rsync empties SSD, trailing option" 'rsync -a --delete /mnt/localssd/empty/ /mnt/localssd/ --log-file /mnt/localssd/sync.log'
expect_bash "$MNT" ask    "xargs appends a bucket path"       'echo /mnt/su-vista-uscentral1/chaudhari_lab/phil | xargs rm -rf /mnt/localssd/job/old'
expect_bash "$MNT" ask    "xargs -I% replacement"             'cat dirs.txt | xargs -I% rm -rf /mnt/localssd/%'
expect_bash "$MNT" ask    "link made mid-command, then rm"    'ln -s /mnt/su-vista-uscentral1/chaudhari_lab /mnt/localssd/lnk && rm -rf /mnt/localssd/lnk/phil'
expect_bash "$MNT" ask    "extglob negation"                  'rm -rf /mnt/localssd/!(keep)'
expect_bash "$MNT" ask    "shopt extglob then delete"         $'shopt -s extglob\nrm -rf /mnt/localssd/job/old'
expect_bash "$MNT" ask    "cp to bucket alongside SSD rm"     'cp /mnt/localssd/x /mnt/su-vista-uscentral1/chaudhari_lab/phil/x && rm /mnt/localssd/x'
expect_bash "$MNT" ask    ">| clobber into bucket alongside SSD rm" 'rm -rf /mnt/localssd/x >| /mnt/su-vista-uscentral1/chaudhari_lab/phil/y'
expect_bash "$MNT" ask    "SSD rm plus an off-mount rm"       'rm -rf /mnt/localssd/x ./build'
expect_bash "$MNT" ask    "dd onto SSD (dd excluded)"         'dd if=/dev/zero of=/mnt/localssd/x'
expect_bash "$MNT" ask    "sudo wrapper"                      'sudo rm -rf /mnt/localssd/x'
expect_bash "$MNT" silent "SSD rm with 2>/dev/null"           'rm -rf /mnt/localssd/job/old 2>/dev/null'
expect_cwd  "$MNT" silent "SSD rm 2>/dev/null, cwd on the SSD" 'rm -rf /mnt/localssd/job 2>/dev/null' '/mnt/localssd'
expect_cwd  "$MNT" silent "SSD rm >/dev/null, cwd in bucket"  'rm -rf /mnt/localssd/job >/dev/null' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" silent "SSD rm 2>&1, cwd on the SSD"       'rm -rf /mnt/localssd/job 2>&1' '/mnt/localssd/job2'
expect_bash "$MNT" silent "literal SSD path with + and @"     'rm -rf /mnt/localssd/run+retry /mnt/localssd/user@host'
expect_bash "$MNT" ask    "mkdir is not allowlisted"          'mkdir -p /mnt/localssd/link/x && rm -rf /mnt/localssd/job'
# The fallback expands globs against the real filesystem, so this needs the bucket mounted.
if [ -d /mnt/su-vista-uscentral1 ]; then
  expect_bash "$MNT" deny "fallback still expands /m* to a bucket root" "rm -rf /m*/su-vista-uscentral1 \$'it\\'s'"
else
  echo "  SKIP (bucket not mounted) fallback glob-expansion test"
fi
expect_cwd  "$MNT" silent "redirect word before ; (cwd on SSD)" 'rm -rf /mnt/localssd/job 2>/dev/null; ls /mnt/localssd' '/mnt/localssd'
expect_cwd  "$MNT" silent "redirect word with a tab (cwd on SSD)" $'rm -rf /mnt/localssd/job\t2>/dev/null' '/mnt/localssd'
expect_bash "$MNT" silent "rm -rf -- literal SSD path"        'rm -rf -- /mnt/localssd/job'
expect_cwd  "$MNT" ask    "dash-named file after -- (cwd in bucket)" 'rm -rf -- /mnt/localssd/x -results' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "-- then an option-looking file"    'rm -rf /mnt/localssd/x -- --checkpoints' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_bash "$MNT" ask    "rmdir -p is not allowlisted"       'rmdir -p /mnt/localssd/job/sub'
expect_bash "$MNT" ask    "rmdir --parents is not allowlisted" 'rmdir --parents /mnt/localssd/job/sub'
expect_bash "$MNT" silent "plain rmdir of a literal SSD dir"  'rmdir /mnt/localssd/job/sub'
expect_bash "$MNT" ask    "rsync --del alias into the bucket" 'rsync -a --del src/ /mnt/su-vista-uscentral1/chaudhari_lab/phil/x/'
expect_bash "$MNT" ask    "rsync --del + --keep-dirlinks on SSD" 'rsync -a --del --keep-dirlinks src/ /mnt/localssd/job/'
expect_cwd  "$MNT" ask    "rsync -K --delete OFF the mount asks (follow rule alone)" 'rsync -aK --delete src/ ./dst/' '/tmp'
expect_cwd  "$MNT" silent "rsync --delete off the mount, no follow" 'rsync -a --delete src/ ./dst/' '/tmp'
expect_cwd  "$MNT" deny   "rsync --del to bucket root, trailing 2>&1" 'rsync -a --del src/ /mnt/su-vista-uscentral1/ 2>&1' '/tmp'
expect_cwd  "$MNT" deny   "rsync --delete to bucket root, 2>/dev/null" 'rsync -a --delete src/ /mnt/su-vista-uscentral1 2>/dev/null' '/tmp'
expect_cwd  "$MNT" deny   "rsync -K --delete to bucket root, 2>&1" 'rsync -aK --delete src/ /mnt/su-vista-uscentral1/ 2>&1' '/tmp'
expect_cwd  "$MNT" ask    "rsync --delete, redirect glued to dest" 'rsync -a --delete src/ /mnt/su-vista-uscentral1/chaudhari_lab/phil/x/2>&1' '/tmp'
expect_cwd  "$MNT" silent "rsync --delete off mount, 2>&1 (control)" 'rsync -a --delete src/ ./dst/ 2>&1' '/tmp'
expect_cwd  "$MNT" ask    "rsync --delete into a dir NAMED 2>&1 in the bucket" "rsync -a --delete /tmp/src/ '2>&1'" '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "backup FROM bucket root, redirect glued to local dest" 'rsync -a --delete /mnt/su-vista-uscentral1/ /tmp/backup/2>&1' '/tmp'
expect_cwd  "$MNT" deny   "rsync --delete to bucket root, > /tmp/log"   'rsync -a --delete src/ /mnt/su-vista-uscentral1 > /tmp/log' '/tmp'
expect_cwd  "$MNT" deny   "rsync --delete to bucket root, >/tmp/log"    'rsync -a --delete src/ /mnt/su-vista-uscentral1 >/tmp/log' '/tmp'
expect_cwd  "$MNT" deny   "rsync --delete to bucket root, >> log 2>&1"  'rsync -a --delete src/ /mnt/su-vista-uscentral1 >> /tmp/log 2>&1' '/tmp'
expect_cwd  "$MNT" silent "rsync --delete off mount, > /tmp/log (control)" 'rsync -a --delete src/ ./dst/ > /tmp/log' '/tmp'
expect_bash "$MNT" silent "rmdir --ignore-fail-on-non-empty on the SSD" 'rmdir --ignore-fail-on-non-empty /mnt/localssd/job/sub'
expect_bash "$MNT" ask    "rmdir -vp (bundled -p) still asks"            'rmdir -vp /mnt/localssd/job/sub'
expect_bash "$MNT" silent "rsync --delay-updates is not a delete" 'rsync -a --delay-updates --ignore-existing src/ /mnt/su-vista-uscentral1/'
expect_cwd  "$MNT" ask    "rsync --delete with trailing 2>/dev/null, cwd in bucket" 'rsync -a --delete src/ results 2>/dev/null' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "rm -- -dashfile 2>/dev/null, cwd in bucket" 'rm -f -- -results.csv 2>/dev/null' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "rm -- -dashfile, cwd in bucket (old gap)" 'rm -f -- -results.csv' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "rm -- -dashfile off the mount (as HEAD: asks)" 'rm -f -- -build.log' '/tmp'
expect_cwd  "$MNT" ask    "env -C/<bucket> attached, rm -- -dashfile" 'env -C/mnt/su-vista-uscentral1/project rm -f -- -results.csv' '/tmp'
expect_cwd  "$MNT" ask    "redirect word, no SSD path, mv into cwd (bucket)" 'rm -f /tmp/obsolete 2>/dev/null && mv /tmp/replacement results.csv' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "cd into bucket, rm -- -dashfile"   'cd /mnt/su-vista-uscentral1/chaudhari_lab/phil && rm -f -- -results.csv' '/tmp'
expect_cwd  "$MNT" ask    "cd into bucket, rm ../x 2>/dev/null (cwd /mnt)" 'cd /mnt/su-vista-uscentral1/chaudhari_lab && rm -f ../results.csv 2>/dev/null' '/mnt'
expect_cwd  "$MNT" silent "cd off mount, plain rm stays silent" 'cd /tmp/build && rm -rf out' '/tmp'
expect_cwd  "$MNT" ask    "quoted file named 2>&1 is a real target" "rm -rf '2>&1' && ls 2>&1" '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
# Review 4 bypasses of a blocklist (path-prefixed verbs, /mnt/localssd/.. hiding a bucket path,
# unparsed relative deletes with cwd in the bucket). The exemption is now an allowlist.
expect_bash "$MNT" ask    "/bin/ln link mid-command then rm"  '/bin/ln -s ../su-vista-uscentral1/chaudhari_lab /mnt/localssd/lnk && rm -rf /mnt/localssd/lnk/phil'
expect_bash "$MNT" ask    "/usr/bin/rsync trailing option"    '/usr/bin/rsync -a --delete /mnt/localssd/empty/ /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil/ --log-file /mnt/localssd/sync.log'
expect_bash "$MNT" ask    "/bin/mv into bucket via SSD/.."    '/bin/mv /mnt/localssd/job/results.csv /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil/results.csv'
expect_bash "$MNT" ask    "/bin/bash -c alongside SSD rm"     "/bin/bash -c 'rm -rf /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil' ; rm /mnt/localssd/job/x"
expect_bash "$MNT" ask    "tee via SSD/.. into bucket"        'rm -f /mnt/localssd/job/x; echo | /usr/bin/tee /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil/results.csv'
expect_bash "$MNT" ask    "sed -i via SSD/.. into bucket"     'rm -f /mnt/localssd/job/x; sed -i d /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil/results.csv'
expect_cwd  "$MNT" ask    "python rmtree, cwd in bucket"      "rm -f /mnt/localssd/job/x; python3 -c 'import shutil; shutil.rmtree(\"results\")'" '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "find -exec rm, cwd in bucket"      'rm -f /mnt/localssd/job/x; find . -name results -exec rm -rf {} +' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_bash "$MNT" ask    "escaped verb"                      'rm -f /mnt/localssd/job/x; m\v /mnt/localssd/a /tmp/b'
expect_bash "$MNT" ask    "SSD path with a . component"       'rm -rf /mnt/localssd/./job'
expect_bash "$MNT" silent "overnight shape: ls/du then rm"    'ls -la /mnt/localssd/ && du -sh /mnt/localssd/torso192_regions /mnt/localssd/torso192_regions_smoke; rm -rf /mnt/localssd/torso192_regions /mnt/localssd/torso192_regions_smoke'
# Review 5: redirects only as whole words; link-following deletes keep their DENY.
expect_cwd  "$MNT" ask    "glued 2>&1 writes a file in cwd"   'rm -rf /mnt/localssd/job2>&1-rf' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "glued 2>&1 after ls"               'ls /mnt/localssd/job2>&1-results && rm -rf /mnt/localssd/job' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "glued 2>&1 on the verb"            'du2>&1-a /mnt/localssd/x; rm /mnt/localssd/y' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_bash "$MNT" ask    "glued >/dev/null suffix"           'rm -rf /mnt/localssd/job>/dev/nullX'
expect_bash "$MNT" silent "whole-word 2>&1 is fine"           'rm -rf /mnt/localssd/job 2>&1'
# Commit review (Codex): under POSIXLY_CORRECT a dash word after the first path is a
# file in cwd, so options must come before every path.
expect_cwd  "$MNT" ask    "option after an SSD path (POSIXLY_CORRECT)" 'rm -r /mnt/localssd/job -f' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_cwd  "$MNT" ask    "option after an SSD path, second command"   'ls /mnt/localssd; rm /mnt/localssd/a -rf' '/mnt/su-vista-uscentral1/chaudhari_lab/phil'
expect_bash "$MNT" silent "options first, several SSD paths (control)" 'rm -rf /mnt/localssd/a /mnt/localssd/b'
expect_bash "$MNT" silent "ls with options then an SSD path (control)" 'ls -la /mnt/localssd/job'
expect_bash "$MNT" deny   "find -L on a bucket root still denies" 'find -L /mnt/su-vista-uscentral1 -delete'
expect_bash "$MNT" deny   "find -follow on /mnt still denies" 'find /mnt -follow -delete'
expect_bash "$MNT" deny   "rsync -aL --delete bucket root denies" 'rsync -aL --delete src/ /mnt/su-vista-uscentral1/'
expect_bash "$MNT" deny   "rsync --copy-links --delete /mnt denies" 'rsync -a --copy-links --delete src/ /mnt/'
expect_bash "$MNT" silent "two literal SSD dirs + ls"          'rm -rf /mnt/localssd/a /mnt/localssd/b && ls /mnt/localssd'
expect_bash "$MNT" ask    "wipe the whole local SSD"          'rm -rf /mnt/localssd'
expect_bash "$MNT" ask    "wipe local SSD, trailing slash"    'rm -rf /mnt/localssd/'
expect_bash "$MNT" ask    "empty local SSD via top-level glob" 'rm -rf /mnt/localssd/*'
expect_bash "$MNT" ask    "empty local SSD via dotfile glob"  'rm -rf /mnt/localssd/.??*'
expect_bash "$MNT" ask    "dot-dot from local SSD into bucket" 'rm -rf /mnt/localssd/../su-vista-uscentral1/chaudhari_lab/phil/__gate_test_absent__'
expect_bash "$MNT" ask    "glob + dot-dot into bucket"        'rm -rf /mnt/localssd/*/../../su-vista-uscentral1/chaudhari_lab/phil/x'
expect_bash "$MNT" ask    "look-alike sibling is not localssd" 'rm -rf /mnt/localssd2/x'
expect_bash "$MNT" ask    "glob matching localssd and bucket" 'rm -rf /mnt/*/*/*'
expect_bash "$MNT" ask    "mixed: local SSD and bucket target" 'rm -rf /mnt/localssd/x /mnt/su-vista-uscentral1/chaudhari_lab/phil/reports/y'
lsd="$(mktemp -d)"; ln -s /mnt/su-vista-uscentral1/chaudhari_lab/phil/__gate_test_absent__ "$lsd/cache_link"
expect_cwd  "$MNT" ask    "symlink resolving into the bucket" 'rm -rf cache_link' "$lsd"
rm -rf "$lsd"
# Same, with a REAL link under /mnt/localssd and an absolute operand (the shape the
# exemption would pass if it stopped resolving links). Only where the SSD exists.
if [ -d /mnt/localssd ] && [ -w /mnt/localssd ]; then
  lsd2="$(mktemp -d -p /mnt/localssd gate-test.XXXXXX)" && [ -n "$lsd2" ] || { echo "FATAL: mktemp on /mnt/localssd failed"; exit 1; }
  ln -s /mnt/su-vista-uscentral1/chaudhari_lab/phil/__gate_test_absent__ "$lsd2/cache_link"
  expect_bash "$MNT" ask  "absolute SSD path that is a link into the bucket" "rm -rf $lsd2/cache_link"
  expect_bash "$MNT" ask  "path through an SSD link into the bucket"         "rm -rf $lsd2/cache_link/sub"
  # A link that LIVES off the SSD (reached through an SSD dir link) and points
  # back to the SSD: fully resolved it is on the SSD, but unlink removes the
  # off-SSD link. A temp dir stands in for the bucket.
  away="$(mktemp -d)" && [ -n "$away" ] || { echo "FATAL: mktemp failed"; exit 1; }
  mkdir "$lsd2/target"
  ln -s "$away" "$lsd2/dirlink"; ln -s "$lsd2/target" "$away/back"
  expect_bash "$MNT" ask    "unlink a link that lives off the SSD, points back" "unlink $lsd2/dirlink/back"
  expect_bash "$MNT" silent "plain literal SSD dir (control)"                   "rm -rf $lsd2/target"
  # A path that only ENDS in /dev/null (through the off-SSD dir link) is a real
  # target, not a redirect artifact.
  mkdir "$away/dev"; ln -s /dev/null "$away/dev/null"
  expect_bash "$MNT" ask    "unlink .../dev/null through an SSD dir link"      "unlink $lsd2/dirlink/dev/null; rm -rf $lsd2/target"
  rm -f "$away/dev/null"; rmdir "$away/dev"
  rm -f "$away/back" "$lsd2/dirlink"; rmdir "$away" "$lsd2/target"
  rm -f "$lsd2/cache_link"; rmdir "$lsd2"
else
  echo "  SKIP (no writable /mnt/localssd) real SSD symlink tests"
fi

echo "== mnt-delete-gate: deletes that follow symlinks ask (they can reach the bucket) =="
expect_bash "$MNT" ask    "find -L ... -delete on local SSD"  'find -L /mnt/localssd/job -delete'
expect_bash "$MNT" ask    "find -follow ... -delete"          'find /mnt/localssd/job -follow -delete'
expect_bash "$MNT" ask    "find -L ... -delete off the mount" 'find -L ./build -delete'
expect_bash "$MNT" ask    "rsync -aK --delete into local SSD" 'rsync -aK --delete src/ /mnt/localssd/job/'
expect_bash "$MNT" ask    "rsync --keep-dirlinks --delete"    'rsync -a --keep-dirlinks --delete src/ /mnt/localssd/job/'
expect_bash "$MNT" silent "find -L without -delete"           'find -L /mnt/localssd/job -name x'

echo "== mnt-delete-gate: relative target resolved against the event's .cwd =="
expect_cwd  "$MNT" ask    "relative rm, CWD on mount outside a zone" 'rm -rf results' '/mnt/su-vista-uscentral1/chaudhari_lab/phil/reports'
expect_cwd  "$MNT" silent "relative rm, CWD inside a write-zone"     'rm -rf old'     '/mnt/su-vista-uscentral1/chaudhari_lab/phil/planning/boards'
expect_cwd  "$MNT" silent "relative rm, CWD off the mount"           'rm -rf build'   '/home/philadamson/code'

echo "== accepted conservative nags (co-occurrence, no shell parse) =="
# These are known FALSE POSITIVES we accept as safe-direction: without a real
# shell parser we cannot tell a quoted/commented mention from an executed verb.
expect_bash "$PROV" ask "commented # terraform apply"       'echo ok # terraform apply'
# INCIDENTALLY silent: the closing quote makes `apply'` fail the trailing
# word-boundary. NOT reliable quote-awareness (a trailing space would still nag);
# asserted only to pin current behavior.
expect_bash "$PROV" silent "quoted 'terraform apply' (incidental)" $'printf \'%s\\n\' \'terraform apply\''

echo "== fail-closed: malformed / missing deps -> ask =="
expect_raw "$MNT"  ask "malformed JSON -> ask"              'not json at all'
expect_raw "$PROV" ask "malformed JSON -> ask"             '{"tool_name":'

echo "== mnt-delete-gate: realpath unavailable -> fail closed =="
# The gate resolves targets with `realpath`. If it's missing, it cannot prove a
# path is off-mount, so a destructive verb must ASK (never silently allow); a
# non-destructive command stays silent. Simulate absence with a PATH that has
# every tool the gate needs EXCEPT realpath.
norp="$(mktemp -d)"
for t in bash jq grep sed xargs tr cut cat head readlink dirname env; do
  p="$(command -v "$t" 2>/dev/null)" && ln -s "$p" "$norp/$t"
done
norp_rm="$(jq -nc '{tool_name:"Bash",tool_input:{command:"rm -rf /mnt/su-vista-uscentral1/chaudhari_lab/phil/reports/x"}}' | PATH="$norp" "$MNT" 2>/dev/null)"
if printf '%s' "$norp_rm" | grep -q '"permissionDecision":"ask"'; then
  pass=$((pass+1)); printf '  PASS [%-6s] %s\n' ask "no realpath + destructive -> ask"
else
  fail=$((fail+1)); fails+=("no realpath + destructive -> ask (got: $norp_rm)"); printf '  FAIL %s\n' "no realpath + destructive -> ask"
fi
norp_ls="$(jq -nc '{tool_name:"Bash",tool_input:{command:"ls /mnt"}}' | PATH="$norp" "$MNT" 2>/dev/null)"
if [ -z "$norp_ls" ]; then
  pass=$((pass+1)); printf '  PASS [%-6s] %s\n' silent "no realpath + non-destructive -> silent"
else
  fail=$((fail+1)); fails+=("no realpath + non-destructive -> silent (got: $norp_ls)"); printf '  FAIL %s\n' "no realpath + non-destructive -> silent"
fi
rm -rf "$norp"

echo "== non-Bash / empty -> silent =="
expect_raw "$MNT"  silent "non-Bash tool"                   '{"tool_name":"Read","tool_input":{"file_path":"/mnt/x"}}'
expect_raw "$PROV" silent "empty command"                   '{"tool_name":"Bash","tool_input":{"command":""}}'

echo "== lifecycle hooks =="
expect_stdout "$REINJECT"   present "NON-NEGOTIABLES" "post-compact reinject on source=compact" '{"source":"compact"}'
expect_stdout "$REINJECT"   absent  "NON-NEGOTIABLES" "reinject silent on source=startup"       '{"source":"startup"}'
expect_stdout "$PRECOMPACT" present "Auto-compact"    "precompact nudge on trigger=auto"        '{"trigger":"auto"}'
expect_stdout "$PRECOMPACT" absent  "Auto-compact"    "precompact silent on trigger=manual"     '{"trigger":"manual"}'

echo
echo "TOTAL: pass=$pass fail=$fail"
if [ "$fail" -ne 0 ]; then
  printf 'FAILURES:\n'; printf '  - %s\n' "${fails[@]}"
  exit 1
fi
