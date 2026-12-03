---
name: audit-paper
description: "Conduct the full pre-submission AI audit of a paper in one pass: deterministic linters, then parallel per-section validation (script<->prose), optionally composing the referee-panel mechanical lenses, synthesized into one ranked triage memo. With --fix, auto-applies a conservative deterministic fix tier (mechanical style + stale-macro regeneration), verifies, and commits it, leaving only judgment calls for the author. Use when the researcher says '/audit-paper' or wants every AI check run over a paper before submission. A conductor over existing skills — it does not replace /referee-panel, /findings-audit, or /validate-section."
disable-model-invocation: true
---

# /audit-paper — one-pass AI audit of a paper

A **conductor** that runs the project's AI audit axes over a paper and
consolidates them into a single triage memo. The one genuinely new thing it
adds is **parallel** per-section validation (the existing `/validate-section
--all` runs serially); everything else it **composes rather than reimplements**.

## Relationship to the existing audit suite (read this first)

The workspace already has substantial paper-audit infrastructure. `/audit-paper`
sits on top of it and must not duplicate it:

| Axis | Owning skill / tool | What `/audit-paper` does with it |
|---|---|---|
| Script ↔ prose validation, per section | `/validate-section` (serial `--all`, writes `docs/validation.yaml`) | **Parallelizes it** — one agent per section, read-only; this skill does the single ledger write afterward |
| Mechanical failure-mode red-team (12 lenses) | `/referee-panel` (multi-agent workflow) | **Composes it** via `--full-suite` (calls its workflow; does not re-implement the lenses) |
| Findings vs external evidence | `/findings-audit` (has a confirmation gate) | **Left as a sibling** — run it separately; the memo links to it. Not folded in (its gate + corpus discovery aren't workflow-shaped) |
| Prose / style | `/style-review`, `/style-check` | Light per-section prose pass folded into the section agents; deep prose review stays `/style-review` |
| Deterministic checks | `style_lint.py`, `citations.py`, `check_macros`, `check_docs.py`, `numbers.json` | **Run up front by this skill** (fast, authoritative) and fed into the synthesis |
| Community-persona referee reports | `docs/reference/referee_reports/R*.md` | Untouched — a different (reviewer-community) axis |

Output is AI-generated: **triage before acting.**

## Arguments

- `/audit-paper` — infer the project from cwd; audit its primary maintained
  build. Confirm the build if ambiguous (check the project `CLAUDE.md` for which
  build is maintained vs archived).
- `/audit-paper <build>` — audit a specific build, e.g. `paper/oe.tex`.
- `/audit-paper --sections <a,b,c>` — restrict to named section slugs.
- `/audit-paper --full-suite` — also compose the `referee-panel` mechanical
  lenses (adds ~15 agents; use for a real pre-submission sweep).
- `/audit-paper --fix` — after the audit, auto-apply the **conservative**
  deterministic fix tier (see "Fixing" below), verify, commit, and report what
  was fixed vs. what needs your judgment. Report-only without this flag.

## What this skill does (the flow)

1. **Resolve the build and sections.** Find the maintained driver `.tex` and read
   `build/paper/section_deps.json` — its top-level keys are the section slugs and
   each entry lists that section's `type`, backing `scripts`, `figures`, `tables`.
   This is the authoritative section list passed to the workflow. If the project
   has no `section_deps.json` or no `docs/validation.yaml`, it hasn't opted into
   the validation ledger — tell the user and stop (do not bootstrap mid-audit).
2. **Write the one-liner.** Distill the thesis to one sentence (abstract + intro).
3. **Run the deterministic linters first** (cheap, authoritative) and capture a
   short summary to feed the synthesis:
   ```bash
   python3 ~/research/research-kit/tools/style_lint.py <build> --format json --severity warning
   python3 ~/research/research-kit/tools/citations.py <project>
   # + check_macros / check_docs as the project supports
   ```
4. **Run the workflow** (next section), passing the resolved sections, the
   one-liner, and the linter summary.
5. **Write the ledger — single writer.** The section agents returned ledger
   entries but wrote nothing (avoiding a concurrent-write race on
   `docs/validation.yaml`). Now, in this one session, apply
   `result.sections[*].ledger_entries` to `docs/validation.yaml` per the
   conventions in `research-kit/meta/validation_ledger.md`, section by section.
6. **Persist the memo.** Write `result.memo.memo_markdown` to
   `docs/reference/audit_paper_<build>.md` with a provenance header (build,
   axes run, blocking/major/minor counts, date, "AI-generated — triage" note).
7. **Report**: counts, the blocking issues, and where axes **converged**
   (convergence = signal). Offer to commit. Do not commit unprompted.

## Running the workflow

The args-driven script lives at `reference/audit_paper_workflow.js`. Invoke with
the `Workflow` tool, passing **real JSON** as `args`:

```
Workflow({
  scriptPath: "<abs path to this skill>/reference/audit_paper_workflow.js",
  args: {
    project:    "deterrence",
    dir:        "/workspace/projects/deterrence",
    paper_dir:  "/workspace/projects/deterrence/paper",
    sections:   [ /* from section_deps.json: {slug,type,heading,scripts,figures,tables} */ ],
    one_liner:  "Accuracy-equivalent ML vs LLM predictors have opposite incentive properties ...",
    linters:    "<short summary of style_lint/citations/check_macros output>",
    full_suite: false,
    referee:    null   // when full_suite: { scriptPath: "<abs>/referee-panel/reference/panel_workflow.js", args: {...} }
  }
})
```

- Returns `{ sections, referee, memo }`. `sections[*].ledger_entries` drive step 5;
  `memo` drives steps 6–7.
- Default is the section axis only. `--full-suite` sets `full_suite: true` and
  fills `referee` with the referee-panel script path + its args (resolve those
  the way `/referee-panel` does).
- Re-run by re-invoking with the same `scriptPath`; `resumeFromRunId` replays the
  per-section agents and only re-runs synthesis.

## Fixing (`--fix`): the conservative deterministic tier

Goal: the author spends attention only on judgment calls. The audit identifies
and classifies; **the fixes themselves are deterministic commands this session
runs** — no LLM edits the paper in conservative mode, so every change is
reproducible and revertable. Two classes only; everything else is reported.

Run this AFTER step 5 (ledger) and BEFORE step 6 (memo), only when `--fix` is set:

1. **style-mechanical** — run the deterministic linter's own fixer over the build
   sources; it makes exactly the edits it would otherwise flag:
   ```bash
   python3 ~/research/research-kit/tools/style_lint.py <build> --fix
   ```
   (Covers curly quotes, double spaces, dash style, banned AI-tell words,
   trailing whitespace. These are `result.memo.auto_fixable` items of
   `class: style-mechanical` — but the linter is authoritative; run it globally.)
2. **stale-macro-regen** — for each `auto_fixable` item of `class:
   stale-macro-regen`, regenerate the number from its authoritative source
   (re-run the project's number-generation target, e.g. the `numbers.json` /
   SCons build step that produces that macro). **Do not hand-edit a number.** If
   the project has no such regeneration target, demote the item to needs-judgment
   and report it — do not touch the value.
3. **Verify gate.** Re-run the deterministic checks and confirm the fixes stuck
   and nothing broke:
   ```bash
   python3 ~/research/research-kit/tools/style_lint.py <build> --severity warning   # expect clean
   # rebuild the paper / re-run the number check; confirm it still compiles
   ```
   Any fix that fails verification (lint not clean, build breaks, macro still
   mismatched) → **revert that file and demote the item to needs-judgment.** A
   fix that breaks the build is worse than the original finding.
4. **Commit — isolated and explicit.** Stage only the files the fixes touched
   (never `git add -A`/`.` — shared tree), commit alone on `main` with a clear
   label so the diff is reviewable and revertable independently of the author's
   work:
   ```bash
   git -C <dir> add <explicit paths touched>
   git -C <dir> commit -m "audit-paper --fix: mechanical style + stale-macro regen (<build>)"
   ```
   End the commit body with the standard co-author trailer. Report the sha so
   `git revert <sha>` is one step.
5. **Report**: the N fixes applied (with file + before→after for macros), then
   the needs-judgment memo (M items) — that is the only part that wants the
   author's attention.

Boundary (conservative, by the author's choice): numbers where the *script* may
be wrong, uncited numbers, claim↔evidence gaps, prose/voice/sentence-length,
citation-token repairs, and structural/`check_docs` issues are **never
auto-fixed** — they go in the memo.

## Notes

- **No agent writes files.** The read-only contract is deliberate: it keeps the
  parallel fan-out safe against the shared-ledger write race, and under `--fix`
  the deterministic fixers run serially in this one session (single writer). If
  you ever add LLM fixers, serialize them or give each a worktree.
- Prose-only sections (no macros/figures/tables) produce little — that's correct;
  `/validate-section` skips them too.
- For the evidence axis, run `/findings-audit` separately; for deep prose, run
  `/style-review`. The memo should link to both rather than pretend to cover them.
