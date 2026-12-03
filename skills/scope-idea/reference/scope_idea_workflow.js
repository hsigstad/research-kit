export const meta = {
  name: 'scope-idea',
  description: 'Scope a research idea: parallel scouts (institutions, literature, methods) -> synthesis memo -> adversarial red-team gate',
  phases: [
    { title: 'Scout', detail: 'parallel: institutions, literature, candidate ID strategies' },
    { title: 'Synthesize', detail: 'single thread: merge scouts into a one-page scoping memo' },
    { title: 'Red-team', detail: 'skeptic hunts the single killer objection' },
  ],
}

// --- args (real JSON, passed by the /scope-idea skill) -------------------
//   idea     : string  (required) the research question / idea, one or two sentences
//   context  : string  (optional) extra framing: setting, data already in hand, collaborators
//   project  : string  (optional) slug of a related project, for the scouts to anchor on
const idea = (args && args.idea) || (typeof args === 'string' ? args : null)
if (!idea) throw new Error('scope-idea: args.idea is required')
const context = (args && args.context) ? `\n\nExtra context: ${args.context}` : ''
const anchor = (args && args.project) ? `\n\nRelated existing project: ${args.project}.` : ''

// === PHASE 1 — SCOUTS ====================================================
// Independent, read-heavy sub-questions -> genuine fan-out. Each scout runs
// in its own blank context window and reports only a conclusion. This is the
// one stage where parallelism clearly earns its token premium.
phase('Scout')
const [institutions, literature, methods] = await parallel([
  () => agent(
    `You are scouting the real-world INSTITUTIONAL setting for a research idea.
Idea: ${idea}${context}${anchor}
Report, tersely: (1) the policy/legal context and who the actors are; (2) the
data-generating process — how the relevant records come to exist and who files
them; (3) the key institutional dates/reforms that create variation; (4) the
2-3 facts an outsider would get wrong. No padding; bullet points.`,
    { label: 'scout:institutions', phase: 'Scout' }),

  () => agent(
    `You are scouting the ACADEMIC LITERATURE for a research idea.
Idea: ${idea}${context}${anchor}
Find the 8-12 most relevant papers. For each: author-year, the single closest
result to this idea, and what it leaves open. Then name, in two sentences, the
gap this idea could fill and the closest competitor it must beat.`,
    { label: 'scout:literature', phase: 'Scout' }),

  () => agent(
    `You are scouting IDENTIFICATION STRATEGIES for a research idea.
Idea: ${idea}${context}${anchor}
Propose the 3 most credible empirical designs that could answer it. For each:
the estimand, the key identifying assumption, the variation it exploits, the
data it needs, and the single most likely fatal threat. Rank them by
credibility-given-feasibility. Be a skeptical econometrician, not a cheerleader.`,
    { label: 'scout:methods', phase: 'Scout', effort: 'high' }),
])

// === PHASE 2 — SYNTHESIS =================================================
// Reasoning-dense and tightly coupled -> collapse to ONE agent. Do not
// parallelize. Schema-forced so the persist step gets clean fields.
phase('Synthesize')
const MEMO_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['sharpened_question', 'best_id_strategy', 'top_risk', 'memo_markdown'],
  properties: {
    sharpened_question: { type: 'string', description: 'The single sharpest version of the research question' },
    best_id_strategy:   { type: 'string', description: 'The recommended identification strategy and why it beats the alternatives' },
    top_risk:           { type: 'string', description: 'The one risk most likely to sink the project' },
    memo_markdown:      { type: 'string', description: 'A one-page scoping memo in markdown: question, setting, data, design, literature position, risks, go/no-go' },
  },
}
const memo = await agent(
  `Write a one-page scoping memo for a research idea, synthesizing three scout reports.

Idea: ${idea}${context}

== Institutions ==
${institutions}

== Literature ==
${literature}

== Candidate identification strategies ==
${methods}

Produce the sharpest version of the question, the best identification strategy
(say why it beats the others), the #1 risk, and a one-page markdown memo a
coauthor could read in two minutes. Be decisive; do not hedge every sentence.`,
  { label: 'synthesize', phase: 'Synthesize', effort: 'high', schema: MEMO_SCHEMA })

// === PHASE 3 — RED-TEAM GATE =============================================
// The O-ring verification step: cheap to run, catches the memo's weakest link
// before you invest in the idea. A skeptic, prompted to refute.
phase('Red-team')
const VERDICT_SCHEMA = {
  type: 'object',
  additionalProperties: false,
  required: ['killer_objection', 'severity', 'what_would_settle_it'],
  properties: {
    killer_objection:     { type: 'string', description: 'The single objection most likely to kill the paper' },
    severity:             { type: 'string', enum: ['fatal', 'serious', 'surmountable'] },
    what_would_settle_it: { type: 'string', description: 'The concrete check/data that would resolve whether the objection binds' },
  },
}
const verdict = await agent(
  `You are a hostile referee and your job is to kill this project if you can.
Here is a scoping memo:

${memo.memo_markdown}

State the single objection most likely to sink it (identification, data
availability, novelty vs the literature, or external validity). Rate its
severity and name the one concrete check that would settle whether it binds.
Do not be polite; do not list many small issues — find the one that matters.`,
  { label: 'red-team', phase: 'Red-team', effort: 'high', schema: VERDICT_SCHEMA })

return { idea, scouts: { institutions, literature, methods }, memo, verdict }
