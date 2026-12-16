# research-skills

Personal Claude Code skills, shared in case they're useful. These are slash commands and instructions used across a research workflow.

## Contents

- `commands/` — slash commands loaded by Claude Code from `~/.claude/commands/`
  - [`grill.md`](commands/grill.md) — Matt Pocock's grilling interview, unmodified (MIT), plus a closing step that writes a one-page spec with code layout and reuse; replaces plan mode
  - [`explain-plan.md`](commands/explain-plan.md) — after the build, a self-contained HTML of what changed (numbers that moved, where it sits, before/after, deliverables checked against commits, the evaluator's verdict), written to the mount and linked from the PR; `--plan` mode for older long-format plans
  - [`review-plan.md`](commands/review-plan.md) — second-opinion design audit, only for older long-format plans or when you ask about a spec: can each check fail, are the deliverables complete, could a fresh session build it
  - [`wrapup.md`](commands/wrapup.md) — end-of-session cleanup
  - [`next.md`](commands/next.md) — "where did we leave off?" session-opener
  - [`long-job.md`](commands/long-job.md) — before a session sleeps on a long job: register it so the dashboard follows it from its log (done / failed / progress)
  - [`vm-off.md`](commands/vm-off.md) — final dashboard snapshot, then switch this VM off now or when a job ends; never on weill
  - [`dashboard.md`](commands/dashboard.md) — one page on the mount across every session and program: working, waiting on Phil, just finished, stalled
  - [`commit-review.md`](commands/commit-review.md) — commit workflow with an appropriateness review (catches accidentally-leaked private content) before commit + push
  - [`phi-vet.md`](commands/phi-vet.md) — hard pre-commit gate for medical-data repos that scans files for PHI leakage (patient/encounter/study identifiers, sample row data, free-text excerpts, image files); `commit-review` escalates to this when working in an OMOP/NeuralFrame/EHR/DICOM context. Adapts to the machine (fail-closed): inert on machines in the PHI-FREE allowlist (`hooks/lib/is-phi-free-machine.sh`), active everywhere else
  - [`review-implementation.md`](commands/review-implementation.md) — runs the `evaluator` agent over the work against its spec (or an older plan), then applies the findings it agrees with
  - [`review-tests.md`](commands/review-tests.md) — test-coverage audit of uncommitted code against its spec or plan, by a fresh Claude subagent
  - [`read-plan.md`](commands/read-plan.md) — opens a spec or plan doc in your default `.md` app
  - [`open.md`](commands/open.md) — opens *any* file in the user's default app via `open <path>`; resolves the target by obviousness (just-touched file / explicit path → open directly; a description → search then open; ambiguous → confirm). General-purpose sibling of `read-plan`
  - [`nano-banana.md`](commands/nano-banana.md) — makes slide images (product-UI mockups, schematic visuals) with Gemini's image model called through Vertex AI with your own gcloud login; prompt-file format, the tested model, what to check in every image (misspellings, made-up names, IDs, dates) and how to fix it. Script: [`scripts/nano-banana/gen_image.py`](scripts/nano-banana/gen_image.py)
  - [`debate.md`](commands/debate.md) — structured adversarial debate for major design decisions where reasonable people disagree (cross-repo architecture, build system choices, data contract design); two parallel advocates, codebase-grounded arguments, main-agent moderation, synthesized decision doc
- `agents/` — subagent definitions loaded by Claude Code from `~/.claude/agents/`
  - [`evaluator.md`](agents/evaluator.md) — fresh-context reviewer with no edit rights: checks the work against the spec's checks and deliverables and returns PASS or NEEDS_WORK. Adapted from anthropics/cwc-long-running-agents (Apache-2.0)
- `hooks/` — Claude Code lifecycle hooks (separate from skills: hooks are shell scripts the harness fires automatically at events like `PreToolUse` / `SessionStart`, not invoked-by-intent skills)
  - [`phi-vet-gate.sh`](hooks/phi-vet-gate.sh) — `PreToolUse` hook that hard-gates `git commit` in medical-data repos until [`phi-vet`](commands/phi-vet.md) has signed off on the current staged tree (forces both PHI scan and explicit per-doc read-acknowledgement). Self-gates by machine (inert on PHI-free machines, so it's safe to install everywhere). See [`hooks/README.md`](hooks/README.md) for install.
  - [`lib/is-phi-free-machine.sh`](hooks/lib/is-phi-free-machine.sh) — shared fail-closed machine check (PHI-FREE allowlist) consulted by *both* the hook above and the [`phi-vet`](commands/phi-vet.md) skill, so they never disagree about where PHI tooling is active.
- [`CLAUDE.md`](CLAUDE.md) — global Claude Code instructions (interaction style, environment notes)
- [`claude_ops.md`](claude_ops.md) — operating standards shared across research repos: how to write to the user (plain English, no coined shorthand), the interview → spec → build → review → explainer workflow, code quality, git practices, pre-commit review pointers, skill composition discipline. Designed to be **symlinked into each repo as `docs/claude_ops.md`** so all repos reference the same source-of-truth (see [Setup → Once per repo](#once-per-repo) below).

## Setup

These skills assume Claude Code as the harness. Some reference companion tools (`codex` CLI, `gh`); install as needed.

Setup is two parts: **once per machine** to make the slash commands available, then **once per repo** to give that repo the operating standards. The mechanics behind each step are in [How it works](#how-it-works) below.

### Once per machine

Make the slash commands available globally:

```bash
git clone git@github.com:philadamson93/research-skills.git ~/code/research-skills
ln -s /path/to/research-skills/commands ~/.claude/commands
ln -s /path/to/research-skills/agents ~/.claude/agents
```

Set up Codex for the random code-review spot check in `/commit-review` (Codex for Education login;
the skill logs `not-installed` and carries on until this is done):

```bash
npm install -g @openai/codex && codex login
```

Updating is just `git -C ~/code/research-skills pull` — symlinks survive Claude Code restarts, no rebuild. Hooks are **not** installed by these symlinks; they need a `~/.claude/settings.json` entry per [hook](hooks/README.md).

> **Editing implication (for agents):** because `~/.claude/commands` is a *symlink* into this repo, editing `~/.claude/commands/<name>.md` edits this repo's `commands/<name>.md` **in place** — the change is live immediately *and* shows up as an uncommitted modification in `research-skills` (`git -C ~/code/research-skills status`). So a skill tweak is never "just a runtime change": commit + push it here (feature branch per `claude_ops.md`) or it's lost on the next `git pull`, and it won't reach other machines (e.g. the VM, whose `/next` reads its own clone) until pushed and pulled there.

### Once per repo

Give a repo the operating standards. Two steps — symlink the canonical file in, then import it from the repo's own `CLAUDE.md` so it loads into every session run from that repo:

```bash
cd <repo>
ln -sf /path/to/research-skills/claude_ops.md docs/claude_ops.md   # adjust to reach your research-skills clone
```

Then add to the repo's `CLAUDE.md` (create one at the repo root if it has none):

```markdown
## Operating standards

@docs/claude_ops.md
```

Commit both so collaborators and fresh checkouts pick them up (they only need `research-skills` cloned alongside):

```bash
git add docs/claude_ops.md CLAUDE.md && git commit -m "docs: wire in claude_ops.md operating standards"
```

## How it works

- **The symlink makes the file present; the `@`-import makes it load.** Claude Code auto-loads `CLAUDE.md` files (walking from the cwd up to root) plus `~/.claude/CLAUDE.md` — but never an arbitrary file under `docs/`. So the symlink alone governs nothing; the `@docs/claude_ops.md` line is what pulls the standards into the session (`@path` inlines that file's contents, and the read follows the symlink to the canonical source). The symlink earns its keep two ways: it gives `@docs/claude_ops.md` a stable target regardless of where `research-skills` is cloned, and it makes the `Reference: docs/claude_ops.md` breadcrumb at the top of plan docs resolve to a real file.

- **The relative symlink target** `../../research-skills/...` assumes `<repo>` and `research-skills` are siblings (both under `~/code/` or similar), since the link sits at `<repo>/docs/`. Adjust the depth if `docs/` lives elsewhere or the repo is checked out somewhere unusual.

- **Shortcut if you launch Claude from a parent folder.** If you run Claude from a workspace folder that sits *above* several repos, one `@research-skills/claude_ops.md` import in *that folder's* `CLAUDE.md` is inherited by every repo beneath it (CLAUDE.md loads the entire tree from cwd to root), so no per-repo wiring is needed. Convenient at scale, but it assumes the parent-folder launch pattern — the per-repo steps above are the portable default for working inside a single repo.

- **Session-start sync:** `git -C ~/code/research-skills pull --ff-only` at the start of a session picks up cross-machine updates. `claude_ops.md` documents this as a Session Start step (it asks before pulling when the local clone is even one commit behind `origin/main`).

## Adopted from elsewhere

Prefer an existing public skill over writing our own. Copy it in, pinned, with its source, commit and license in a header comment, then adapt it here. Updates come in only when we choose to pull them.

| File | Source | Commit | License |
|---|---|---|---|
| `commands/grill.md` | [mattpocock/skills](https://github.com/mattpocock/skills) `skills/productivity/grilling` | `49dd158` | MIT, (c) 2026 Matt Pocock — [`LICENSES/MIT-mattpocock-skills.txt`](LICENSES/MIT-mattpocock-skills.txt) |
| `agents/evaluator.md` | [anthropics/cwc-long-running-agents](https://github.com/anthropics/cwc-long-running-agents) `claude-code-config/.claude/agents/evaluator.md` | `ad107a9` | Apache-2.0, (c) 2026 Anthropic PBC — [`LICENSES/Apache-2.0.txt`](LICENSES/Apache-2.0.txt) |

## Notes

- `relay/` (the drill-down relay for the old interactive plan explainer) is retired: the explainer no longer has drill-down or feedback widgets. Kept only until it is deleted.

- [`review-plan.md`](commands/review-plan.md) looks for a repo-local checklist at `.claude/references/plan-review-checklist.md` — if present, it's loaded into the reviewer prompt to ground the audit in repo-specific contracts. Each project should author its own.
- Skills evolve; feedback / PRs welcome.
