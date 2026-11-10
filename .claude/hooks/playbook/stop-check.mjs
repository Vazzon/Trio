#!/usr/bin/env node
// Stop: the type-check runs once more over the whole session's changes, so nothing that slipped past
// the per-edit hook ends the session red. It blocks (exit 2) only on errors that name a changed file,
// so errors the repo already had never trap the session in a loop.
import { execFileSync, execSync } from 'node:child_process';
import { loadConfig, matches, projectDir, readStdin } from './lib.mjs';

readStdin();
const root = projectDir();
const cfg = loadConfig(root);
if (!cfg?.typecheck?.length) process.exit(0);

let changed = [];
try {
  changed = execFileSync('git', ['status', '--porcelain', '--untracked-files=all'], { cwd: root, encoding: 'utf8' })
    .split('\n').filter(Boolean).map((l) => l.slice(3).split(' -> ').pop())
    // Untracked scratch (parked specs, probes) is in the drift `ignore` list; it is not this session's work.
    .filter((f) => !matches(f, cfg.ignore || []));
} catch { process.exit(0); }

const errors = [];
for (const t of cfg.typecheck) {
  const mine = changed.filter((f) => t.ext.includes(f.split('.').pop()));
  if (!mine.length) continue;
  try {
    execSync(t.cmd.replaceAll('{file}', ''), { cwd: root, timeout: (t.timeout || 120) * 1000, stdio: 'pipe' });
  } catch (e) {
    if (e.killed) { console.error(`playbook stop-check: ${t.cmd} timed out`); continue; }
    const lines = `${e.stdout || ''}${e.stderr || ''}`.split('\n')
      .filter((l) => mine.some((f) => l.includes(f) || l.includes(f.split('/').slice(-2).join('/'))));
    if (lines.length) errors.push(`${t.cmd}\n${lines.slice(0, 30).join('\n')}`);
  }
}
if (errors.length) {
  console.error(`playbook stop-check: type errors in files changed this session:\n${errors.join('\n\n')}`);
  process.exit(2);
}
