export const meta = {
  name: 'audit-code',
  description: 'Judgment audit of a project data pipeline (clean -> assemble): parallel review lanes, adversarial verification of each finding against code and data, one ranked memo. Read-only; the calling skill applies fixes.',
  phases: [
    { title: 'Review', detail: 'one agent per lane, read-only, given code and decisions.md, not prior conclusions' },
    { title: 'Verify', detail: 'a skeptic per finding tries to refute it from the code and the data' },
    { title: 'Synthesize', detail: 'dedup, rank, sort into auto-fix / decision-needed / paper-text' },
  ],
}

// === args (real JSON, resolved by the /audit-code skill) =====================
//   project   : string  slug
//   dir       : string  absolute project root
//   question  : string  the research question in one sentence (orients denominators/samples)
//   lanes     : array|null  subset of lane keys; null = all
//   owned     : array   paths owned by other sessions/coauthors: report, never propose edits
//   known     : string  findings already known (previous audit, todo.md); lanes skip these
//   check     : string  summary of the passing /check build+docs run (warnings left)
//   paper     : string|null  paper driver path relative to dir, for the paper-consistency lane
if (!args || !args.dir) throw new Error('audit-code: args.dir is required')
const Q = args.question || '(research question not supplied)'
const OWNED = (args.owned || []).join(', ') || 'none'

const LANES = {
  identity: 'IDENTITY AND KEYS. Entity identifiers (people, firms, cases, municipalities) from clean to assemble: normalisers (padding, float formatting, placeholder values like 0 or "nan"), keys that are missing for a subset of rows (and whether those rows are silently dropped), merges whose key is not unique on the side assumed unique (check validate= and actually count duplicates), many-to-many joins, cross-cycle or cross-source key differences.',
  coding: 'RECORD CODING. Every place free text or categorical codes become analysis variables (regexes, mappings, keyword lists, LLM outputs): read the patterns against real examples from the data, look for case/accent sensitivity, leftmost-vs-anywhere matching, negation, patterns that differ between cycles or sources, and categories that the paper treats as one thing but the code builds two ways.',
  grain: 'GRAIN AND COLLAPSE. For each assemble table: state its grain, then check the code produces exactly one row per grain (count it), and that every collapse from a finer grain has an explicit, documented rule (which record wins, how flags aggregate). Look for duplicated rows from per-round/per-record joins, double counting in sums, and the same variable defined in two assemble tables.',
  denominators: 'SAMPLES, DENOMINATORS, OUTCOMES. For every outcome share or rate, what is the denominator, and is it the one the research question needs? Missing vs zero (fillna(0) where missing means unobserved), outcomes defined only for a subset but averaged over all, time windows (before/after an event) that cannot be measured in some cycles, filters that differ between the descriptive and estimation samples without a stated reason.',
  exhibits: 'EXHIBIT RECODING. Table, figure and paper-number scripts: any recoding, filtering or relabeling done there instead of in assemble (it should be in assemble), stale filters on values that no longer exist, labels that changed between cycles, and numbers computed two different ways in two exhibits.',
  build: 'BUILD AND REPLICATION. Walk the SConstruct graph from raw inputs to the paper: inputs read through variables or config that /check cannot see, steps run by hand, outputs nobody reads, scripts that write the same file, ordering that only works because of what is on disk now, dependence on other repos (pipelines) and whether those are declared. Could a replicator run it from a clean checkout?',
  readability: 'READABILITY AND DRY. Read source/ as a coauthor or replicator would, cold. Dead code (commented-out blocks, unused functions, unused columns), functions copied with small drift, scripts doing two jobs, misleading names, comments that contradict the code, header docstrings (INTENT/REASONING/ASSUMES) that are missing or stale. Propose the simplest structure that keeps behaviour.',
  paper: 'PAPER VS CODE. What the paper and docs/decisions.md say the code does (samples, definitions, matching, timing, exclusions) against what it does. Also: is what the paper says defensible for the research question? Flag text that must change and code that should change.',
}
const keys = (args.lanes && args.lanes.length) ? args.lanes : Object.keys(LANES)
if (!args.paper) log('no paper driver given: paper lane reads docs/decisions.md only')

const FINDINGS = {
  type: 'object', additionalProperties: false, required: ['findings'],
  properties: { findings: { type: 'array', items: {
    type: 'object', additionalProperties: false,
    required: ['title', 'file', 'line', 'what', 'evidence', 'impact', 'fix', 'fix_class'],
    properties: {
      title: { type: 'string' }, file: { type: 'string' }, line: { type: 'integer' },
      what: { type: 'string', description: 'the defect, concretely' },
      evidence: { type: 'string', description: 'code excerpt and/or a count from the data that shows it' },
      impact: { type: 'string', description: 'which outputs/numbers move and roughly how much' },
      fix: { type: 'string' },
      fix_class: { type: 'string', enum: ['mechanical', 'definition', 'paper-text'],
        description: 'mechanical = no result can change by intent (dead code, paths, DRY with identical behaviour); definition = changes a variable, sample or rule (needs the author); paper-text = code is fine, text is wrong' },
    } } } },
}
const VERDICT = {
  type: 'object', additionalProperties: false, required: ['refuted', 'reason'],
  properties: { refuted: { type: 'boolean' }, reason: { type: 'string' },
    corrected_impact: { type: 'string' } },
}

const brief = (k) => `You are auditing the data pipeline of the research project at ${args.dir} (slug ${args.project}).
Research question: ${Q}
Your lane: ${LANES[k]}

Read the code (source/clean, query/intermediate if present, source/assemble, the SConstruct, and for your lane the exhibit scripts) and docs/decisions.md (the definitions the authors chose: deviations from it are findings, the choices themselves are not, unless indefensible for the research question). ${args.paper ? `Paper: ${args.paper}.` : ''}
Mechanical checks already pass (/check build, docs); remaining warnings: ${args.check || 'none'}. Do not re-report those.
Already known, skip: ${args.known || 'nothing listed'}.
You may read built outputs (build/) and run small read-only pandas/R checks to count things; never read raw data files, never modify any file, never run the full build.
Every finding needs evidence: a code excerpt with file:line AND, where it is about data, a count you ran. No evidence, no finding. Prefer few real findings over many guesses.`

phase('Review')
const results = await pipeline(keys,
  (k) => agent(brief(k), { label: `review:${k}`, phase: 'Review', schema: FINDINGS })
    .then(r => (r ? r.findings : []).map(f => ({ ...f, lane: k }))),
  (fs) => parallel(fs.map(f => () => agent(
    `A reviewer claims this defect in ${args.dir}. Try hard to REFUTE it by reading the code and, if it is about data, counting in build/ outputs (read-only; no raw data, no edits). It is refuted if the code does not do this, if the data shows no affected rows, or if it is an intended, documented choice in docs/decisions.md. Default to refuted=true if you cannot reproduce it.
Claim: ${f.title}
File: ${f.file}:${f.line}
What: ${f.what}
Evidence given: ${f.evidence}
Impact claimed: ${f.impact}`,
    { label: `verify:${f.lane}:${f.file.split('/').pop()}`, phase: 'Verify', schema: VERDICT, effort: 'high' })
    .then(v => v ? { ...f, verdict: v } : null))),
)
const all = results.flat().filter(Boolean)
const kept = all.filter(f => !f.verdict.refuted)
log(`${all.length} findings, ${kept.length} survived verification, ${all.length - kept.length} refuted`)
if (!kept.length) return { counts: { found: all.length, kept: 0 }, confirmed: [], refuted: all, memo: 'No finding survived verification.' }

phase('Synthesize')
const memo = await agent(`Write the audit memo for ${args.project} (${args.dir}). Research question: ${Q}
Verified findings (JSON): ${JSON.stringify(kept)}
Files owned by others (report, do not propose edits there; say who should act): ${OWNED}
Merge duplicates across lanes. Rank by how much a paper number or conclusion could move. Three sections:
1. Mechanical fixes (fix_class mechanical): a numbered list the caller can apply after one confirmation.
2. Decisions for the author (fix_class definition): each as a short question with the options, the counts, and your recommendation. These change results and must not be applied without an answer.
3. Paper text (fix_class paper-text): what the text says, what the code does, proposed wording direction.
Plain language, short sentences, every item with file:line. No preamble.`, { label: 'memo', phase: 'Synthesize' })
return { counts: { found: all.length, kept: kept.length }, confirmed: kept, refuted: all.filter(f => f.verdict.refuted), memo }
