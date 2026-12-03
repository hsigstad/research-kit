export const meta = {
  name: 'audit-paper',
  description: 'Conduct the full AI audit of a paper: parallel per-section validation (read-only) + optional mechanical-lens red-team, synthesized into one triage memo. Composes existing skills; does not reimplement them.',
  phases: [
    { title: 'Sections', detail: 'parallel: one agent per section runs validate-section checks, read-only' },
    { title: 'Paper-wide', detail: 'optional (--full-suite): compose the referee-panel mechanical lenses' },
    { title: 'Synthesize', detail: 'single editor: dedup across axes + linters into one ranked triage memo' },
  ],
}

// === args (real JSON, resolved and passed by the /audit-paper skill) =====
//   project    : string   slug, e.g. "deterrence"
//   dir        : string   project root (ledger + docs live here)
//   paper_dir  : string   where the build sources live, e.g. "<dir>/paper"
//   sections   : array    [{slug, type, heading, scripts:[], figures:[], tables:[]}]
//                          resolved from build/paper/section_deps.json by the skill
//   one_liner  : string   the paper's thesis in one sentence (orients every agent)
//   linters    : string   pre-run deterministic linter summary (style_lint/citations/
//                          check_macros), gathered by the skill BEFORE launching
//   full_suite : bool     if true, also compose the referee-panel mechanical lenses
//   full       : bool     if true, ignore each section's last_ai_pass_sha cache
//   referee    : object|null  { scriptPath, args } passthrough to the referee-panel workflow
// The runtime may hand `args` through as a JSON string rather than an object
// (a documented Workflow foot-gun). Normalize defensively so any caller works.
const cfg = (typeof args === 'string' ? JSON.parse(args) : args) || {}
if (!Array.isArray(cfg.sections) || !cfg.sections.length) {
  throw new Error('audit-paper: args.sections (from section_deps.json) is required')
}
const oneLiner = cfg.one_liner || '(no thesis one-liner supplied)'
const paperDir = cfg.paper_dir || cfg.dir

// Shared contract so section agents return LEDGER DATA, never write it.
// (The main session performs a single serialized write after the workflow returns —
// N agents writing docs/validation.yaml concurrently would be a shared-index race.)
const SECTION_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['slug', 'checks_run', 'ledger_entries', 'findings'],
  properties: {
    slug:       { type: 'string' },
    checks_run: { type: 'array', items: { type: 'string' },
                  description: 'which applicable checks actually ran for this section' },
    ledger_entries: {
      type: 'array',
      description: 'what the skill should RECORD in docs/validation.yaml for this section',
      items: {
        type: 'object', additionalProperties: false,
        required: ['script', 'check', 'status'],
        properties: {
          script: { type: 'string' },
          check:  { type: 'string' },
          status: { type: 'string', enum: ['pass', 'fail', 'cannot_verify'] },
          note:   { type: 'string' },
        },
      },
    },
    findings: {
      type: 'array',
      items: {
        type: 'object', additionalProperties: false,
        required: ['severity', 'kind', 'location', 'summary', 'auto_fix_class'],
        properties: {
          severity: { type: 'string', enum: ['blocking', 'major', 'minor'] },
          kind:     { type: 'string', enum: ['numerical', 'claim-script-mismatch', 'stale-macro', 'uncited-number', 'prose'] },
          location: { type: 'string', description: 'section slug + anchor/line' },
          summary:  { type: 'string' },
          suggested_fix: { type: 'string' },
          // CONSERVATIVE auto-fix tier. Only two classes are deterministically
          // fixable by the main session with a provable source of truth; when
          // in any doubt, classify needs-judgment (a false escalation costs a
          // glance, a wrong auto-edit to a paper costs credibility).
          auto_fix_class: {
            type: 'string',
            enum: ['style-mechanical', 'stale-macro-regen', 'needs-judgment'],
            description: 'style-mechanical = a deterministic style_lint fix (quotes/spaces/dashes/AI-tell words). stale-macro-regen = a \\macro / numbers.json value that disagrees with the authoritative source script and is safe to REGENERATE from source (not a case where the script itself might be wrong). needs-judgment = everything else, and the default whenever uncertain.',
          },
          cannot_verify_reason: { type: 'string', description: 'if status rests on an artifact the agent could not reach, name it' },
        },
      },
    },
  },
}

// === PHASE 1 — PER-SECTION VALIDATION (parallel, READ-ONLY) ==============
// The genuinely new orchestration: validate-section only has a SERIAL --all
// mode. Sections are independent (sparse dependency) -> fan out. Each agent
// follows the canonical validate-section procedure so logic doesn't drift,
// but RETURNS its ledger entries instead of writing them.
phase('Sections')
const sectionResults = await parallel(cfg.sections.map((sec) => () => {
  // Accept the native build/paper/section_deps.json entry shape (label,
  // title, backing_scripts, macros, figures) with legacy fallbacks.
  const slug    = sec.label || sec.slug || '(unknown)'
  const heading = sec.title || sec.heading || ''
  const stype   = sec.type || sec.level || 'unknown'
  const scripts = sec.backing_scripts || sec.scripts || []
  const macros  = sec.macros || []
  const figures = sec.figures || []
  const tables  = sec.tables || []
  return agent(
  `You are validating ONE subsection of a paper, read-only. Do NOT write any file.

Paper thesis: ${oneLiner}
Section: ${slug}${heading ? ` ("${heading}")` : ''} [${stype}]
Project dir: ${cfg.dir}
Paper sources dir: ${paperDir}
Backing scripts: ${JSON.stringify(scripts)}
Macros defined here: ${JSON.stringify(macros)}
Figures: ${JSON.stringify(figures)}  Tables: ${JSON.stringify(tables)}

FOLLOW the canonical procedure in
  research-kit/skills/validate-section/SKILL.md
and the ledger conventions in research-kit/meta/validation_ledger.md.
${cfg.full ? 'Run every applicable check over the whole section (ignore any last_ai_pass_sha cache).' : "Honor this section's last_ai_pass_sha incremental cache if present: focus on what changed since the last pass."}
Read this section's prose from the paper sources and read its backing scripts.
Run every applicable check for THIS section: numerical claims vs what the
scripts actually compute, the \\macro values listed above vs numbers.json /
source freshness, figure/table values vs source, and any number stated in prose
that no script backs. Add a light prose pass against
research-kit/rules/writing_style.md for claims that overstate what the evidence shows.

Return structured results ONLY (no file writes): the ledger entries the skill
should record for this section, and a findings list. Mark status cannot_verify
(not pass) whenever a check rests on an artifact you could not reach, and name
that artifact in cannot_verify_reason.

For EACH finding set auto_fix_class CONSERVATIVELY: 'style-mechanical' only for
a deterministic style_lint-class fix; 'stale-macro-regen' only when a macro/
numbers.json value disagrees with the authoritative source script and is safe
to regenerate from source; otherwise 'needs-judgment'. A prose number that
disagrees with a script where the SCRIPT might be wrong, an uncited number, or
any claim-vs-evidence gap is ALWAYS needs-judgment. When in doubt, needs-judgment.
Be terse and specific.`,
    { label: `section:${slug}`, phase: 'Sections', schema: SECTION_SCHEMA }
  )
})).then((r) => r.filter(Boolean))

// === PHASE 2 — PAPER-WIDE MECHANICAL LENSES (optional composition) =======
// Do NOT reimplement referee-panel; CALL it. One level of nesting is allowed.
let refereePanel = null
if (cfg.full_suite && cfg.referee && cfg.referee.scriptPath) {
  phase('Paper-wide')
  try {
    refereePanel = await workflow({ scriptPath: cfg.referee.scriptPath }, cfg.referee.args)
  } catch (e) {
    log(`referee-panel composition failed (${e.message}); continuing with section axis only`)
  }
}

// === PHASE 3 — SYNTHESIZE ================================================
// One editor dedups across the section axis, the mechanical lenses, and the
// deterministic linters into a single ranked triage memo.
phase('Synthesize')
const allSectionFindings = sectionResults.flatMap((s) => (s.findings || []).map((f) => ({ ...f, slug: s.slug })))
const refereeMemo = refereePanel && refereePanel.memo ? refereePanel.memo : '(referee-panel not run)'

const MEMO_SCHEMA = {
  type: 'object', additionalProperties: false,
  required: ['counts', 'blocking', 'auto_fixable', 'memo_markdown'],
  properties: {
    counts:   { type: 'object', description: 'blocking/major/minor totals after dedup' },
    blocking: { type: 'array', items: { type: 'string' }, description: 'the issues that must be fixed before submission' },
    convergence: { type: 'array', items: { type: 'string' }, description: 'issues flagged by more than one axis (strong signal)' },
    // The conservative deterministic-fix worklist for the skill (used only
    // under --fix). Everything NOT here stays in the judgment memo.
    auto_fixable: {
      type: 'array',
      description: 'findings whose auto_fix_class is style-mechanical or stale-macro-regen, deduped',
      items: {
        type: 'object', additionalProperties: false,
        required: ['class', 'slug', 'target', 'summary'],
        properties: {
          class:   { type: 'string', enum: ['style-mechanical', 'stale-macro-regen'] },
          slug:    { type: 'string', description: 'section slug' },
          target:  { type: 'string', description: 'the file / macro / numbers.json key the deterministic fix touches' },
          summary: { type: 'string' },
        },
      },
    },
    memo_markdown: { type: 'string', description: 'the consolidated triage memo of needs-judgment items ONLY: blocking, major, minor, and a Cannot-verify section. Do not list the auto-fixable items here except as a one-line count.' },
  },
}
const memo = await agent(
  `You are the editor consolidating a full AI audit of a paper into ONE triage memo.
Thesis: ${oneLiner}

== Per-section findings (script<->prose validation axis) ==
${JSON.stringify(allSectionFindings, null, 2)}

== Mechanical-lens red-team (referee-panel, if run) ==
${refereeMemo}

== Deterministic linters (style_lint / citations / check_macros) ==
${cfg.linters || '(not supplied)'}

Dedup across axes. Rank blocking > major > minor. Flag convergence (an issue
caught by more than one axis is a strong signal). End with a "Cannot verify"
section that names, for each unresolved item, the single artifact that would
settle it.

Separate the two output streams: put every finding whose auto_fix_class is
'style-mechanical' or 'stale-macro-regen' into auto_fixable (deduped) — these
the skill will fix deterministically and the author need not read. The
memo_markdown is for NEEDS-JUDGMENT items only (plus a one-line count of what
was auto-fixed). This output is AI-generated — write it so a human triages,
not obeys.`,
  { label: 'editor', phase: 'Synthesize', effort: 'high', schema: MEMO_SCHEMA }
)

return {
  sections: sectionResults,   // -> main session writes these to the ledger (single writer)
  referee: refereePanel,
  memo,
}
