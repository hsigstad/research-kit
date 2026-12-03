---
name: scope-idea
description: "Scope a new research idea before committing to it: fan out three parallel scouts (institutional setting, academic literature, candidate identification strategies), synthesize a one-page scoping memo, then adversarially red-team it for the single killer objection. Use when the researcher says '/scope-idea <idea>' or wants a fast structured go/no-go on a fresh research idea."
---

# /scope-idea — structured go/no-go on a new research idea

A small **multi-agent workflow** that pressure-tests a research idea before you
invest in it. Three scouts run **in parallel** (institutions, literature,
identification strategies), a single synthesizer collapses them into a one-page
memo, and a hostile referee hunts the **one** objection most likely to kill it.

Design rationale (why this shape): discovery is read-heavy and parallelizable,
so the scouts fan out; synthesis is reasoning-dense and tightly coupled, so it
runs single-threaded on one agent; the red-team is an O-ring verification gate —
cheap to run, catches the weakest link before any real cost is sunk. See
`reference/scope_idea_workflow.js` for the annotated script.

This is a **scoping** tool, not a literature review or a design doc. It is
deliberately shallow and fast (5 agents). For a deep literature pass use
`/literature`; to draft the identification design use `/theory` and the
`methods/` notes; to capture the idea formally use `/idea`.

## Arguments

- `/scope-idea <idea text>` — scope the idea described in the argument.
- `/scope-idea` — if invoked bare, ask the researcher for the one- or two-
  sentence idea, plus any setting/data/collaborator context, before running.

## What this skill does (the flow)

1. **Gather the inputs.** You need: the idea (one or two sentences), and —
   if the researcher mentioned them — a line of extra context (setting, data
   already in hand, collaborators) and the slug of any related existing project
   so the scouts can anchor. Don't over-collect; a sentence is enough to start.
2. **Run the workflow** via the bundled script (next section).
3. **Report to the researcher** (do not persist anything yet): the sharpened
   question, the recommended identification strategy, the red-team's killer
   objection + severity, and the one check that would settle it. Lead with the
   red-team verdict — that is the decision-relevant output.
4. **Offer to persist.** If the researcher wants to keep it, promote it to an
   idea via the `/idea` skill (frontmatter + `ideas/index.md` entry), pasting
   `memo.memo_markdown` as the body and recording the killer objection under
   the idea's risks. Do not write files or commit unprompted.

## Running the workflow

The args-driven script lives at `reference/scope_idea_workflow.js` (relative to
this skill). Invoke it with the `Workflow` tool, passing **real JSON** as `args`
(never a stringified blob):

```
Workflow({
  scriptPath: "<abs path to this skill>/reference/scope_idea_workflow.js",
  args: {
    idea:    "Do specialized anti-corruption courts deter municipal graft, identified off close-election timing of their rollout?",
    context: "Have the CGU random-audit panel and TSE close-election margins already.",
    project: "audit"
  }
})
```

- `idea` is required; `context` and `project` are optional (pass `null` or omit).
- The workflow runs in the background and returns
  `{ idea, scouts, memo, verdict }`. `memo` is a structured object
  (`sharpened_question`, `best_id_strategy`, `top_risk`, `memo_markdown`);
  `verdict` is `{ killer_objection, severity, what_would_settle_it }`.
- It is intentionally small (5 agents). To re-run after editing the script,
  re-invoke with the same `scriptPath`; use `resumeFromRunId` to replay the
  cached scouts and only re-run synthesis/red-team.

## Notes

- Output is AI-generated and deliberately fast — **triage before acting**. The
  scouts do not have your data in hand; treat the institutional and literature
  claims as leads to verify, not findings.
- The red-team is prompted to be hostile by design. A `surmountable` verdict is
  the green light; `fatal` means stop and rethink the question, not the method.
