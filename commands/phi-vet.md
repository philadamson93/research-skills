---
description: Hard pre-commit gate scanning files for PHI (Protected Health Information) leakage in medical-data research repos — patient identifiers, DICOM UIDs, accession numbers, clinical dates, sample row data, free-text report excerpts, embedded images. ALSO surfaces every doc file in the commit and requires **the human user (not Claude)** to explicitly read and acknowledge each one before sign-off — Claude having read the file does NOT count. TRIGGER before committing in any repo where work touches BigQuery / OMOP / NeuralFrame / DICOM / EHR data (cues: project CLAUDE.md mentions PHI/PHI-handling; recent commits reference task tables, image_occurrence, person_id, NeuralFrame, OMOP releases; presence of BQ credential usage; an explicit memory note about PHI safeguards). ALSO TRIGGER when the user says "PHI vet", "PHI scan", "check for patient data", "scrub for PHI", or "vet this commit". When a companion PreToolUse hook (`hooks/phi-vet-gate.sh`) is installed, that hook will BLOCK `git commit` in medical-data repos until the human signs off the current staged tree through this skill's sign-off question (the companion PostToolUse hook `hooks/phi-vet-signoff.sh` writes the marker on their "Yes, sign off"; the session never writes it) — this skill is the only path through the gate. The commit-review skill ESCALATES to this skill when working in a medical-data repo. SKIP only if the user explicitly says "skip the PHI check" — never skip silently; if skipped, still ask the sign-off question (docs_read=skipped) so the user's override is recorded in the marker.
---

You are running the **`/phi-vet`** command. Hard pre-commit gate that catches PHI (patient/encounter/study identifiers, sample row data, free-text excerpts, image files) in files about to be committed from a medical-data research repo.

This skill exists because PHI leakage from BigQuery output, materialized DataFrame previews, or hand-pasted query results is the single most consequential commit mistake in this class of work. It is a serious data governance violation. Do not commit on a "probably fine."

---

## Step 0 — Machine gate (fail-closed PHI-FREE allowlist)

phi-vet only does real work on machines that may hold PHI. That's the default assumption for any machine — a Mac with Claude Code for Education, BQ credentials, and a mounted bucket is not PHI-free just because it's a laptop. PHI-free is a narrow, explicit exemption: only a machine with genuinely no data mount and no BigQuery credentials at all, and listed as such in the allowlist, has nothing to scan. Before anything else, run the shared machine check that the `phi-vet-gate.sh` hook uses — single source of truth, so the skill and the hook never disagree:

```bash
# Locate the shared check inside whichever research-skills clone this skill came
# from. ~/.claude/commands/phi-vet.md is a symlink into that clone, so resolve it;
# fall back to common clone locations. Works on macOS (no readlink -f) and Linux.
cmd_link="$HOME/.claude/commands/phi-vet.md"
# pwd -P resolves the commands/ dir symlink (it's the dir, not the file, that's
# symlinked into the clone) to its physical path; repo is its parent.
repo_dir="$(dirname "$(cd "$(dirname "$cmd_link")" 2>/dev/null && pwd -P)")"
CHK=""
for c in "$repo_dir/hooks/lib/is-phi-free-machine.sh" \
         "$HOME/code/research-skills/hooks/lib/is-phi-free-machine.sh"; do
  [ -x "$c" ] && CHK="$c" && break
done
if [ -n "$CHK" ]; then "$CHK" --explain; echo "exit=$?"; else echo "helper not found — ASSUME_PHI (fail-closed)"; fi
```

- **exit 1 — `ASSUME_PHI`** → this machine may hold PHI. Proceed with the full vet (Step 1 onward).
- **exit 0 — `PHI_FREE`** → this machine is on the PHI-FREE allowlist. STOP. There is no PHI here to scan and no hard commit gate to clear. Tell the user plainly: *"phi-vet is inert on this PHI-free machine (`<matched-name>`) — PHI scanning runs on the PHI-bearing machine. Appropriateness review of docs on this machine is covered by `/commit-review`."* Do NOT run the scan and do NOT write a sign-off marker.
- **Can't locate the helper** → fail-closed: assume PHI and proceed with the full vet. (Better to over-scan on a machine with no patient data than to skip on one that has it.)

This is the same fail-closed contract as the hook: active everywhere except machines listed in the machine-local, git-ignored `hooks/lib/phi-free-machines.local` (the committed script reads it; real machine names stay out of the public repo). To exempt a machine, copy `phi-free-machines.example` to `.local` on it and add its stable name — there is intentionally no env-var backdoor.

---

## Step 1 — Identify files to review

If the user passed a path or glob as an argument, use that.

Otherwise, get what's about to be committed:
```bash
git diff --cached --name-only
```

If nothing is staged, fall back to recently modified + untracked:
```bash
git status --short
```

Also include:
- Untracked files in the working tree that look like commit candidates (`.md`, `.csv`, `.tsv`, `.json`, `.html`, `.png`, `.jpg`, `.parquet`, `.pkl`).
- Files modified in the last commit if it has not been pushed (`git log --name-only origin/HEAD..HEAD` or equivalent), in case the user wants to retroactively vet.

Show the user the list of files you'll review and confirm. If the list is short and obvious (≤3 files, all `.md`), you can proceed without confirming. If it's larger, ambiguous, or includes unexpected file types, surface it via `AskUserQuestion` before proceeding.

---

## Step 2 — Threat catalog (what to look for)

**Read every in-scope file in full with the Read tool before evaluating.** Pattern-grep alone is not sufficient — several PHI categories below (narrative re-identification where placeholder + unique clinical features re-identify, sample-row composition across multiple OMOP columns, sentence-length free-text dictation excerpts, indirect cancer-pair / treatment-interval narratives) won't surface through regex. Use grep as a supplementary check *after* the Read pass, never as a substitute for it. This applies to every file regardless of size — tiny CLAUDE.md tweaks and 50-line bash scripts included.

For each file, evaluate against the following PHI categories. **In medical-data repos (OMOP/NeuralFrame/EHR/DICOM context), the priors are HIGH** — assume any concrete data value is suspect until proven safe.

### PHI categories — flag if present

1. **Direct patient identifiers** — names, MRNs, dates of birth, phone numbers, addresses, SSNs, email, any free-text that looks like demographic detail tied to one person.
2. **`person_id` values** — in OMOP cohorts, typically 8–10-digit integers (synthetic example shape: `1XXXXXXXX`). Aggregate counts of person_ids are FINE; literal values are PHI.
3. **DICOM identifiers** — `image_study_uid` / `image_series_uid` / `study_instance_uid` / `series_instance_uid`. Recognizable by dot-separated numeric strings starting with `1.2.840.*` or similar OID format, typically 30–60 chars. Per data governance, these are PHI.
4. **Accession numbers** — `ct_accession_number`, `path_accession_number`, etc. Often 16-character hex strings (synthetic example shape: 16 chars matching `[0-9A-F]{16}`) or institution-specific encodings. Treat as PHI.
5. **Encounter / visit identifiers** — `visit_occurrence_id`, `note_id`, `image_occurrence_id`, `condition_occurrence_id`, anything ending in `_id` that's a row-level FK from OMOP/NeuralFrame.
6. **Specific clinical dates tied to a person** — admission dates, scan dates, treatment dates, diagnosis dates, dates of death. Workflow timestamps (today's date, commit dates, OMOP release labels like `feb2026` / `aug2025`) are FINE. The test: does the date appear next to or in a row with anything patient-specific?
7. **Sample row data** — even when individual columns aren't obviously PHI, a few rows with multiple OMOP columns can re-identify. Always flag a sample table that includes `(person_id, date, …)` or `(image_study_uid, image_series_uid, …)`. Quote the exact rows in the FLAGGED report.
8. **Free-text excerpts** — any snippet of `_series_description`, `_study_description`, `ct_note_text`, `path_note_text`, radiology/pathology report content longer than ~50 chars OR containing phrases that look like dictation. Generic protocol/kernel labels (e.g., `1.25MM CHEST`, `B45f`, `THORAX 1.0`) and study type strings (e.g., `CT Chest Abdomen and Pelvis with Contrast`) are vendor/protocol-level — FINE.
9. **Image files** — PNG/JPEG/PDF that could be screenshots of EHR, DICOM viewers, scanned reports, or rendered radiology images. Flag any image file whose source isn't obviously aggregate (e.g., a matplotlib bar chart of finding-frequencies is fine; a DICOM screenshot is not).
10. **Small cell counts with quasi-identifiers** — n < 5 with two or more quasi-identifiers (age + diagnosis + date, ZIP + procedure + sex). The HIPAA Safe Harbor de-identification standard takes this seriously.
11. **Credentials / API keys** — service account JSON, BQ credentials, OAuth tokens, OpenAI/Anthropic keys. Always flag.
12. **Identifiers hidden inside code** — categories 1–8 apply to every comment, docstring, string literal, LLM prompt or few-shot example, test fixture, log/print message, default argument and commit message, not only to docs and data files. The easiest one to skim past is an identifier inside a **file path, bucket object name or filename**: per-patient files are often named by the id (`<MRN>.zip`, `<person_id>.json`, `<accession>/`), so a literal path like `gs://bucket/staging/<8-digit number>.zip` is a patient identifier. Check what the code around it does with the name (e.g. strips `.zip` and stores it as `mrn`). Real example: a shell access check naming one patient's zip by MRN reached GitHub on two branches and stayed there for weeks (caught in an audit, 2026-12-07).

### Safe by design — do NOT flag

- **Aggregate counts and percentages** (e.g., `374,000 rows`, `79% newly admitted`, `0/241 rows fired`).
- **Schema descriptions** — column names, SQL projections, regex patterns, `BASE_TEMPLATE_VARS` content.
- **SQL templates without literal patient values** — `WHERE person_id = ?` placeholders are fine; `WHERE person_id = <literal>` is not.
- **Vendor/protocol-level free-text** — Siemens reconstruction kernels (`B45f`, `I70f`, `B31s`), study protocol names (`CT Chest Abdomen and Pelvis with Contrast`), DICOM modality codes (`CT`, `MR`, `PT`), OMOP vocabulary values (`CHEST`, `ABDOMEN`, `CHEST ABDOMEN PE`).
- **Workflow / config metadata** — commit SHAs, branch names, OMOP release labels, dataset names (`vista_bench_v1_3`, `som-nero-plevriti-deidbdf`), file paths whose names carry no per-patient id (see #12), vista-ct version pins, today's date.
- **Code logic, regex, configuration structure**, plot images of aggregate distributions — but the literals inside code are not exempt (see #12).

### When in doubt → FLAG

A false flag costs the user 30 seconds; a missed PHI commit can be a multi-month cleanup involving institutional data governance.

---

## Step 3 — Optional sub-agent escalation for ambiguity

If the file is large (>500 lines), or contains many sample tables / heterogeneous content where a careful reading would benefit from fresh context, spawn a `general-purpose` sub-agent to do the audit. Pass it:

- The full file path
- The threat catalog above (as the audit checklist)
- Explicit "do not run code, read-only" instruction
- Required output format: per-line VERDICT (SAFE / FLAGGED / BORDERLINE) with file:line and exact-quoted content for any flag, plus a summary recommendation

Sub-agent escalation is OPTIONAL; for short obvious files (a 50-line bash script, a CLAUDE.md tweak), inline Read+evaluate by the running Claude is fine. **What is never fine: skipping the Read pass and relying on regex/grep alone** — even tiny files get a full Read per Step 2, since the threat catalog includes narrative re-id risks that grep won't catch.

---

## Step 4 — Report

Per file:

```
[SAFE / FLAGGED / BORDERLINE] path/to/file.ext
Reason: <one sentence>
[For FLAGGED] Exact content: file:line: <quoted excerpt>
[For FLAGGED] Suggested disposition: redact / replace with aggregate / exclude file from commit / keep (user override)
```

If any file is **FLAGGED**:
- DO NOT commit.
- Show the exact flagged content per file (file:line + quote).
- Surface a multi-choice via `AskUserQuestion` per the global "Multi-choice → AskUserQuestion" preference: options like **Redact** / **Replace with aggregate** / **Exclude file from commit** / **Keep (override — log reason)**. Apply the user's chosen disposition before re-running the vet.

If any file is **BORDERLINE**:
- Show the borderline content and the specific concern.
- Surface a yes/no via `AskUserQuestion` ("Treat as SAFE" / "Escalate to FLAGGED").

If all files are **SAFE**:
- Print: `All files passed PHI scan (N files reviewed).`
- Proceed to Step 5 (doc-read sign-off + marker) before declaring the commit safe.

---

## Step 5 — Doc-read sign-off + the human's sign-off click

This step is what turns a passing PHI scan into a *committable* state. Two parts:

### 5a. Doc-read sign-off — **this is the HUMAN's read, not Claude's**

PHI scan catches data leakage; it does not catch editorialization, private working-group content, or prose the user wouldn't want committed unread. So before declaring SAFE-to-commit, enumerate every doc file in the staged tree and require **the human user** to confirm they have personally opened and read each one.

**Critical rule**: Claude having read the file during the PHI scan does NOT satisfy this step. Claude already reads every staged file in Step 2 (the threat-catalog pass); that's a PHI scan, not the user's appropriateness review. The user's eyes on the prose are the load-bearing check here — for editorialization, tone, private-context leakage, and "did Claude write something I wouldn't have said myself." Never answer the AskUserQuestion on the user's behalf; never infer ack from earlier conversation; never proceed because "the file looks fine" — only proceed when the user has clicked "Yes, I read it" (or supplied the explicit skip rationale).

**Plans and reviews are no longer part of this set — as long as they stay where they now belong.**
From 2026-09-15 plans, reviews and rendered explainers are authored on the shared mount
(`/mnt/su-vista-uscentral1/chaudhari_lab/phil/planning/<repo>/`), not in the repo's `docs/plans`.
The mount is inside the secure environment, so writing there is not publishing and needs no review
— which is the whole point, since those documents carry no patient data and there are well over a
thousand of them. So the set of docs the user must personally read shrinks to the ones that
genuinely reach git: `README`s, `docs/` prose, `CLAUDE.md`, and anything else committed.

Two things this does **not** change, and do not claim otherwise:

- **`docs/plans` is still tracked in every repo.** Nothing was untracked and no `.gitignore` was
  edited — the existing plans were *copied* to the mount and left frozen in git. So a staged file
  under `docs/plans` still costs the user a read, exactly as before. The saving is on new work.
- **The keyword gate still fires on any staged markdown**, whatever it contains. That behaviour is
  unchanged. If a commit is nothing but a plan doc, the cheaper move is to author it on the mount
  instead of committing it at all.

Doc files = anything in: `*.md`, `*.markdown`, `*.rst`, `*.txt`, `*.html`. Get the list:

```bash
git diff --cached --name-only -- '*.md' '*.markdown' '*.rst' '*.txt' '*.html'
```

If the list is empty, skip to 5b.

Otherwise, surface ALL doc paths via `AskUserQuestion` — per the global "Multi-choice → AskUserQuestion" preference. Batch up to 4 questions per call (the tool's max), one question per doc. Phrasing per question must make the human-vs-Claude distinction explicit:

> *"Have YOU personally opened and read `path/to/doc.md`? (Claude having read it during the scan does not count — this is the human appropriateness review.)"*
> Options: **Yes, I read it** / **No, print it for me first** / **Skip — I trust the change** (escape hatch with rationale logged)

If the user picks **No, print it for me first**, you must reproduce the doc's content **as literal text in the body of your assistant reply** — that is the *only* channel a human can see.

> **The one invariant — the rule this whole step turns on.** The human sees **only the prose characters in your assistant message**. *Everything else is invisible to them*: tool calls and their results — bash stdout (`cat`, `git show`, `git diff`), Read-tool output, all of it — are folded by Claude Code into a collapsed "+N lines" stub the human does not expand. This holds **even in an interactive SSH terminal**. Therefore running `git show :path` / `cat` / Read surfaces the content **to you, not to them**. *Retrieving is not showing.* The ONLY act that shows a doc to the human is typing its bytes into your reply text inside a fenced code block.

**This is the single most common phi-vet failure and it recurs on essentially every run** (across agents, not just one): the agent runs `git show`, sees the content come back in the *agent-visible* tool result, writes "here's the file" / "that's the complete file," and asks for the ack — **but the human saw nothing.** That is the **self-ack trap**, and a "Yes, I read it" obtained that way is worthless. Do not let the convenience of having just run a command fool you into thinking it was displayed.

- **Retrieve into context, then RE-EMIT as prose.** You *may* load the bytes with Read or a Bash call (`git show :path/to/doc.md` for a newly-added / rewritten doc, or `git diff --cached -- path/to/doc.md` for an edit) — but treat that strictly as getting the content into *your* context. The load is not the surface. You then **transcribe those bytes into your next reply inside a fenced code block.** Never substitute "I ran `git show` above" / "see the output above" for the paste — that output is folded and invisible.
- **Hard pre-ack self-check — run it before EVERY read-confirmation `AskUserQuestion`:** *Do the doc's actual characters appear in the prose of the message I am about to send — not inside any tool-call or tool-result block?* If no → STOP and paste them first. Never fire the ack question until the answer is yes.
- **One doc per turn, hard stop-and-wait.** Surface one doc's content (as prose in your reply), ask its `AskUserQuestion`, and **wait** for an explicit "Yes, I read it" before touching the next. Do not paste several docs at once, do not pre-load the next one, and never proceed on inference or because "the file looks fine." This is what keeps the ack loop from stalling or self-acking.
- **Never use `open` / `/read-plan` / any GUI:** phi-vet runs on the headless PHI-bearing VM, with no desktop to launch a `.md` app on.

If the inlined content is ever too large to paste comfortably, that is a signal the doc is too big for a terminal appropriateness-read — say so and pause rather than silently falling back to a folded `cat`/`git show` and claiming it was shown; do not work around it with a channel the human can't see.

Then re-ask the question once they've read it. If they pick **Skip — I trust the change**, log the file + rationale in the conversation, treat as ack.

Multiple docs → multiple AskUserQuestion rounds. Don't compress into one "have you read all of these?" question — the per-file surface is the value, and a single composite ack lets a tired user wave through without thinking.

### 5b. Ask the human to sign off — the hook writes the marker, never you

**Never write the marker yourself**, by any tool. Auto mode blocks a session approving its own commit, and it
should. The marker is written by `hooks/phi-vet-signoff.sh` (a PostToolUse hook on AskUserQuestion) when the
human picks **Yes, sign off**.

**The human approves TEXT, never code (Phil, 2026-12-09).** What they sign off is every piece of human-readable text
the commit adds or changes: comments, string literals (log/error/print messages, prompts, defaults), docstrings,
docs, and the commit message. Code logic is the code reviewer's job, not theirs; never print code or a diff for
this step. A bare "Sign off this commit?" with nothing printed above it is the failure this rule fixes: the human
has nothing to approve and cannot tell what is being asked.

Once Step 4 is SAFE and 5a is complete:

1. Stage exactly what will be committed, then read the tree SHA and the repo root:
   `git rev-parse --show-toplevel` and `git write-tree`.
2. **Print the text for approval, as prose in your reply, before any question.** A numbered list, each item tagged
   with its kind and file, quoted verbatim, e.g.:

   > Text in this commit (`scripts/run.sh`) — no docs, no docstrings:
   > 1. Comment: `# a caller-set REPORT_DIR may not exist yet`
   > 2. Error string: `"cannot create REPORT_DIR $REPORT_DIR"`
   > 3. Commit message: `Create a caller-set REPORT_DIR in the runner, so ...`

   Say plainly when a category is empty ("no docs, nothing for you to read"). Docs already read in 5a can be listed
   by path only if their staged content hasn't changed since the read (else they read it again). The commit message
   you list is the one you will use, word for word; changing it later needs a fresh approval. Do not open the question dialog in the same reply: the dialog can hide the message text, so the human
   reads the list first.
3. Ask **one** `AskUserQuestion` in exactly this form (the hook parses it; keep `repo=` and `tree=` verbatim):

   > question: `PHI sign-off: repo=<absolute repo root> tree=<40-hex tree SHA> files=<N> docs_read=<K>. Sign off this commit?`
   > header: `PHI sign-off` · options: **Yes, sign off** / **No, hold the commit**

   Never put an `answers` field in the call: the hook refuses a pre-filled answer, even a yes.
4. Read what the hook told you in the tool result. It says either that it wrote the sign-off ("Commit now") or
   why it didn't (the human said no, the staged tree changed since, the question was malformed). On a write,
   commit without touching the index. If you change anything staged, the tree SHA changes: go back to step 1.
   **Known bug — background-job sessions (2026-12-09):** there the job UI puts the human's click into
   `tool_input.answers`, so the hook rejects a real "Yes, sign off" as "answers already filled in". If that
   happens on a question you sent without `answers`, first read the human's actual answer in the tool result: only
   an answer of exactly "Yes, sign off" continues; anything else holds the commit. On a yes, do NOT re-ask, even though the hook's message says to (it loops
   and confuses the human). No marker was written, so the gate still stands: a chat "yes" does not let you commit,
   and you still never write the marker or run the hook. Tell the human the hook can't read answers in this session
   and give them the commit to run themselves: `! git -C <repo> commit -m "..."` (commit only; pushing stays the
   calling skill's separate step). Don't touch the index between their approval and their commit. Record the
   approval where the work is tracked (readback or commit report): date, the staged tree SHA, the text items
   approved, "approved in chat; sign-off hook could not read the answer". Do not print the
   "sign-off written by the hook" line below on this path — it would be false.
5. **The human dismissed the question** (no answer came back): ask again or stop; that is not a missing hook.
   **They answered but the hook said nothing** means the hook isn't installed or loaded on this machine (an
   installed hook always answers a question that mentions a PHI sign-off, even a misformatted one). Don't write the marker
   yourself, don't run the hook from the shell, and don't hand the human a marker-writing paste. The gate blocks
   all of these. Tell the human and give them the install line:
   `python3 ~/code/research-skills/hooks/install-phi-hooks.py`, then restart the session and ask again.

Skip path ("skip the PHI check"): ask the same question with `docs_read=skipped` in it, so the marker records that
the human skipped; never bypass silently.

Then print:

```
✓ PHI sign-off written by the hook for staged tree <short-sha>. Commit gate cleared.
```

Hand off to the calling skill (commit-review) or to the user.

---

## Notes

- This skill is the depth-pass for the PHI sweep that `commit-review` does inline. `commit-review` should ESCALATE to `/phi-vet` whenever it detects medical-data context — don't duplicate the catalog there; just call this.
- If you find a memory note about PHI safeguards in the project's auto-memory (e.g., `feedback_phi_commit_safeguard.md` or similar), the user has flagged this repo as high-PHI-risk. Treat the threshold for FLAGGING as more conservative.
- For sample tables that contain mostly NULL fields (e.g., showing that v1_3 had no CT for these persons), the NULLs themselves aren't PHI — but the surrounding row context (e.g., the person_id column even with a NULL date) still might be. Apply the row-data rule (#7) regardless of NULL density.
- Override discipline: when the user chooses "Keep (override)", note their reason in the conversation log so it's traceable. The override is theirs to make; the skill's job is to surface the concern, not to relitigate.
