---
name: audit-code
description: "Audit a project's data pipeline (clean -> assemble -> exhibits) for bugs, inconsistent definitions, DRY and readability, and agreement with the paper, then fix what is safe and ask about the rest. Gated: runs /check build+docs first and stops until those have no errors. Multi-agent (review lanes, adversarial verify, memo). Use when the user invokes /audit-code, or asks for a thorough code audit, a pipeline audit, 'make the code clean/DRY/auditable', or a replication-readiness review. For mechanical lint only use /check; for paper prose and claims use /audit-paper."
disable-model-invocation: true
---

# /audit-code — gated pipeline audit with fixes

The judgment half of a code audit. The mechanical half (layer discipline,
SCons completeness, absolute paths, helpers outside `source/lib/`, duplicated
functions, doc contract) lives in `/check` and must pass first: spending a
dozen agents on a pipeline that still fails a two-second lint wastes them and
buries real bugs under noise.

| Axis | Owner |
|---|---|
| Layers, build graph, paths, duplicate helpers, docs contract | `/check build`, `/check docs` (the gate) |
| Bugs, definitions, keys, grain, denominators, exhibit recoding, replication, readability, paper vs code | **this skill** (workflow lanes) |
| Paper prose, claims vs evidence | `/audit-paper` (gated on `/check paper`) |
| IAT comments | `/iat` |

Output is AI-generated: verified, but triage before acting.

## Arguments

- `/audit-code` — project from cwd.
- `/audit-code <slug>`
- `--lanes identity,coding,...` — subset (keys: `identity`, `coding`, `grain`,
  `denominators`, `exhibits`, `build`, `readability`, `paper`).
- `--report-only` — stop after the memo; apply nothing.
- `--full` — skip the staleness check below.

## Flow

### 1. Sync and scope

- `git fetch` and fast-forward the project repo; note uncommitted changes
  (yours vs other sessions'). Never audit a stale tree.
- Read `docs/decisions.md`, `docs/todo.md` and the project CLAUDE.md. Write
  the research question in one sentence.
- **Staleness check (as `/audit-paper`).** The last memo,
  `docs/reference/audit_code.md`, carries `audited-sha: <sha>`. Run
  `git diff --stat <sha> HEAD -- source/ SConstruct`; if nothing changed, say
  so and ask before spending agents (`--full` skips the question).
- List **owned paths**: files another live session or coauthor is changing
  (check the presence list and inbox). Lanes report on them; nobody edits them.

### 2. Gate: `/check build docs`

```bash
python3 $ROOT/research-kit/tools/check_build.py <slug> --json
python3 $ROOT/research-kit/tools/check_docs.py <slug> --json
```

Exit 1 = errors. First, sort `build.exhibit-reads-past-assemble`, the only
error that depends on whether a script feeds the paper:

- **Paper exhibit** (blocks): the script writes a file that the manuscript
  pulls in through `\input`, `\includegraphics` or the macro/numbers file, or
  it feeds such a file through another script. To check, grep the paper
  sources for the script's output paths; don't trust the folder it sits in.
- **Not a paper exhibit** (does not block): exploratory or robustness
  analyses (`source/analysis/` scripts whose outputs only feed
  `docs/analyses/`). Demote these errors to warnings and pass them to the
  workflow with the others. If such a script duplicates an assemble
  definition, the lanes still report the drift.

Every other error code blocks as below. Then:
1. Show the blocking errors grouped by code.
2. Propose the safe fixes from the `/check` build table (absolute paths,
   undeclared SCons inputs, SCons entries for missing scripts) as one plan;
   apply after one confirmation.
3. List the manual ones (layer violations, scripts without a rule, helpers to
   move) with evidence, and ask. A layer violation is fixed by moving the
   column into an assemble table, which can change results: treat it as a
   definition change.
4. Re-run the checks. **Do not start the workflow while either has blocking
   errors.**
   If the user wants to proceed anyway, they say so explicitly; record the
   skipped errors in the memo.

Warnings do not block; pass their summary to the workflow so lanes skip them.

### 3. Run the workflow

```
Workflow({
  scriptPath: "<abs path to this skill>/reference/audit_code_workflow.js",
  args: {
    project: "<slug>", dir: "<abs project root>",
    question: "<one sentence>",
    lanes: null,                      // or a subset
    owned: ["source/assemble/cand_poll_2020.py", ...],
    known: "<findings already known: open todo items, earlier audit>",
    check: "<one-line summary of remaining /check warnings>",
    paper: "paper/paper.tex"          // or null
  }
})
```

Lanes are given the code and `decisions.md`, never your own hypotheses (an
agent handed a conclusion tends to confirm it). Each finding must carry
file:line and, for data claims, a count. A skeptic per finding tries to
refute it; survivors go to one memo with three sections: mechanical fixes,
decisions for the author, paper text.

Save the memo to `docs/reference/audit_code.md` with `audited-sha: <HEAD at
run time>` on its first line (the anchor the next staleness check reads).

### 4. Apply, in this order

1. **Mechanical fixes** (no intended change to any number: dead code, unused
   scripts with no reader, identical duplicates into `source/lib/`, paths,
   comments): one plan, one confirmation, then apply.
2. **Decisions** (anything that changes a variable, sample, rule or which
   records count): ask the author, with counts and a recommendation, using
   AskUserQuestion for up to 4 at a time. Record each answer in
   `docs/decisions.md` with the author's words quoted.
3. **Paper text**: queue in the project's queued-edits file if the
   manuscript is frozen; otherwise propose edits.

Never edit owned paths; message their owner with the finding instead.

### 5. Rebuild, then diff

Fixes are not done until the pipeline is rebuilt and the outputs compared:

- Rebuild from the earliest changed layer (slow database queries first, in
  the background; the cheap downstream chain after).
- Check grains (one row per key), counts per cycle, and that no table lost or
  gained rows unexpectedly.
- Run the exhibits and diff the paper macros (`check_macros`, numbers.json):
  report every number that moved, with the fix that moved it.
- Estimates that are locked or pre-registered are re-locked **once**, after
  all data changes, by whoever owns them.

### 6. Close

Commit only your own files, per repo, with a message listing the fixes; then
re-run `/check build docs` and report it clean. Offer a second `/audit-code`
round on the cleaned code only if the first round changed definitions (a new
round on new code finds new things; a round on unchanged code re-finds old
ones).

## Lessons this skill encodes (from the 2026-12 electoral-justice audit)

- Audit the code you will ship: do the mechanical cleanup before the
  judgment round, not after.
- A fix is a hypothesis until the rebuild confirms it; several "fixes" moved
  numbers in unexpected directions and needed a second look.
- Definitions that differ between cycles or sources (2020 vs 2024 coding) are
  the most common serious bug class; give the coding lane both cycles side by
  side.
- Missing is not zero: most denominator bugs were `fillna(0)` on outcomes that
  were unobserved.
- Dead scripts are dangerous, not just untidy: one would have overwritten a
  live output if run.
