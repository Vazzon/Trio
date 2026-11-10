export const meta = {
  name: 'forge-spec',
  description: 'Forge every ready ticket of a spec: independent tickets build in parallel worktrees, merges run one at a time',
  whenToUse: 'A shaped spec with several ready-for-agent tickets. args: { repo: "<abs root repo>", spec: "<abs spec dir>" }',
  phases: [
    { title: 'Frontier', detail: 'ready tickets whose blockers are done' },
    { title: 'Build', detail: 'forge --hosted + /simplify + /code-review, one worktree per ticket' },
    { title: 'Merge', detail: 'one ticket at a time into the base branch' },
  ],
}

const FRONTIER = {
  type: 'object',
  properties: {
    base: { type: 'string', description: 'current branch of the root repo' },
    tickets: { type: 'array', items: { type: 'object', properties: { dir: { type: 'string' }, id: { type: 'string' } }, required: ['dir', 'id'] } },
  },
  required: ['base', 'tickets'],
}
const BUILT = {
  type: 'object',
  properties: {
    id: { type: 'string' },
    verdict: { type: 'string', enum: ['verified', 'parked', 'needs-input', 'refused'] },
    branch: { type: 'string' },
    result: { type: 'string', description: 'absolute path of the forge result json' },
    note: { type: 'string', description: 'reasons, question or diagnosis' },
  },
  required: ['id', 'verdict', 'branch', 'result', 'note'],
}
const MERGED = {
  type: 'object',
  properties: { id: { type: 'string' }, merged: { type: 'boolean' }, note: { type: 'string' } },
  required: ['id', 'merged', 'note'],
}

const { repo, spec } = args || {}
if (!repo || !spec) throw new Error('args: { repo, spec } (absolute paths)')

const done = []
const stopped = []
const seen = new Set()
for (let round = 1; ; round++) {
  phase('Frontier')
  const f = await agent(
    `In ${repo}, list the tickets under ${spec}/tickets/ whose ticket.json has status "ready-for-agent" and whose every blocked_by ticket has status "done". Also report the root repo's current branch. Read only.`,
    { label: `frontier ${round}`, schema: FRONTIER, effort: 'low' },
  )
  const tickets = (f?.tickets || []).filter((t) => !seen.has(t.id))
  if (!tickets.length) break
  tickets.forEach((t) => seen.add(t.id))
  log(`round ${round}: ${tickets.map((t) => t.id).join(', ')}`)

  const built = await parallel(tickets.map((t) => () => agent(
    `Build one ticket in this isolated worktree. Ticket state lives at the ROOT repo ${repo}, never in the worktree.
1. Set "status": "in-progress" in ${t.dir}/ticket.json.
2. Create branch forge/${t.id} here from ${f.base}.
3. Run the forge skill: /forge ${t.dir} --hosted --result ${spec}/results/${t.id}.json
4. Verdict "verified" → run /simplify, then /code-review on the branch diff; fix every finding; commit. Done when /code-review reports nothing left.
Return the verdict, branch, result path, and the reasons / question / diagnosis in note.`,
    { label: `build ${t.id}`, phase: 'Build', isolation: 'worktree', schema: BUILT },
  )))

  phase('Merge')
  for (const b of built.filter(Boolean)) {
    if (b.verdict !== 'verified') {
      stopped.push(b)
      await agent(
        `In ${repo}, ticket ${b.id} under ${spec}/tickets/ ended "${b.verdict}": ${b.note}. Set its ticket.json status to "${b.verdict === 'parked' ? 'parked' : 'ready-for-agent'}" and record the note in open[] with blocking: true. Leave its branch ${b.branch}.`,
        { label: `park ${b.id}`, effort: 'low' },
      )
      continue
    }
    const m = await agent(
      `In the root repo ${repo} on ${f.base}: merge branch ${b.branch}, following the repo's own git rules first (merge style, push, cleanup). Resolve conflicts, run the test suite. Green → set ticket ${b.id} status "done", remove its worktree. Red → abort the merge, leave the branch. Done when the base holds the commits and the ticket reads done, or the merge is aborted with the failing output in note.`,
      { label: `merge ${b.id}`, schema: MERGED },
    )
    m?.merged ? done.push(b.id) : stopped.push({ ...b, verdict: 'merge-failed', note: m?.note || 'merge agent died' })
  }
}

return { done, stopped }
