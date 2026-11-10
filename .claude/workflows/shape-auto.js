export const meta = {
  name: 'shape-auto',
  description: 'Shape every new backlog item with /shape --auto in parallel; big calls park for a chat',
  whenToUse: 'Several `new` items after /capture. args: { repo: "<abs root repo>", items?: ["<slug>"] }',
  phases: [
    { title: 'List', detail: 'new backlog items' },
    { title: 'Shape', detail: 'one /shape --auto per item' },
  ],
}

const ITEMS = {
  type: 'object',
  properties: { items: { type: 'array', items: { type: 'string' } } },
  required: ['items'],
}
const SHAPED = {
  type: 'object',
  properties: {
    item: { type: 'string' },
    ready: { type: 'array', items: { type: 'string' }, description: 'ticket dirs at ready-for-agent' },
    parked: { type: 'array', items: { type: 'string' }, description: 'one line per parked question' },
  },
  required: ['item', 'ready', 'parked'],
}

const { repo, items } = args || {}
if (!repo) throw new Error('args: { repo, items? }')

phase('List')
const list = items?.length ? items : (await agent(
  `List the slugs of every item in ${repo}/.project-intel/backlog/ with status: new. Read only.`,
  { label: 'list', schema: ITEMS, effort: 'low' },
))?.items || []
if (!list.length) return { shaped: [], note: 'no new items' }

const shaped = await parallel(list.map((slug) => () => agent(
  `In ${repo}, run the shape skill on one item: /shape ${repo}/.project-intel/backlog/${slug}.md --auto. Done when every ticket of the item exits the ready gate 0, or is parked with its question. Return the ready ticket dirs and the parked questions.`,
  { label: `shape ${slug}`, phase: 'Shape', schema: SHAPED },
)))

return { shaped: shaped.filter(Boolean), dropped: list.length - shaped.filter(Boolean).length }
