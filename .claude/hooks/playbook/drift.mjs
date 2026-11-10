#!/usr/bin/env node
// Drift check: the docs in docs/agents/ must describe the code's current structure.
//   check     (Stop hook) structural change since the baseline + its doc unchanged → exit 2, names the docs.
//             Every changed area has its doc edited → the new structure becomes the baseline, exit 0.
//   baseline  first graph after setup; refuses when one exists (drift is fixed by editing docs, never by re-baselining).
//   report    print the pending drift, exit 0.
//   summary   print the current graph (areas, deps, packages, models) to write the map from.
// There is no skip flag: the script decides, from the graph.
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { build, diff, docSha, docsOf, loadConfig, projectDir, readStdin, writeGraph } from './lib.mjs';

const mode = process.argv[2] || 'check';
const root = projectDir();
const cfg = loadConfig(root);
if (!cfg) process.exit(0);
if (mode === 'check') readStdin();

const graphPath = join(root, cfg.graph);
const cur = build(root, cfg);

if (mode === 'summary') {
  for (const [n, a] of Object.entries(cur.areas)) {
    console.log(`area ${n} (${a.files.length} files) → ${a.doc}`);
    if (a.deps.length) console.log(`  depends on: ${a.deps.join(', ')}`);
    if (a.external.length) console.log(`  packages: ${a.external.slice(0, 25).join(', ')}${a.external.length > 25 ? ' …' : ''}`);
  }
  for (const [m, { rels }] of Object.entries(cur.models)) console.log(`model ${m}: ${rels.join(', ') || '(no relations)'}`);
  if (cur.unmapped.length) console.log(`unmapped source files: ${cur.unmapped.length} (first: ${cur.unmapped.slice(0, 5).join(', ')})`);
  process.exit(0);
}

if (mode === 'baseline') {
  if (existsSync(graphPath)) {
    console.error(`playbook: baseline exists at ${cfg.graph}. Update the docs; the Stop check moves the baseline.`);
    process.exit(1);
  }
  writeGraph(root, cfg, cur, docsOf(root, cfg, cur));
  console.log(`playbook: baseline written to ${cfg.graph}`);
  process.exit(0);
}

if (!existsSync(graphPath)) {
  console.error('playbook: no baseline graph. Run setup-playbook.');
  process.exit(mode === 'check' ? 0 : 1);
}
const base = JSON.parse(readFileSync(graphPath, 'utf8'));
const byDoc = diff(base, cur, cfg.unmappedDoc);
const stale = Object.keys(byDoc).filter((d) => docSha(root, d) === (base.docs?.[d] ?? null));

const show = (docs) => docs.map((d) => {
  const lines = byDoc[d];
  return `${d}\n${lines.slice(0, 12).map((l) => `  ${l}`).join('\n')}${lines.length > 12 ? `\n  … ${lines.length - 12} more` : ''}`;
}).join('\n');

if (mode === 'report') {
  console.log(Object.keys(byDoc).length ? show(Object.keys(byDoc)) : 'playbook: no drift.');
  process.exit(0);
}

if (stale.length) {
  console.error(
    `playbook drift: the code structure changed and these docs were not updated.\n${show(stale)}\n\n` +
    'Update each doc to describe the change (what lives where, what must change together, new pitfalls). ' +
    'A new area or unmapped file also needs an entry in .claude/hooks/playbook/config.json. ' +
    'The check passes once every listed doc is edited.',
  );
  process.exit(2);
}

const docs = docsOf(root, cfg, cur);
if (Object.keys(byDoc).length || JSON.stringify(docs) !== JSON.stringify(base.docs)) writeGraph(root, cfg, cur, docs);
process.exit(0);
