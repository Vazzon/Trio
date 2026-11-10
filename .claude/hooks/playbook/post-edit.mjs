#!/usr/bin/env node
// PostToolUse: format the edited file. Commands come from config.json, set at setup:
//   format:    [{ "ext": ["ts","tsx"], "cmd": "npx prettier --write {file}" }]
//   typecheck: [{ "ext": ["ts","tsx"], "cmd": "npx tsc --noEmit --pretty false", "timeout": 120, "onEdit": false }]
// A formatter failure is reported, never blocks. The type-check runs at Stop (stop-check.mjs); here only
// for entries with `onEdit: true`, because a multi-edit change is red halfway through and a check after
// every edit makes the agent chase that noise (2026-10-22 A/B: 17-24 false alarms, +57% cost).
import { execSync } from 'node:child_process';
import { isAbsolute, posix } from 'node:path';
import { loadConfig, projectDir, readStdin, rel } from './lib.mjs';

const input = readStdin();
const root = projectDir();
const cfg = loadConfig(root);
const file = input.tool_input?.file_path;
if (!cfg || !file) process.exit(0);

const path = isAbsolute(file) ? rel(root, file) : file;
if (path.startsWith('..')) process.exit(0);
const ext = posix.extname(path).slice(1);
const quoted = `'${path.replace(/'/g, `'\\''`)}'`;
const run = (cmd, timeout) =>
  execSync(cmd.replaceAll('{file}', quoted), { cwd: root, timeout: timeout * 1000, stdio: 'pipe' });

for (const f of cfg.format.filter((x) => x.ext.includes(ext))) {
  try { run(f.cmd, f.timeout || 30); } catch (e) {
    console.error(`playbook format: ${f.cmd} failed on ${path}: ${String(e.stderr || e.message).slice(0, 400)}`);
  }
}

const errors = [];
for (const t of cfg.typecheck.filter((x) => x.onEdit && x.ext.includes(ext))) {
  try { run(t.cmd, t.timeout || 120); } catch (e) {
    if (e.killed) { console.error(`playbook typecheck: ${t.cmd} timed out`); continue; }
    const out = `${e.stdout || ''}${e.stderr || ''}`.split('\n').filter(Boolean);
    errors.push(`${t.cmd}\n${out.slice(0, 30).join('\n')}${out.length > 30 ? `\n… ${out.length - 30} more lines` : ''}`);
  }
}
if (errors.length) {
  console.error(`playbook typecheck failed after editing ${path}:\n${errors.join('\n\n')}`);
  process.exit(2);
}
