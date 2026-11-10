#!/usr/bin/env node
// PreToolUse(Read|Grep|Glob|Bash): a call that would read a credential file is DENIED.
// Matches file PATHS, never content words: `grep -v token` leaks `_authToken` because the case differs,
// a path match does not care. Bash: only a path that is an operand a command can read or run is denied;
// prose that mentions it (heredoc body, commit message, echo, a grep pattern) passes.
// Catches accidental reads, not a determined bypass (a read inside a script the agent wrote, a variable
// or directory glob like `cat $F` / `cat *`). Extend with `secretPaths` in config.json.
import { posix } from 'node:path';
import { globRe, loadConfig, projectDir, readStdin, rel } from './lib.mjs';

const CODE_EXT = /\.(?:[cm]?[jt]sx?|py|go|rs|php|java|kt|rb|cs|swift|md|test|spec)$/;
const SAFE_ENV = /^\.env\.(?:example|sample|template|dist|defaults?)$/;

function isSecretPath(raw) {
  const p = raw.trim().replace(/\\/g, '/').replace(/\/+/g, '/').toLowerCase();
  if (!p) return false;
  const base = posix.basename(p);
  const segs = p.split('/');
  const dirs = segs.slice(0, -1);
  if (base === '.env' || (base.startsWith('.env.') && !SAFE_ENV.test(base))) return true;
  if (['.npmrc', '.netrc', '_netrc', '.pypirc', '.git-credentials', '.claude.json'].includes(base)) return true;
  if (/^\.yarnrc/.test(base)) return true;
  if (/\.(?:pem|p12|pfx|key)$/.test(base)) return true;
  if (base.includes('credentials') && !CODE_EXT.test(base)) return true;
  if (dirs.includes('.aws') && base) return true;
  if (dirs.includes('.ssh') && !base.endsWith('.pub') && base !== 'known_hosts') return true;
  if (/^id_[a-z0-9]+$/.test(base)) return true;
  if (base === 'config.json' && dirs.at(-1) === '.docker') return true;
  if (base === 'hosts.yml' && dirs.at(-1) === 'gh') return true;
  if (base === 'auth.json' && dirs.some((d) => d === '.codex' || d.startsWith('.claude'))) return true;
  return false;
}

// A tool path or glob; `*` is tried as empty and as a letter so `.env*` and `**/*.pem` are caught.
const pathHit = (p, extra, root) => {
  const forms = [p, p.replace(/\*+/g, ''), p.replace(/\*+/g, 'x')];
  const relp = (s) => (s.startsWith('/') && !rel(root, s).startsWith('..') ? rel(root, s) : s.replace(/^~\//, ''));
  return forms.some((f) => isSecretPath(f)
    || /(?:^|\/)\.(?:ssh|aws)\/?$/.test(f.toLowerCase())
    || extra.some((g) => globRe(g).test(g.includes('/') ? relp(f) : posix.basename(f))));
};

// ---- Bash: deny a credential path only where a command can READ or EXECUTE it. ----
// Not operands: heredoc bodies, echo/printf args, -m/--message values, the grep/sed/awk/jq pattern, output
// redirect targets (`> file` writes). A heredoc fed to a shell/interpreter IS code, so its body is checked.
const GLOB_CANDS = ['.env', '.env.local', '.env.production', '.npmrc', '.netrc', '_netrc', '.pypirc', '.yarnrc', '.yarnrc.yml', '.git-credentials', '.claude.json', 'credentials', 'credentials.json', 'id_rsa', 'id_ed25519', 'x.pem', 'x.key', 'x.p12', 'x.pfx'];
const WRAP = new Set(['sudo', 'env', 'time', 'nice', 'nohup', 'command', 'exec', 'builtin', 'xargs', 'then', 'do', 'else', 'elif', 'if', 'while', 'until', '!', '{', '}', 'stdbuf', 'timeout', 'watch']);
const GREPLIKE = new Set(['grep', 'egrep', 'fgrep', 'rg', 'ag', 'ack', 'sed', 'gsed', 'awk', 'gawk', 'jq', 'yq']);
const SHELLS = /^(?:ba|z|da)?sh$/;
const INTERP = /^(?:python[\d.]*|node(?:js)?|deno|bun|ruby|perl|php)$/;
const SKIP_VAL = new Set(['-m', '--message', '--msg', '--body', '--title', '--notes', '--description']);
const GREP_VAL = new Set(['--include', '--exclude', '--exclude-dir', '--glob', '--iglob', '-g', '-A', '-B', '-C', '-d', '-D', '-t', '-T', '-M', '-j', '--max-count', '--context', '--type']);

function expandBraces(p, out = []) {
  const m = /\{([^{}]*,[^{}]*)\}/.exec(p);
  if (!m || out.length > 32) return [p];
  return m[1].split(',').flatMap((alt) => expandBraces(p.slice(0, m.index) + alt + p.slice(m.index + m[0].length), out));
}

function globForms(p) {
  const forms = [];
  for (const f of expandBraces(p)) {
    forms.push(f, f.replace(/\*+/g, ''), f.replace(/\*+/g, 'x'));
    const base = posix.basename(f);
    // a glob counts only when its fixed parts name a credential: `*` and `.*` match every name, so they never do
    if (/[*?[]/.test(base) && base.replace(/[*?[\]]|\./g, '').length >= 2) {
      let re;
      try { re = new RegExp(`^${base.toLowerCase().replace(/[.+^$(){}|\\]/g, '\\$&').replace(/\*/g, '.*').replace(/\?/g, '.')}$`); } catch { continue; }
      for (const c of GLOB_CANDS) if (re.test(c)) forms.push(`${posix.dirname(f)}/${c}`);
    }
  }
  return forms;
}

function tokHit(t, extra) {
  if (!t) return null;
  const ws = /\s/.test(t);
  if (ws && !/^[/~$.]/.test(t)) return null; // prose, not a path
  const parts = ws ? [t] : [t, ...t.split(/[=:,@]/)];
  const ok = (f) => isSecretPath(f) || extra.some((g) => globRe(g).test(g.includes('/') ? f.replace(/^(?:~|\.)\//, '') : posix.basename(f)));
  return parts.some((p) => p && globForms(p).some(ok)) ? t : null;
}

// Inline code: a credential token counts only as an argument of a read/exec CALL (`open('x')`, `readFileSync('x')`,
// `Path('x').read_text()`, `run(['cat', 'x'])`, `system('cat x')`); prose and plain strings mentioning it pass.
const CALLS = '(?:open|read\\w*|load|Path|File|fopen|file_get_contents|run|call|check_output|check_call|Popen|system|exec\\w*|spawn\\w*)';
function inlineHit(code, extra) {
  const toks = code.split(/[\s'"`;|&<>()=,:{}[\]]+/).filter(Boolean);
  for (const t of toks) {
    if (!tokHit(t, extra)) continue;
    const esc = t.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    if (new RegExp(`\\b${CALLS}\\s*\\(\\s*\\[?\\s*(?:['"][^'"\\n]*['"]\\s*,\\s*)*['"]?[^'"\\n]*?${esc}`).test(code)) return t;
  }
  return null;
}

function stripHeredocs(cmd, bodies) {
  const re = /(?<!<)<<(-?)[ \t]*(?:'([^']+)'|"([^"]+)"|\\?([A-Za-z_]\w*))/g;
  let m;
  while ((m = re.exec(cmd))) {
    const delim = m[2] || m[3] || m[4];
    const afterTok = m.index + m[0].length;
    const nl = cmd.indexOf('\n', afterTok);
    const sepAt = Math.max(cmd.lastIndexOf('\n', m.index), cmd.lastIndexOf(';', m.index), cmd.lastIndexOf('|', m.index), cmd.lastIndexOf('&', m.index));
    const head = cmd.slice(sepAt + 1, m.index).trim().split(/\s+/).filter((w) => w && !WRAP.has(w) && !/^\w+=/.test(w))[0] || '';
    const bin = posix.basename(head);
    const kind = SHELLS.test(bin) ? 'sh' : INTERP.test(bin) ? 'code' : null;
    if (nl === -1) { cmd = cmd.slice(0, m.index) + cmd.slice(afterTok); re.lastIndex = m.index; continue; }
    const lines = cmd.slice(nl + 1).split('\n');
    const n = lines.findIndex((l) => (m[1] ? l.replace(/^\t+/, '') : l).trim() === delim);
    const end = n === -1 ? cmd.length : nl + 1 + lines.slice(0, n + 1).join('\n').length;
    const body = lines.slice(0, n === -1 ? lines.length : n).join('\n');
    if (kind) bodies.push({ kind, body });
    cmd = cmd.slice(0, m.index) + cmd.slice(afterTok, nl) + cmd.slice(end);
    re.lastIndex = m.index;
  }
  return cmd;
}

// Shell-ish scanner: segments of {words, redirs}; substitutions go to `subs` and are analysed on their own.
function scan(src, subs) {
  const segs = []; let words = [], redirs = [], buf = '', has = false, pend = null;
  const word = () => { if (!has) return; const w = buf; buf = ''; has = false; if (pend) { redirs.push({ op: pend, w }); pend = null; } else words.push(w); };
  const seg = () => { word(); if (words.length || redirs.length) segs.push({ words, redirs }); words = []; redirs = []; pend = null; };
  const paren = (i) => { let d = 1, j = i; for (; j < src.length && d; j++) { if (src[j] === '(') d++; else if (src[j] === ')') d--; } subs.push(src.slice(i, j - 1)); return j; };
  const tick = (i) => { const j = src.indexOf('`', i); subs.push(src.slice(i, j === -1 ? src.length : j)); return j === -1 ? src.length : j + 1; };
  for (let i = 0; i < src.length;) {
    const c = src[i];
    if (c === '\\') { if (src[i + 1] !== '\n') { buf += src[i + 1] ?? ''; has = true; } i += 2; }
    else if (c === "'") { const j = src.indexOf("'", i + 1); buf += src.slice(i + 1, j === -1 ? src.length : j); has = true; i = j === -1 ? src.length : j + 1; }
    else if (c === '"') {
      has = true; i++;
      while (i < src.length && src[i] !== '"') {
        if (src[i] === '\\') { buf += src[i + 1] ?? ''; i += 2; }
        else if (src[i] === '$' && src[i + 1] === '(') i = paren(i + 2);
        else if (src[i] === '`') i = tick(i + 1);
        else buf += src[i++];
      }
      i++;
    }
    else if (c === '$' && src[i + 1] === '(') { has = true; i = paren(i + 2); }
    else if (c === '`') { has = true; i = tick(i + 1); }
    else if ((c === '<' || c === '>') && src[i + 1] === '(') { has = true; i = paren(i + 2); }
    else if (c === ';' || c === '\n' || c === '(' || c === ')') { seg(); i++; }
    else if (c === '&' && src[i + 1] === '>') { word(); pend = '>'; i += src[i + 2] === '>' ? 3 : 2; }
    else if (c === '&' || c === '|') { seg(); while (src[i] === '&' || src[i] === '|') i++; }
    else if (c === '<' || c === '>') {
      if (has && /^\d+$/.test(buf)) { buf = ''; has = false; } else word();
      let op = c;
      if (src.startsWith('<<<', i)) { op = 'here'; i += 3; }
      else if (src.startsWith('>>', i)) { op = '>'; i += 2; }
      else { i++; if (c === '>' && (src[i] === '&' || src[i] === '|')) i++; }
      pend = op;
    }
    else if (/\s/.test(c)) { word(); i++; }
    else if (c === '#' && !has) { while (i < src.length && src[i] !== '\n') i++; }
    else { buf += c; has = true; i++; }
  }
  seg();
  return segs;
}

function analyze(cmd, extra, depth = 0) {
  if (depth > 4 || !cmd.trim()) return null;
  const bodies = [];
  const subs = [];
  const segs = scan(stripHeredocs(cmd, bodies), subs);
  for (const { kind, body } of bodies) {
    const h = kind === 'sh' ? analyze(body, extra, depth + 1) : inlineHit(body, extra);
    if (h) return h;
  }
  for (const s of subs) { const h = analyze(s, extra, depth + 1); if (h) return h; }
  for (const { words, redirs } of segs) {
    for (const r of redirs) if (r.op === '<') { const h = tokHit(r.w, extra); if (h) return h; }
    let w = words;
    while (w.length && (WRAP.has(w[0]) || /^[A-Za-z_]\w*=/.test(w[0]))) w = w.slice(1);
    if (!w.length) continue;
    const cmdName = posix.basename(w[0]).toLowerCase();
    if (cmdName === 'echo' || cmdName === 'printf') continue;
    const args = w.slice(1);
    const grepy = GREPLIKE.has(cmdName);
    const shell = SHELLS.test(cmdName);
    const interp = INTERP.test(cmdName);
    const operands = [];
    let patSeen = false;
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a.startsWith('-') && a.length > 1) {
        const eq = a.indexOf('=');
        const name = eq === -1 ? a : a.slice(0, eq);
        if (shell && /^-[a-z]*c[a-z]*$/.test(a) && args[i + 1] !== undefined) { const h = analyze(args[++i], extra, depth + 1); if (h) return h; continue; }
        if (interp && (/^-[a-z]*[ecpr][a-z]*$/.test(a) || a === '--eval' || a === '--print') && args[i + 1] !== undefined) { const h = inlineHit(args[++i], extra); if (h) return h; continue; }
        if (grepy && (name === '-e' || name === '--regexp')) { patSeen = true; if (eq === -1) i++; continue; }
        if (grepy && (name === '-f' || name === '--file')) { patSeen = true; operands.push(eq === -1 ? args[++i] ?? '' : a.slice(eq + 1)); continue; }
        if (SKIP_VAL.has(name) || (grepy && GREP_VAL.has(name))) { if (eq === -1) i++; continue; }
        if (eq !== -1) operands.push(a.slice(eq + 1));
        continue;
      }
      if (grepy && !patSeen) { patSeen = true; continue; }
      operands.push(a);
    }
    const srcOps = /^(?:cp|mv|rsync|scp|install|ln)$/.test(cmdName) && !args.some((a) => a === '-t' || a.startsWith('--target-directory'))
      ? operands.slice(0, -1) : operands;
    for (const o of srcOps) { const h = tokHit(o, extra); if (h) return h; }
  }
  return null;
}

function secretIn(tool, input, extra = [], root = projectDir()) {
  if (tool === 'Bash') return typeof input.command === 'string' ? analyze(input.command, extra) : null;
  const cands = tool === 'Glob' ? [input.pattern, input.path] : tool === 'Grep' ? [input.path, input.glob] : [input.file_path, input.path];
  return cands.filter((c) => typeof c === 'string' && c).find((c) => pathHit(c, extra, root)) || null;
}

const input = readStdin();
const root = projectDir();
const cfg = loadConfig(root);
if (!cfg) process.exit(0);
const hit = secretIn(input.tool_name, input.tool_input || {}, cfg.secretPaths || [], root);
if (!hit) process.exit(0);
console.log(JSON.stringify({
  hookSpecificOutput: {
    hookEventName: 'PreToolUse',
    permissionDecision: 'deny',
    permissionDecisionReason: `playbook secret guard: ${hit} is a credential file, and its values would land in the session transcript. To check what is set, list the key NAMES only with a script that never prints values (e.g. \`sed -E 's/=.*//' file\`, run by the user or an approved script). For anything else, ask the user.`,
  },
}));
