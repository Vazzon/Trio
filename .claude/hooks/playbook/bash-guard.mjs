#!/usr/bin/env node
// PreToolUse(Bash): a shell write to a source file is denied with "use Edit/Write".
// Format and type-check run on Edit/Write only, so a heredoc, `sed -i` or inline script that writes code
// skips them. The agent loses nothing: it makes the same change with Edit. Reads, tests and writes
// outside the repo (logs in /tmp) pass.
import { isAbsolute } from 'node:path';
import { loadConfig, projectDir, readStdin, rel } from './lib.mjs';

const input = readStdin();
const root = projectDir();
const cfg = loadConfig(root);
const command = input.tool_input?.command;
if (!cfg || typeof command !== 'string') process.exit(0);

const exts = [...new Set([...cfg.format, ...cfg.typecheck].flatMap((x) => x.ext))];
if (!exts.length) exts.push('ts', 'tsx', 'js', 'jsx', 'mjs', 'cjs', 'php', 'py', 'go', 'rs');
const isCode = (p) => exts.includes(p.split('.').pop());
const inRepo = (p) => {
  const r = isAbsolute(p) ? rel(root, p) : p.replace(/^\.\//, '');
  return !r.startsWith('..') && !/(^|\/)(node_modules|dist|build|vendor)\//.test(r);
};
const sourceHit = (p) => isCode(p) && inRepo(p);
const PATH_RE = new RegExp(String.raw`[\w@.~/-]+\.(?:${exts.join('|')})\b`, 'g');
const pathsIn = (text) => (text.match(PATH_RE) || []).map((p) => p.replace(/^['"]|['"]$/g, ''));

function hit() {
  // 1. A redirect or tee into a source file (`2>`, `>&` and `>/dev/null` are not writes to code).
  for (const m of command.matchAll(/(?<![0-9&>])>>?(?!&)\s*['"]?([^\s'";|&<>]+)|\btee\s+(?:-a\s+)?['"]?([^\s'";|&<>]+)/g)) {
    const target = m[1] || m[2];
    if (target && sourceHit(target)) return target;
  }
  // 2. An in-place editor on a source file.
  for (const seg of command.split(/[;&|\n]+/)) {
    if (/\b(?:g?sed|perl|ruby)\b.*\s-[a-zA-Z]*i/.test(seg)) {
      const p = pathsIn(seg).find(sourceHit);
      if (p) return p;
    }
  }
  // 3. An inline script that writes files and names a source file.
  if (/\b(?:python3?|node|ruby|perl|deno|bun)\b/.test(command)
    && /open\([^)]*['"][wa]['"]|write_text|write_bytes|writeFileSync|writeFile\(|appendFileSync|\.write\(/.test(command)) {
    const p = pathsIn(command).find(sourceHit);
    if (p) return p;
  }
  return null;
}

const target = hit();
if (!target) process.exit(0);
console.log(JSON.stringify({
  hookSpecificOutput: {
    hookEventName: 'PreToolUse',
    permissionDecision: 'deny',
    permissionDecisionReason: `playbook: write ${target} with Edit or Write, not Bash. The format and type-check hooks run only on those tools. Make the same change with Edit.`,
  },
}));
