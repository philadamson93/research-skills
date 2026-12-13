#!/bin/bash
# Claude Code PreToolUse hook that guards destructive Bash operations against the
# shared bucket mount (/mnt/... — irreplaceable data). Unlike the old string-match
# gate, this one BINDS each destructive verb to its actual target, resolves that
# target with `realpath -m` (so a delete that reaches the mount THROUGH a symlink
# is caught, and a delete that merely mentions /mnt in a sibling subcommand is
# not), and then decides three ways:
#
#   DENY  — the target resolves to a protected bucket root (the whole-mount-delete
#           catastrophe this hook exists to stop). Blocked outright, no prompt.
#   PASS  — the target is inside a named write-zone (planning/, session-docs/,
#           plan-explainers/, the named tmp/ scratch roots). Silent.
#   ASK   — a destructive op on the mount OUTSIDE those zones, OR a destructive
#           command whose target we cannot confidently parse (fail-closed).
#
# Wire-up: see hooks/README.md.
#
# Contract:
#   Stdin   — Claude Code PreToolUse JSON event
#             ({"tool_name":"Bash","tool_input":{"command":"..."},"cwd":...}).
#   Stdout  — empty on allow; on ASK/DENY, the hookSpecificOutput JSON with
#             permissionDecision "ask" or "deny".
#   Exit 0  — always (the decision travels via stdout JSON, not the exit code).
#
# Fail-closed everywhere it matters: a false NEGATIVE (a real mount delete going
# silent) is the dangerous failure, so parse uncertainty, a missing dependency,
# or a resolution error all resolve to ASK — never to silent-allow.
#
# Scope (honest — see README "Known limits"): the target extractor is a light,
# per-simple-command parser, NOT a full shell. It splits on && || ; | and
# newlines, strips heredoc bodies, sees through common wrappers (sudo, env,
# timeout, nice, ...) and leading control tokens, but does not expand
# vars / $() / eval. When it finds a destructive verb it cannot bind to a target,
# it ASKS.

set -uo pipefail

here="$(dirname "$(readlink -f "$0")")"
# shellcheck source=lib/shell-scan.sh
. "$here/lib/shell-scan.sh"

# ---- zones -----------------------------------------------------------------
# Protected roots: deleting any of these wipes a whole shared mount. DENY.
PROTECTED_ROOTS=(/mnt /mnt/su-vista-uscentral1 /mnt/su-vista-hot)
# Write-zones: scratch / working areas where routine deletes are expected. PASS.
# Each is matched as an exact root or a descendant — NOT a loose path segment, so
# a deep unrelated `.../production/tmp/...` is NOT auto-passed.
WRITE_ZONES=(
  /mnt/su-vista-uscentral1/chaudhari_lab/phil/planning
  /mnt/su-vista-uscentral1/chaudhari_lab/phil/session-docs
  /mnt/su-vista-uscentral1/chaudhari_lab/phil/plan-explainers
  /mnt/su-vista-uscentral1/chaudhari_lab/tmp
  /mnt/su-vista-uscentral1/vistabench/tmp
)
# The VM's local scratch SSD. Not the bucket, used only by this VM: deletes
# inside it PASS. Emptying the whole SSD (its root, or a glob at its top level
# such as /mnt/localssd/*) still ASKS, since other jobs on the box may use it.
LOCALSSD_ROOT=/mnt/localssd

is_on_mount() { case "$1" in /mnt|/mnt/*) return 0 ;; *) return 1 ;; esac; }

is_protected_root() {
  local r="$1" p
  for p in "${PROTECTED_ROOTS[@]}"; do [ "$r" = "$p" ] && return 0; done
  return 1
}

in_write_zone() {
  local r="$1" z
  for z in "${WRITE_ZONES[@]}"; do
    [ "$r" = "$z" ] && return 0
    case "$r" in "$z"/*) return 0 ;; esac
  done
  return 1
}

# Two paths inside the planning write-zone are ASK, not PASS. Since a repo's docs/plans became
# a SYMLINK to planning/<repo>, `rm -rf docs/plans/` resolves straight into the allow-listed zone
# and used to pass SILENTLY -- the exact catastrophe this gate exists to stop (verified
# 2026-09-14: four files gone). Deleting the whole planning root passed silently too.
#
#   <planning>                -> ASK   (every repo's plan history)
#   <planning>/<repo>         -> ASK   (one repo's entire plan history)
#   <planning>/<repo>/a.md    -> PASS  (one superseded document; routine, stays silent)
#
# Both `rm -rf docs/plans/` (deletes the tree behind the link) and `rm docs/plans` (removes only
# the link) ASK. Distinguishing them would mean trusting a trailing slash to decide whether an
# irreplaceable tree is at risk, and this gate is fail-closed everywhere else; a rare extra
# prompt when un-linking a repo is the cheaper error.
PLANNING_ROOT=/mnt/su-vista-uscentral1/chaudhari_lab/phil/planning

is_plan_tree() {
  local r="$1"
  [ "$r" = "$PLANNING_ROOT" ] && return 0
  case "$r" in
    "$PLANNING_ROOT"/*/*) return 1 ;;   # deeper than a repo: an individual document
    "$PLANNING_ROOT"/*)   return 0 ;;   # a whole repo's plan tree
  esac
  return 1
}

# classify_target <raw-path>  -> echoes "deny" or "ask" (nothing = pass/off-mount)
# Resolves relative paths against $cwd and follows symlinks via realpath -m. A
# resolution FAILURE is fail-closed to ASK (we don't know where it points).
classify_target() {
  local raw="$1" R rel=0
  [ -n "$raw" ] || return 0
  case "$raw" in /*) ;; *) raw="$cwd/$raw"; rel=1 ;; esac
  R="$(realpath -m -- "$raw" 2>/dev/null)" || { echo ask; return 0; }
  [ -n "$R" ] || { echo ask; return 0; }
  # Local SSD (R is already symlink-resolved, so a link under it that points
  # into the bucket is judged by its real target, below).
  if [ "$R" = "$LOCALSSD_ROOT" ]; then echo ask; return 0; fi
  case "$R" in
    "$LOCALSSD_ROOT"/*)
      # The entry itself must live on the SSD too, not just what it resolves
      # to: rm/unlink remove a final symlink, not its target. A link that sits
      # in the bucket (reached via an SSD dir link) and points back to the SSD
      # resolves onto the SSD, but deleting it changes the bucket.
      local E
      E="$(realpath -m -- "$(dirname -- "$raw")" 2>/dev/null)" || { echo ask; return 0; }
      case "$E/" in "$LOCALSSD_ROOT"/*) ;; *) echo ask; return 0 ;; esac
      # Candidate only: echoes "lssd". The caller passes it only if the WHOLE
      # command qualifies (step 3b): the parser judges just some operands of
      # some verbs, and before this exemption any local-SSD operand made the
      # whole command ask, which covered those gaps.
      # Pass ONLY a fully literal path. realpath sees the text, not what the
      # shell will expand it to: a variable ($JOB empty -> the whole SSD), $( ),
      # braces ({x,../bucket}) or a glob (cache/*/ through a link into the
      # bucket) can all land somewhere else, so any of those characters ASKS.
      # `~` too: ~ and ~- are $HOME and $OLDPWD to the shell.
      # Extended-glob characters ( ) ! too (`shopt -s extglob` can be on; @ and
      # + only act as extglob before a `(`).
      case "$raw" in *['$`{}*?[~()!']*) echo ask; return 0 ;; esac
      # A relative target may not be relative to $cwd at all: cd, pushd/popd,
      # `env -C`, `sudo -D` ... can move the shell into the bucket first. Only
      # ABSOLUTE local-SSD paths pass.
      [ "$rel" -eq 1 ] && { echo ask; return 0; }
      echo lssd
      return 0 ;;
  esac
  is_on_mount "$R" || return 0            # off-mount: not this gate's concern
  if is_protected_root "$R"; then echo deny; return 0; fi
  if is_plan_tree "$R"; then echo ask; return 0; fi   # before the write-zone allowlist
  in_write_zone "$R" && return 0          # scratch zone: pass
  echo ask
}

# tokenize <simple-command>  -> one shell-word per line (quote-aware via xargs;
# falls back to quote-stripped whitespace split on a parse error).
tokenize() {
  local line="$1" out
  if out="$(printf '%s' "$line" | xargs printf '%s\n' 2>/dev/null)" && [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  line="${line//\"/}"; line="${line//\'/}"
  # Unquoted on purpose (as before): this shell may expand a glob into real
  # paths, which lets the gate see e.g. a bucket root behind /m*/... . Safe for
  # the local-SSD exemption, whose allowlist (3b) reads the RAW command and
  # rejects globs and quotes regardless of what expanded here.
  printf '%s\n' $line
}

# Wrapper words that precede the real command (and may carry their own options).
is_wrapper() {
  case "$1" in
    sudo|env|nice|ionice|timeout|stdbuf|nohup|command|builtin|exec|time|then|do|xargs) return 0 ;;
    *) return 1 ;;
  esac
}
# Short options (of the wrappers above) that consume the FOLLOWING token as their
# argument (union set; over-skipping only risks a fail-closed ASK, never a miss).
opt_takes_arg() {
  case "$1" in
    -u|-g|-U|-C|-h|-p|-r|-t|-T|-R|-D|-n|-c|-s|-k|-o|-i|-e|-P|-I|-d|-E) return 0 ;;
    *) return 1 ;;
  esac
}

# analyze_line <simple-command>
# Emits: first line "D" (a destructive verb/redirect is present) or "S"; then one
# "T<path>" line per candidate target (verb-bound operands + truncating redirects).
# A "D" with no T lines means: destructive, but target unparseable -> caller ASKs.
analyze_line() {
  local line="$1" i n verb start a sub seenrm rp red dur force_ask=0
  local destructive=0
  local -a T args nf targets
  mapfile -t T < <(tokenize "$line")
  n=${#T[@]}
  targets=()

  # --- find the verb: skip leading control chars, env-assignments, wrappers ---
  i=0
  # strip a standalone or glued leading control token from the first word
  if [ "$n" -gt 0 ]; then
    T[0]="${T[0]#!}"; T[0]="${T[0]#(}"; T[0]="${T[0]#\{}"
    [ -z "${T[0]}" ] && i=1
  fi
  while [ "$i" -lt "$n" ]; do
    a="${T[$i]}"
    case "$a" in
      '('|'{'|'!'|')'|'}') i=$((i+1)); continue ;;         # control tokens
      [A-Za-z_]*=*) i=$((i+1)); continue ;;                # env assignment
    esac
    if is_wrapper "$a"; then
      i=$((i+1))
      # consume this wrapper's options (and their args) and a leading duration
      while [ "$i" -lt "$n" ]; do
        case "${T[$i]}" in
          -*) if opt_takes_arg "${T[$i]}"; then i=$((i+2)); else i=$((i+1)); fi; continue ;;
          [0-9]*[smhd]|[0-9]*) i=$((i+1)); continue ;;      # timeout/nice duration
        esac
        break
      done
      continue
    fi
    break
  done

  if [ "$i" -lt "$n" ]; then
    verb="${T[$i]##*/}"                    # strip any path (e.g. /bin/rm)
    start=$((i+1))
    args=("${T[@]:$start}")
    case "$verb" in
      rm|rmdir|unlink|shred|truncate)
        destructive=1
        # After `--` every word is an operand, even one starting with a dash
        # (`rm -f -- -results.csv` deletes the file -results.csv).
        local eo=0
        for a in "${args[@]}"; do
          if [ "$eo" -eq 1 ]; then targets+=("$a"); continue; fi
          case "$a" in --) eo=1 ;; -*) ;; *) targets+=("$a") ;; esac
        done ;;
      mv)
        destructive=1
        # -t DIR / --target-directory=DIR => EVERY operand is a source.
        local tflag=0
        for a in "${args[@]}"; do case "$a" in -t|--target-directory|--target-directory=*) tflag=1 ;; esac; done
        nf=(); local skipnext=0
        for a in "${args[@]}"; do
          if [ "$skipnext" -eq 1 ]; then skipnext=0; continue; fi
          case "$a" in
            -t) skipnext=1 ;;               # its arg is the dest dir, not a source
            --target-directory) skipnext=1 ;;
            --target-directory=*) ;;        # glued dest, ignore
            -*) ;;
            *) nf+=("$a") ;;
          esac
        done
        if [ "$tflag" -eq 1 ]; then
          targets+=("${nf[@]}")            # all operands are sources
        else
          local cnt=${#nf[@]}; local k
          if [ "$cnt" -ge 2 ]; then for ((k=0; k<cnt-1; k++)); do targets+=("${nf[$k]}"); done; fi
        fi ;;
      dd)
        for a in "${args[@]}"; do case "$a" in of=*) destructive=1; targets+=("${a#of=}") ;; esac; done ;;
      find)
        local has=0 follow=0
        for a in "${args[@]}"; do
          case "$a" in -delete) has=1 ;; -L|-follow) follow=1 ;; esac
        done
        # -L/-follow deletes THROUGH symlinks, so what it removes can live
        # anywhere (e.g. the bucket, via a cache link under /mnt/localssd): its
        # targets are still judged (a protected root still DENIES), and the
        # command asks at least ("A" line).
        [ "$has" -eq 1 ] && [ "$follow" -eq 1 ] && force_ask=1
        if [ "$has" -eq 1 ]; then
          destructive=1
          # skip leading traversal options (-H -L -P -Oxx -D flag) then collect
          # path operands until the expression (first remaining -token) begins.
          local j=0 m=${#args[@]}
          while [ "$j" -lt "$m" ]; do
            case "${args[$j]}" in
              -H|-L|-P|-O*) j=$((j+1)); continue ;;
              -D) j=$((j+2)); continue ;;
              -*) break ;;
              *) targets+=("${args[$j]}"); j=$((j+1)) ;;
            esac
          done
          # -delete present but no start path parsed -> leave targets empty (ASK)
        fi ;;
      rsync)
        local has=0 follow=0 nr cr
        for a in "${args[@]}"; do
          case "$a" in
            --del|--dele|--delet|--delete*) has=1 ;;  # incl. the --del alias (= --delete-during); not --delay-updates
            --keep-dirlinks|--copy-links|--copy-dirlinks) follow=1 ;;
            --*) ;;
            -*[KLk]*) follow=1 ;;          # -K / -L / -k, alone or bundled (-aK)
          esac
        done
        # Deletes through dir links: targets still judged, and asks at least.
        [ "$has" -eq 1 ] && [ "$follow" -eq 1 ] && force_ask=1
        if [ "$has" -eq 1 ]; then
          destructive=1
          # The last non-option word is judged as the destination (as before; it
          # may be a quoted dir literally named `2>&1`). The last word that is not
          # a redirect is judged too: `> log` / `>log` / `2>&1` (and the file after
          # a bare `>`) are skipped. A redirect inside a word (`dst2>&1`) is
          # ambiguous: the word is kept, and the command asks.
          nf=(); nr=(); local skipnext=0
          for a in "${args[@]}"; do
            if [ "$skipnext" -eq 1 ]; then skipnext=0; case "$a" in -*) ;; *) nf+=("$a") ;; esac; continue; fi
            case "$a" in -*) continue ;; esac
            nf+=("$a")
            if [[ "$a" =~ ^[0-9]*\&?(\>|\>\>|\<)$ ]]; then skipnext=1
            elif [[ "$a" =~ ^[0-9]*\&?[\<\>] ]]; then :
            elif [[ "$a" == *[\<\>]* ]]; then force_ask=1; nr+=("$a")
            else nr+=("$a"); fi
          done
          local cnt=${#nf[@]}; [ "$cnt" -ge 1 ] && targets+=("${nf[$((cnt-1))]}")
          local cr=${#nr[@]}
          [ "$cr" -ge 1 ] && [ "${nr[$((cr-1))]}" != "${nf[$((cnt-1))]}" ] && targets+=("${nr[$((cr-1))]}")
        fi ;;
      gsutil)
        sub=""; for a in "${args[@]}"; do case "$a" in -*) ;; *) sub="$a"; break ;; esac; done
        if [ "$sub" = "rm" ]; then
          destructive=1; seenrm=0
          for a in "${args[@]}"; do
            if [ "$seenrm" -eq 0 ]; then [ "$a" = "rm" ] && seenrm=1; continue; fi
            case "$a" in -*) ;; *) targets+=("$a") ;; esac
          done
        fi ;;
      gcloud)
        if printf '%s\n' "${args[@]}" | grep -qx storage && printf '%s\n' "${args[@]}" | grep -qx rm; then
          destructive=1
          for a in "${args[@]}"; do case "$a" in storage|rm|-*) ;; *) targets+=("$a") ;; esac; done
        fi ;;
    esac
  fi

  # --- truncating redirects (verb-independent): EVERY single `>` onto a path ---
  # Excludes `>>` (append) and `>&` (fd dup).
  while IFS= read -r red; do
    [ -n "$red" ] || continue
    rp="${red##*>}"; rp="${rp#"${rp%%[![:space:]]*}"}"   # drop up to '>' and trim
    rp="${rp#[\"\']}"                                     # strip a leading quote
    if [ -n "$rp" ]; then destructive=1; targets+=("$rp"); fi
  done < <(printf '%s' "$line" | grep -oE "(^|[^>&])>[[:space:]]*['\"]?[^[:space:]'\"|;&<>]+")

  if [ "$destructive" -eq 1 ]; then printf 'D\n'; else printf 'S\n'; fi
  [ "$force_ask" -eq 1 ] && printf 'A\n'
  [ ${#targets[@]} -gt 0 ] && printf 'T%s\n' "${targets[@]}"
  return 0
}

# ---- 0. fail-closed dependency check (jq) ----------------------------------
if ! command -v jq >/dev/null 2>&1; then
  emit_ask "/mnt delete gate could not run (jq not found). Asking for manual confirmation so the guardrail fails closed."
  exit 0
fi

# ---- 1. parse stdin (fail-closed on parse error) ---------------------------
payload="$(cat)"
tool_name="$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null)"
if [ $? -ne 0 ]; then
  emit_ask "/mnt delete gate could not parse the hook event. Asking for manual confirmation (fail closed)."
  exit 0
fi
[ "$tool_name" = "Bash" ] || exit 0

cmd="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty')"
[ -n "$cmd" ] || exit 0

cwd="$(printf '%s' "$payload" | jq -r '.cwd // empty')"
[ -n "$cwd" ] || cwd="$PWD"

# Remove heredoc BODIES (data) but keep the opener and any post-terminator
# commands (see lib/shell-scan.sh for why the old tail-truncation was wrong).
scan="$(strip_heredoc_bodies "$cmd")"

# ---- 2. fast exit if there is nothing destructive at all -------------------
if ! echo "$scan" | grep -qE '\b(rm|rmdir|unlink|shred|truncate|mv|dd|rsync|find|gsutil|gcloud)\b' \
   && ! echo "$scan" | grep -q '>'; then
  exit 0
fi

# Split into simple commands on && || ; | (heredoc bodies already stripped).
simple="$(printf '%s\n' "$scan" | sed -E 's/(\|\||&&|;|\|)/\n/g')"

# realpath is required to bind targets. Without it, fail closed: ASK for any
# command that reaches destructive analysis (a relative/symlink target has no
# literal /mnt to fall back on, so a co-occurrence check would miss it).
if ! command -v realpath >/dev/null 2>&1; then
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$(analyze_line "$line" | head -1)" = "D" ]; then
      emit_ask "/mnt delete gate degraded (realpath not found): a destructive command was issued and its target cannot be resolved. Confirm manually (fail closed)."
      exit 0
    fi
  done <<< "$simple"
  exit 0
fi

lssd_allowlisted() {
  local c="$cmd" line w verb i LC_ALL=C
  c="${c//&&/$'\n'}"; c="${c//;/$'\n'}"
  while IFS= read -r line; do
    local -a words=()
    IFS=$' \t' read -r -a words <<< "$line"
    [ ${#words[@]} -gt 0 ] || continue
    verb="${words[0]}"
    case "$verb" in rm|rmdir|unlink|ls|du|df) ;; *) return 1 ;; esac
    local endopts=0 seenpath=0
    for ((i=1; i<${#words[@]}; i++)); do
      w="${words[$i]}"
      # A redirect must be a whole word of its own: glued forms such as
      # `job2>&1-rf` are read by bash as a redirect into a file in cwd.
      case "$w" in '2>/dev/null'|'>/dev/null'|'2>&1') continue ;; esac
      # Every other word: safe characters only (no quotes, escapes, $, globs,
      # redirects, pipes, &, CR or non-ASCII bytes).
      [[ "$w" =~ ^[A-Za-z0-9._/=,:+@%-]+$ ]] || return 1
      case "$w" in
        # End of options. After it a dash word is a FILE (e.g. `-results` in
        # cwd), which the parser does not judge, so only SSD paths may follow.
        --) [ "$endopts" -eq 0 ] || return 1; endopts=1 ;;
        # No options after the first path: with POSIXLY_CORRECT set, GNU tools
        # stop option parsing at the first operand, so a later `-f` is a file.
        -*) [ "$endopts" -eq 0 ] && [ "$seenpath" -eq 0 ] || return 1
            [[ "$w" =~ ^--?[A-Za-z][A-Za-z0-9-]*(=[A-Za-z0-9]+)?$ ]] || return 1
            # rmdir -p / --parents removes empty parents too, up to the SSD
            # root itself (e.g. if the SSD is unmounted and the dir is empty).
            if [ "$verb" = rmdir ]; then
              case "$w" in --parents*|--p|--pa|--par|--pare|--paren|--parent|-p*|-[!-]*p*) return 1 ;; esac
            fi ;;
        /mnt/localssd|/mnt/localssd/|/mnt/localssd//*)
          case "$verb" in rm|rmdir|unlink) return 1 ;; esac
          [ "$w" = /mnt/localssd ] || [ "$w" = /mnt/localssd/ ] || return 1; seenpath=1 ;;
        /mnt/localssd/*)
          case "/$w/" in */./*|*/../*) return 1 ;; esac; seenpath=1 ;;
        *) return 1 ;;
      esac
    done
  done <<< "$c"
  return 0
}

# ---- 3. classify each destructive target -----------------------------------
worst=silent
n_lssd=0; n_other=0; force_ask_cmd=0
# The local-SSD loosenings below apply ONLY to a command the allowlist accepts
# (lssd_allowlisted: bare rm/rmdir/unlink/ls/du/df, literal /mnt/localssd paths,
# no cd/env/mv/quotes/...). Everywhere else the gate behaves exactly as before,
# including asks it used to raise only by accident.
cmd_allowlisted=0
lssd_allowlisted && cmd_allowlisted=1
while IFS= read -r line; do
  [ -n "$line" ] || continue
  flag=""; ops=()
  while IFS= read -r ln; do
    if [ -z "$flag" ]; then flag="$ln"; continue; fi
    case "$ln" in T*) ops+=("${ln#T}") ;; A) force_ask_cmd=1 ;; esac
  done < <(analyze_line "$line")

  if [ "$flag" = "D" ] && [ ${#ops[@]} -eq 0 ]; then
    # destructive verb/redirect, but no target we could parse -> fail closed
    [ "$worst" = silent ] && worst=ask
  else
    for t in "${ops[@]}"; do
      # A whole-word redirect (`rm -rf X 2>/dev/null`) reaches the parser as an
      # operand. In an allowlisted SSD cleanup it is not a file the command
      # touches, so don't resolve it against cwd (that made cleanup ask
      # whenever cwd was on the SSD). Elsewhere it is judged as before.
      case "$t" in
        -*)
          # A dash-named file after `--` (rm -f -- -results.csv). Before the
          # parser learned `--` this left rm with no target, which asks; keep
          # asking (the allowlist never admits dash words after `--`).
          [ "$worst" = silent ] && worst=ask; continue ;;
        '2>/dev/null'|'>/dev/null'|'2>&1')
          # A whole-word redirect in an allowlisted command (which has no
          # quotes, so it cannot be a file name): not a target.
          [ "$cmd_allowlisted" -eq 1 ] && continue ;;
      esac
      d="$(classify_target "$t")"
      case "$d" in
        deny) worst=deny; break ;;
        ask)  [ "$worst" = silent ] && worst=ask ;;
        lssd) n_lssd=$((n_lssd+1)) ;;
        # Redirect artifacts the parser reads as operands are not targets.
        # (The allowlist in 3b still requires them to be whole words.)
        # Exact words only: a path that merely ENDS in /dev/null (e.g. through a
        # symlinked dir) is a real target.
        *)    case "$t" in /dev/null|/dev/stdout|/dev/stderr|'2>&1') ;; *) n_other=$((n_other+1)) ;; esac ;;
      esac
    done
  fi
  [ "$worst" = deny ] && break
done <<< "$simple"

# A delete that follows symlinks asks even when its targets look safe.
[ "$force_ask_cmd" -eq 1 ] && [ "$worst" = silent ] && worst=ask

# ---- 3b. local-SSD exemption: a whole-command ALLOWLIST --------------------
# Literal local-SSD targets pass only when the ENTIRE command is plain cleanup
# the gate can read completely (an allowlist: blocklists of risky verbs and
# paths were bypassed in review via /bin/mv, /mnt/localssd/../<bucket>, ...):
#   - simple commands joined only by && ; or newlines, no pipes / & / quotes /
#     escapes / substitutions; only 2>/dev/null, >/dev/null, 2>&1 redirects;
#   - each verb is a bare rm rmdir unlink ls du df (no path prefix);
#   - every other word is a plain option (-rf, --max-depth=1) or an absolute
#     path under /mnt/localssd made of [A-Za-z0-9._/=,:+@%-] with no . or ..
#     components, and never the SSD root itself for rm/rmdir/unlink.
# Such a command has no operand the parser cannot see, so nothing rides along.
# Anything else asks, exactly as before the exemption existed.
if [ "$worst" = silent ] && [ "$n_lssd" -gt 0 ]; then
  if [ "$n_other" -gt 0 ] || [ "$cmd_allowlisted" -ne 1 ]; then
    worst=ask
  fi
fi

# ---- 4. emit the decision --------------------------------------------------
preview="$(printf '%s' "$cmd" | tr '\n' ' ' | cut -c1-200)"
case "$worst" in
  deny)
    emit_deny "/mnt delete gate: this command would delete a PROTECTED bucket root (a whole shared mount). This is blocked outright. Command: \`${preview}\`. If you truly intend this, do it outside Claude Code."
    ;;
  ask)
    emit_ask "/mnt delete gate: this command runs a destructive operation (delete / overwrite / move) on a path that resolves under /mnt (the shared bucket mount, which holds irreplaceable results/data), outside the known scratch write-zones — or its target could not be parsed. Command: \`${preview}\`. Confirm you intend to modify /mnt data before proceeding."
    ;;
esac
exit 0
