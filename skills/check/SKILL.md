---
name: check
description: "Audit a project or pipeline against workspace conventions AND propose fixes for everything found. Five modes: docs (doc-contract + source/build naming), ledgers (artifacts.yaml + validation.yaml + .run.json + cross-refs), cite (citation tokens against the registry + anchors + .bib), build (layer discipline, SCons completeness, absolute paths, duplicated helpers), paper (prose style lint + citations + number macros on the paper build). All are fast and deterministic: /check is the single home of mechanical checks, and the expensive audits (/audit-code, /audit-paper) refuse to start until the relevant /check modes have no errors. Default runs docs, ledgers, cite and build and proposes changes. Use when the user invokes /check, /check <mode>, /check <slug>, or asks to 'lint the docs', 'audit conventions', 'check citations', 'check the ledgers', 'check the build graph', 'lint the paper', 'clean up the docs'."
disable-model-invocation: true
---

# /check — Workspace convention audit (with proposed fixes)

Orchestrates the three **fast deterministic** project audits, **proposes
fixes for every finding**, and lets the user approve before any change
lands. Thin wrapper over the underlying tools — the skill's job is
**sequence, unified reporting, and the propose-then-apply interaction
shape**.

The default behavior is *propose-and-apply*, not read-only. Pass `--json`
when you want a raw report for tooling or CI.

| Mode | What it audits | Backing |
|---|---|---|
| `docs` | doc-contract presence, todo/done hygiene, thinking.md sections, source/build naming (incl. multi-output folder), pandas merge validate=, archive.md leakage, idea frontmatter | `research-kit/tools/check_docs.py` (deterministic, <2s workspace-wide) |
| `ledgers` | `artifacts.yaml` ↔ disk drift, `validation.yaml` pending/stale rows, `.run.json` sidecar provenance, doc ↔ artifacts.yaml cross-refs | `research-kit/tools/coverage.py` (deterministic; requires pyyaml) |
| `cite` | `[ns:key]` citation tokens against the workspace registry, internal anchors, and `.bib` files | `research-kit/tools/citations.py` (deterministic; lint only — no manifest sync) |
| `build` | Layer discipline per `rules/build_layers.md` (exhibits and analysis read only `build/assemble/` and terminal outputs; no stage reads a later layer; one assemble table per grain), SCons completeness (rules naming missing scripts, scripts with no rule, literal inputs missing from their rule; `--dry-run` also runs `scons -n`), machine-specific absolute paths, shared helpers outside `source/lib/`, identical function bodies across files | `research-kit/tools/check_build.py` (static, per repo ~2s; `--dry-run` slower) |
| `paper` | Prose style (`style_lint.py`, warning and above), citations, number macros, merged into one report for the paper build | `research-kit/tools/check_paper.py <slug> [--build paper/x.tex]` (project-scoped) |

For IAT (INTENT / REASONING / ASSUMES / SOURCE) comment compliance, see
`/iat` — that audit is LLM-driven and slower, kept as its own skill so
`/check` stays fast.

**Gate contract (used by `/audit-code` and `/audit-paper`).** Every backing
tool exits 1 when it has any *error* and 0 otherwise (warnings and info never
fail), and `--json` prints `{"workspace": {...}, "repos": [{"scope",
"errors", "warnings", "info"}]}` with each finding `{code, msg, path}`. A
calling skill runs the tool with `--json`, stops on exit 1, and reports the
`errors` list grouped by `code`. Gate modes: `/audit-code` gates on `build`
and `docs`; `/audit-paper` gates on `paper`.

For manifest regeneration (`docs/refs/manifest.toml`), see `/cite-sync` —
that's a write action, not an audit.

## How to invoke

| Form | What it does |
|------|--------------|
| `/check` | All three modes for the current project (inferred from cwd) or workspace-wide; **propose fixes and ask before applying** |
| `/check <slug>` | All three modes against a single project/pipeline |
| `/check docs` | Docs mode only |
| `/check ledgers` | Ledgers mode only |
| `/check cite` | Citation mode only |
| `/check build` | Build-graph mode only |
| `/check paper [<slug>] [--build paper/x.tex]` | Paper mode (project-scoped; not in the default run) |
| `/check <mode> <slug>` | One mode, one repo |
| `/check --full` | Show every instance in the report (not the grouped summary) |
| `/check --json` | Raw JSON output, no proposals — for CI, tooling, or "just tell me how dirty it is" |

## Finding the workspace root

Workspace root contains `CLAUDE.md` alongside `projects/`, `pipelines/`,
`ideas/`, `research/`. Search upward from cwd; project root is
`$ROOT/projects/<slug>/`. If neither cwd nor an explicit slug resolves, fail
with a useful message.

## Procedure

### 1. Resolve mode and scope

- Mode: `docs`, `ledgers`, `cite`, `build`, `paper`, or `all` (default: docs, ledgers, cite, build — `paper` runs only when asked, since it lints prose). If the first
  positional arg matches a mode keyword, treat it as the mode; otherwise
  treat it as a slug and use mode `all`.
- Scope: explicit slug, cwd's project, or workspace-wide if neither.

### 2. Run the underlying tool(s)

For each requested mode:

```bash
# docs
python3 $ROOT/research-kit/tools/check_docs.py [<slug>] --json

# ledgers (project-scoped only — no workspace-wide rollup)
python3 $ROOT/research-kit/tools/coverage.py --project $PROJ --json

# cite (lint mode; --sync is /cite-sync's responsibility)
python3 $ROOT/research-kit/tools/citations.py [<slug>] --json

# build (add --dry-run to also run `scons -n`)
python3 $ROOT/research-kit/tools/check_build.py [<slug>] --json

# paper (project-scoped)
python3 $ROOT/research-kit/tools/check_paper.py <slug> [--build paper/x.tex] --json
```

If any tool errors, surface the traceback — do not silently fall back. If
`coverage.py` is missing, surface a hint to clone `research-kit`. If
`pyyaml` is missing, tell the user to `pip install pyyaml`; don't try to
install it yourself.

### 3. Render the focused report

Open with a one-line summary: `N gaps across {docs, ledgers, cite}` and
the totals.

For each mode, group findings by code and show counts + first 3 examples,
truncating with `… +N more`. `--full` enumerates every instance.

Use the underlying tool's grouped output for all three modes.

### 4. Propose fixes

This is the default. For every finding, derive a concrete fix (or a routed
follow-up). The interaction shape differs by mode because the work differs:

**Docs (`/check docs`): enter plan mode with the full fix list.**

Each finding gets a templated fix from `fixes.md` (sibling file). Build the
complete plan as a numbered list grouped by repo, then call `EnterPlanMode`
with the plan. The user sees every change at once and approves or redirects
before any edit lands. On approval, execute the file ops (renames, moves,
new files, merge `validate=` insertions) and commit per repo with the
message format in `fixes.md`. Findings without a templated fix
(`.merge() validate=` value choice, `archive.leakage`) go in a
**Manual review** section at the end
of the plan — surfaced but not auto-applied. Common fixes:

| Gap | Default fix |
|---|---|
| `doc.missing` | Create the file with the canonical heading template |
| `doc.unallowed` | Rename to canonical (e.g. `todos.md` → `todo.md`) or move to `briefs/`/`notes/`/`reference/` based on content |
| `*.naming-violation` | `mkdir` the script-named folder and `git mv` the sibling outputs into it |
| `*.orphan` / `*.orphan-folder` | Either rename the script to match, or delete the orphan (ask which) |
| `source.no-output` (data layers) | No fix — surface as manual ("build may be unbuilt") |
| `source.merge.no-validate` | Manual review — pick `one_to_one`, `many_to_one`, etc. per call |
| `project.no-claude-md` | Create `CLAUDE.md` at project root with a one-line summary + pointer to `docs/summary.md` |
| `gitignore.no-build` | Add `build/` to `.gitignore` (create the file if missing) |
| `decisions.bad-header` | Rewrite the header to `## YYYY-MM-DD — <title>` (em-dash). Auto-fix if the date is parseable; manual otherwise |
| `handoff.bad-filename` | `git mv` to `<ISO-timestamp>_<short-tag>.md` (manual: pick the right tag) |
| `source.underscore-cited` | Manual review — either rename the script to drop the underscore (and let it be a real artifact) or rewrite the citing doc to point elsewhere |
| `analysis.design.unknown-key` | Manual review — either fold the value into an allowed `design:` key (or `notes`), or, if it recurs across analyses, add the key to `docs/reference/analysis-schema.yaml` |
| `stale.runtime-disclaimer` | Auto — delete the `NOT runtime-tested` / `parse-checked only` line. The affordance was retired 2026-05-29 (see `research/rules/synthetic_and_bypasses.md`); the disclaimer is residual text, not a live convention. /check flags residue only; the queue/export skill (e.g. `/connect-run`) gates new scripts on the actual runtime test |

**Ledgers (`/check ledgers`): numbered list, per-gap apply/skip/quit.**

Plan mode is a bad fit here because most ledger gaps route to *other gated
skills* (`/findings --update`, `/hypothesis --extend`, `/validate-section`).
Wrapping those in plan mode means double-gating. Instead, present a
numbered list of suggested follow-ups; the user picks which to invoke, and
each child skill runs its own approval flow. Common routes:

| Gap | Routed follow-up |
|---|---|
| entries with missing artifact on disk | Fix the `path` field (or delete the entry) — surface diff |
| entries with missing producing script | Fix the `script` field |
| entries with empty `cited_in` (load-bearing) | `/findings --extend` |
| `build/{table,figure}` files not indexed | Append to `artifacts.yaml` |
| scripts missing IAT | `/iat <script>` |
| pending validation rows older than 60d | `/validate-section` |
| stale validation rows (hash drift) | `/validate-section` |
| sidecars with `commit_dirty: true` | Commit and re-run, or document the dirty state |

**Cite (`/check cite`): enter plan mode for auto-fixable; manual review for the rest.**

Mix of deterministic and judgment-call findings. Build the plan from the
deterministic ones; surface the others in a **Manual review** section.

| Code | Auto / manual | Default proposal |
|---|---|---|
| `cite.malformed` | Auto | Deterministic transform: lowercase ns, kebab-case key. Show old → new diff per occurrence |
| `cite.prose-style` | Manual | Prose author-year citation (e.g. `Smith (2020)`) — replace with `[cite:<bibkey>]`. Surface each occurrence with the surrounding line; user picks the bibkey (or adds a bib entry if missing). High-false-positive risk for paper drafts that paraphrase quoted titles; treat as a soft prompt, not a blocker |
| `cite.orphan-manifest` | Auto | Run `/cite-sync <slug>` — regenerates the manifest from the live cited set, so the orphan entry drops out atomically (don't hand-edit the TOML) |
| `cite.missing-from-manifest` | Auto | Run `/cite-sync <slug>` — adds the missing entry by regenerating from the live cited set. Group multiple `cite.missing-from-manifest` + `cite.orphan-manifest` findings for the same project into a single `/cite-sync` invocation |
| `cite.unresolved-external` | Manual | Surface the missing `[ns:key]`; ask the user to add a registry entry (title, description, optional path) |
| `cite.unresolved-internal` | Manual | Show the expected anchor (`- id: ns:key` or `\label{ns:key}`) and point at the doc where the citation lives |
| `cite.unresolved-bib` | Manual | Show the `[cite:key]` and ask for a `.bib` stub |
| `cite.unknown-namespace` | Manual | Either a typo (suggest closest valid one) or a new namespace proposal — surface for review |
| `cite.registry-dangling` | Manual | The registry entry's `path` no longer exists. Ask the user to update or remove |
| `anchor.duplicate` | Manual | Two anchors with the same ID in the same scope (docs/ globally, or a single .tex file). Ask the user which to rename — show both occurrences |

For manifest regeneration use `/cite-sync` (write action, not part of the
audit flow).

**Build (`/check build`): plan mode for the safe fixes; manual review for the rest.**

The fix often needs a judgment the static check cannot make (is a script
without a rule dead, or live and run by hand?), so only path and declaration
fixes are proposed as edits; everything that deletes code or moves a
definition is manual review.

| Code | Auto / manual | Default proposal |
|---|---|---|
| `build.absolute-path` | Auto | Replace with a path resolved from the repo (`Path(__file__).resolve().parents[k] / ...`, or a constant in the project's `path.py`/config); one shared constant per project, not per script |
| `build.absolute-libpath` | Auto | Drop the `.libPaths(...)` line; document `R_LIBS` in the project README/CLAUDE.md |
| `build.scons-missing-script` | Auto | Delete the SCons entry (the script is gone); if the target is still read somewhere, manual instead |
| `build.undeclared-input` | Auto | Add the path to the script's SCons rule `source=[...]` |
| `build.script-without-rule` | Manual | Grep for readers of its outputs. No reader → propose `git rm`. Readers → add a rule. Show the evidence for each |
| `build.exhibit-reads-past-assemble` / `build.reads-later-layer` | Manual | Name the assemble table that should carry the column (or the layer the script belongs in); the move is a definition change |
| `build.helper-outside-lib` | Manual | `git mv` the module to `source/lib/` and update imports (and SCons deps); propose as one batch per project |
| `build.duplicate-function` / `build.same-name-function` | Manual | Name the shared home (`source/lib/<module>.py`) and the copies to delete; check the copies have not drifted on purpose |
| `build.writes-other-layer` / `build.assemble-*` | Manual | Rename or move per `rules/build_layers.md` |

**Paper (`/check paper`): manual review, routed.** Style findings go to
`/style-review` or a direct edit the user approves (respect any manuscript
freeze); cite findings use the cite table above; macro findings are fixed in
the number-producing script, never by editing the macro file.

### 5. Closing summary

Always end with:

- N gaps surfaced; K approved & applied; L skipped or routed; M flagged as
  manual review.
- Per-repo commit summary (if docs-mode applied any fixes).
- Recommended next step if any ✗ items remain.
- The raw commands so the user can re-run for a passive view:
  - `python3 research-kit/tools/check_docs.py [<slug>] --json`
  - `python3 research-kit/tools/coverage.py --project <path> --json`
  - `python3 research-kit/tools/citations.py [<slug>] --json`
  - `python3 research-kit/tools/check_build.py [<slug>] --json`
  - `python3 research-kit/tools/check_paper.py <slug> --json`

## Guardrails

- **Always propose, never auto-apply.** `--json` is the only mode that skips proposals; even there, exit on a non-zero error count for CI gating.
- **Use plan mode for docs and the auto-fixable cite findings.** A unified plan beats per-gap walking — the user sees the whole shape and can redirect in one step.
- **Don't wrap routed skills in plan mode.** When a ledger gap routes to `/findings --update`, let that child skill handle its own approval — chaining plan-mode invocations confuses the gate.
- **Don't invoke `/next` from here.** `/check` is a static audit. If a gap reads like new analysis work, surface it as a `/next` candidate hint, but don't start `/next`.
- **Don't try to fix things outside the listed gaps.** Scope is bounded.
- **For IAT, route to `/iat`.** It's kept separate so `/check` stays fast.

## When to run

- **Before a `/next` session** — clears drift so propagation in step 5 doesn't compound it.
- **After a parser/data refresh** — sidecar dirty flags, broken artifact paths, and stale validation rows surface together.
- **After a script rename or directory move** — broken artifact/script paths and naming violations fire immediately.
- **Weekly** — the signal degrades cleanly when nothing's wrong, so a no-news run is a feature, not a problem.

## Common failure modes

- **`coverage.py` not found.** The project may not have `research-kit` cloned as a sibling. Tell the user to clone it.
- **`pyyaml` missing.** Tell the user to `pip install pyyaml` (or use the project's virtualenv).
- **Project has no `CLAUDE.md` or `docs/`/`source/` directories.** Auto-detect fails. Pass `<slug>` explicitly, or surface that the project isn't structured per the workspace conventions.
