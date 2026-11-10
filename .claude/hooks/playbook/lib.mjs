// Shared core of the playbook hooks: config, file listing, import + ORM scan, graph build and diff.
// Zero dependencies: it runs on every Stop, in any repo that has node.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join, posix, relative, sep } from 'node:path';

export const HOOK_DIR = '.claude/hooks/playbook';
const DEFAULT_GRAPH = 'docs/agents/graph/graph.json';
const DEFAULT_DOC = 'docs/agents/architecture.md';

export const projectDir = () => process.env.CLAUDE_PROJECT_DIR || process.cwd();

// PLAYBOOK_CONFIG points at a draft config (setup, before install); the parse cache sits beside it.
export const configPath = (root) => process.env.PLAYBOOK_CONFIG || join(root, HOOK_DIR, 'config.json');

export function loadConfig(root) {
  const path = configPath(root);
  if (!existsSync(path)) return null;
  const c = JSON.parse(readFileSync(path, 'utf8'));
  return {
    areas: [], sources: [], ignore: [], orm: [], format: [], typecheck: [], guards: [],
    graph: DEFAULT_GRAPH, unmappedDoc: DEFAULT_DOC, ...c,
  };
}

export const readStdin = () => {
  try { return JSON.parse(readFileSync(0, 'utf8') || '{}'); } catch { return {}; }
};

// --- globs: `**` any depth, `*` within a segment; a pattern with no `/` matches the basename.
const reCache = new Map();
export function globRe(glob) {
  if (reCache.has(glob)) return reCache.get(glob);
  let re = '';
  for (let i = 0; i < glob.length; i++) {
    const ch = glob[i];
    if (ch === '*' && glob[i + 1] === '*') {
      i++;
      if (glob[i + 1] === '/') { i++; re += '(?:.*/)?'; } else re += '.*';
    } else if (ch === '*') re += '[^/]*';
    else if (ch === '?') re += '[^/]';
    else re += ch.replace(/[.+^${}()|[\]\\]/g, '\\$&');
  }
  const out = new RegExp(`^${re}$`);
  reCache.set(glob, out);
  return out;
}
export const matches = (path, globs) =>
  globs.some((g) => globRe(g).test(g.includes('/') ? path : posix.basename(path)));

export const toPosix = (p) => p.split(sep).join('/');
export const rel = (root, abs) => toPosix(relative(root, abs));

// --- files: git's view (tracked + untracked, minus ignored); a plain walk outside git.
export function listFiles(root) {
  try {
    const out = execFileSync('git', ['ls-files', '-co', '--exclude-standard', '-z'], {
      cwd: root, maxBuffer: 256 * 1024 * 1024, stdio: ['ignore', 'pipe', 'ignore'],
    });
    return out.toString().split('\0').filter((f) => f && existsSync(join(root, f)));
  } catch {
    const files = [];
    const walk = (d) => {
      for (const e of readdirSync(join(root, d), { withFileTypes: true })) {
        if (['.git', 'node_modules', 'vendor', 'dist', 'build'].includes(e.name)) continue;
        const p = d ? `${d}/${e.name}` : e.name;
        e.isDirectory() ? walk(p) : files.push(p);
      }
    };
    walk('');
    return files;
  }
}

// --- import scan, per language. Returns raw specifiers.
const LANG = {
  js: ['js', 'jsx', 'ts', 'tsx', 'mjs', 'cjs', 'mts', 'cts', 'vue', 'svelte'],
  php: ['php'], py: ['py'], go: ['go'],
};
export const langOf = (file) => {
  const ext = posix.extname(file).slice(1);
  return Object.keys(LANG).find((l) => LANG[l].includes(ext));
};

const JS_RE = /(?:import|export)\s[^'"`;]*?from\s*['"]([^'"]+)['"]|import\s*['"]([^'"]+)['"]|(?:require|import)\s*\(\s*['"]([^'"]+)['"]\s*\)/g;
const PHP_RE = /^\s*use\s+(?:function\s+|const\s+)?\\?([A-Za-z_][\w\\]*)/gm;
// Legacy (Zend 1 / PEAR) class names: Contact_Model_Company. Kept only when the class index knows them.
const PHP_LEGACY_RE = /\b[A-Z][A-Za-z0-9]*(?:_[A-Z][A-Za-z0-9]*)+\b/g;
const PHP_DEF_RE = /^\s*(?:(?:abstract|final|readonly)\s+)*(?:class|interface|trait|enum)\s+(\w+)/gm;
const PHP_NS_RE = /^\s*namespace\s+([\w\\]+)\s*[;{]/m;

// Classes a PHP file declares, fully qualified.
export function phpDefs(text) {
  const ns = text.match(PHP_NS_RE)?.[1];
  return [...text.matchAll(PHP_DEF_RE)].map((m) => (ns ? `${ns}\\${m[1]}` : m[1]));
}
const PY_RE = /^\s*from\s+([\w.]+)\s+import|^\s*import\s+([\w.]+)/gm;
const GO_RE = /^import\s*(?:\(([^)]*)\)|(?:\w+\s+)?"([^"]+)")/gm;

export function scanImports(lang, text) {
  const out = [];
  const all = (re) => [...text.matchAll(re)].map((m) => m.slice(1).find(Boolean)).filter(Boolean);
  if (lang === 'js') out.push(...all(JS_RE));
  if (lang === 'php') out.push(...all(PHP_RE), ...new Set(text.match(PHP_LEGACY_RE) || []));
  if (lang === 'py') out.push(...all(PY_RE).filter((s) => !s.startsWith('.')));
  if (lang === 'go') {
    for (const m of text.matchAll(GO_RE)) {
      if (m[2]) out.push(m[2]);
      if (m[1]) out.push(...[...m[1].matchAll(/"([^"]+)"/g)].map((x) => x[1]));
    }
  }
  return out;
}

// --- resolution: specifier → repo file (internal) or package name (external).
const stripJsonComments = (s) => s.replace(/\/\*[\s\S]*?\*\/|^\s*\/\/.*$/gm, '').replace(/,(\s*[}\]])/g, '$1');
const readJson = (root, f) => {
  try { return JSON.parse(stripJsonComments(readFileSync(join(root, f), 'utf8'))); } catch { return null; }
};

export function resolver(root, fileSet, classIndex = new Map()) {
  // Path aliases come from the nearest tsconfig/jsconfig, so each monorepo package keeps its own `@/`.
  const aliasCache = new Map();
  const aliasesFor = (dir) => {
    if (aliasCache.has(dir)) return aliasCache.get(dir);
    const ts = readJson(root, posix.join(dir, 'tsconfig.json')) || readJson(root, posix.join(dir, 'jsconfig.json'));
    let found;
    if (ts) {
      const base = posix.join(dir, ts.compilerOptions?.baseUrl || '.');
      found = Object.entries(ts.compilerOptions?.paths || {}).map(([k, v]) => [
        k.replace(/\*$/, ''), posix.normalize(posix.join(base, String(v[0] || '').replace(/\*$/, ''))),
      ]);
    } else {
      found = dir === '.' ? [] : aliasesFor(posix.dirname(dir));
    }
    aliasCache.set(dir, found);
    return found;
  };
  const composer = readJson(root, 'composer.json') || {};
  const psr4 = Object.entries({ ...composer.autoload?.['psr-4'], ...composer['autoload-dev']?.['psr-4'] })
    .flatMap(([ns, dirs]) => [].concat(dirs).map((d) => [ns, d.replace(/\/?$/, '/')]))
    .sort((a, b) => b[0].length - a[0].length);
  let goModule = null;
  try { goModule = readFileSync(join(root, 'go.mod'), 'utf8').match(/^module\s+(\S+)/m)?.[1]; } catch {}

  const JS_PROBE = ['', '.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs', '.vue', '.svelte',
    '/index.ts', '/index.tsx', '/index.js', '/index.jsx'];
  const probe = (p) => {
    for (const s of JS_PROBE) {
      const f = posix.normalize(p + s).replace(/^\.\//, '');
      if (fileSet.has(f)) return f;
    }
    // ESM TypeScript imports `./x.js` for the source file `./x.ts`.
    const m = p.match(/^(.*)\.(m|c)?jsx?$/);
    return m ? probe(m[1]) : null;
  };
  const dirFiles = (d) => [...fileSet].find((f) => posix.dirname(f) === d) || null;

  return (from, lang, spec) => {
    if (lang === 'js') {
      if (spec.startsWith('.')) return { file: probe(posix.join(posix.dirname(from), spec)) };
      for (const [pre, target] of aliasesFor(posix.dirname(from))) {
        if (pre && spec.startsWith(pre)) {
          const f = probe(posix.join(target, spec.slice(pre.length)));
          if (f) return { file: f };
        }
      }
      const parts = spec.split('/');
      return { ext: spec.startsWith('@') ? parts.slice(0, 2).join('/') : parts[0] };
    }
    if (lang === 'php') {
      if (classIndex.has(spec)) return { file: classIndex.get(spec) };
      for (const [ns, dir] of psr4) {
        if (spec.startsWith(ns)) {
          const f = posix.normalize(dir + spec.slice(ns.length).replace(/\\/g, '/') + '.php');
          if (fileSet.has(f)) return { file: f };
        }
      }
      // Only a namespaced name can be a vendor package; a bare unknown name is a builtin or noise.
      return spec.includes('\\') ? { ext: spec.split('\\')[0] } : {};
    }
    if (lang === 'py') {
      const p = spec.replace(/\./g, '/');
      for (const c of [`${p}.py`, `${p}/__init__.py`, `src/${p}.py`, `src/${p}/__init__.py`]) {
        if (fileSet.has(c)) return { file: c };
      }
      return { ext: spec.split('.')[0] };
    }
    if (lang === 'go') {
      if (goModule && spec.startsWith(goModule + '/')) return { file: dirFiles(spec.slice(goModule.length + 1)) };
      return { ext: spec };
    }
    return {};
  };
}

// --- ORM relations: model → ["<kind> <Target>"].
const DOCTRINE_RE = /(?:#\[ORM\\|@ORM\\)(OneToOne|OneToMany|ManyToOne|ManyToMany)\s*\([^)]*?targetEntity\s*[:=]\s*["']?\\?([\w\\]+?)(?:::class)?["']?\s*[,)]/g;
const TYPEORM_RE = /@(OneToOne|OneToMany|ManyToOne|ManyToMany)\s*\(\s*\(\s*\)\s*=>\s*(\w+)/g;
const DJANGO_RE = /models\.(ForeignKey|OneToOneField|ManyToManyField)\s*\(\s*['"]?([\w.]+)['"]?/g;

function classRelations(text, re) {
  const classes = [...text.matchAll(/\bclass\s+(\w+)/g)].map((m) => [m.index, m[1]]);
  const out = [];
  for (const m of text.matchAll(re)) {
    const owner = classes.filter(([i]) => i < m.index).pop()?.[1];
    if (owner) out.push([owner, `${m[1]} ${m[2].split(/[\\.]/).pop()}`]);
  }
  return { models: classes.map(([, n]) => n), rels: out };
}

function prismaRelations(text) {
  const blocks = [...text.matchAll(/^model\s+(\w+)\s*\{([\s\S]*?)^\}/gm)];
  const names = new Set(blocks.map((b) => b[1]));
  const rels = [];
  for (const [, model, body] of blocks) {
    for (const line of body.split('\n')) {
      const m = line.trim().match(/^\w+\s+(\w+)(\[\])?(\?)?/);
      if (m && names.has(m[1])) rels.push([model, `${m[2] ? 'many' : 'one'} ${m[1]}`]);
    }
  }
  return { models: [...names], rels };
}

// Raw SQL (migrations, schema files): tables, and REFERENCES as relations.
function sqlRelations(text) {
  const parts = text.split(/CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?["`]?(\w+)["`]?/i);
  const models = []; const rels = [];
  for (let i = 1; i < parts.length; i += 2) {
    models.push(parts[i]);
    for (const m of parts[i + 1].split(/CREATE\s+TABLE|ALTER\s+TABLE/i)[0].matchAll(/REFERENCES\s+["`]?(\w+)/gi)) rels.push([parts[i], `references ${m[1]}`]);
  }
  for (const m of text.matchAll(/ALTER\s+TABLE\s+["`]?(\w+)["`]?\s+ADD\s+(?:COLUMN\s+)?[^;`'"]*?REFERENCES\s+["`]?(\w+)/gi)) rels.push([m[1], `references ${m[2]}`]);
  return { models, rels };
}

export function scanOrm(kind, text) {
  if (kind === 'prisma') return prismaRelations(text);
  if (kind === 'sql') return sqlRelations(text);
  const re = { doctrine: DOCTRINE_RE, typeorm: TYPEORM_RE, django: DJANGO_RE }[kind];
  if (!re) return { models: [], rels: [] };
  const r = classRelations(text, re);
  // Only classes that carry a relation, or sit in an ORM-mapped file, count as models.
  return { models: [...new Set(r.rels.map(([o]) => o))], rels: r.rels };
}

// --- build: the structural signature the docs were written against.
const sha = (s) => createHash('sha256').update(s).digest('hex').slice(0, 16);
export const docSha = (root, doc) => (existsSync(join(root, doc)) ? sha(readFileSync(join(root, doc))) : null);

export function build(root, cfg) {
  const files = listFiles(root).map(toPosix).filter((f) => !matches(f, cfg.ignore));
  const fileSet = new Set(files);
  const cachePath = join(dirname(configPath(root)), '.cache.json');
  let cache = {};
  try { cache = JSON.parse(readFileSync(cachePath, 'utf8')); } catch {}
  const nextCache = {};
  const read = (f) => readFileSync(join(root, f), 'utf8');

  const areaOf = (f) => cfg.areas.find((a) => matches(f, a.globs))?.name;
  const areas = Object.fromEntries(cfg.areas.map((a) => [a.name, { doc: a.doc, files: [], deps: new Set(), external: new Set() }]));
  const unmapped = [];

  // Pass 1: scan every mapped source file (cached by mtime + size); PHP files also feed the class index.
  const scanned = [];
  const classIndex = new Map();
  for (const f of files) {
    const area = areaOf(f);
    if (!area) {
      if (matches(f, cfg.sources)) unmapped.push(f);
      continue;
    }
    areas[area].files.push(f);
    const lang = langOf(f);
    if (!lang) continue;
    const st = statSync(join(root, f));
    const key = `${st.mtimeMs}:${st.size}`;
    let entry = cache[f];
    if (entry?.key !== key || !entry.defs) {
      const text = read(f);
      entry = { key, specs: scanImports(lang, text), defs: lang === 'php' ? phpDefs(text) : [] };
    }
    nextCache[f] = entry;
    entry.defs.forEach((d) => classIndex.set(d, f));
    scanned.push([f, area, lang, entry.specs]);
  }

  // Pass 2: resolve against the full file set and class index.
  const resolve = resolver(root, fileSet, classIndex);
  for (const [f, area, lang, specs] of scanned) {
    for (const s of specs) {
      const r = resolve(f, lang, s);
      if (r.file) {
        const to = areaOf(r.file);
        if (to && to !== area) areas[area].deps.add(to);
      } else if (r.ext) areas[area].external.add(r.ext);
    }
  }

  const models = {};
  const modelDocs = {};
  for (const o of cfg.orm) {
    for (const f of files.filter((x) => matches(x, o.globs))) {
      const { models: ms, rels } = scanOrm(o.kind, read(f));
      for (const m of ms) { models[m] ||= new Set(); modelDocs[m] = o.doc || cfg.unmappedDoc; }
      for (const [m, r] of rels) { (models[m] ||= new Set()).add(r); modelDocs[m] ||= o.doc || cfg.unmappedDoc; }
    }
  }

  try { mkdirSync(dirname(cachePath), { recursive: true }); writeFileSync(cachePath, JSON.stringify(nextCache)); } catch {}

  const sorted = (s) => [...s].sort();
  return {
    version: 1,
    areas: Object.fromEntries(Object.entries(areas).map(([n, a]) => [n, {
      doc: a.doc, files: a.files.sort(), deps: sorted(a.deps), external: sorted(a.external),
    }])),
    unmapped: unmapped.sort(),
    models: Object.fromEntries(Object.keys(models).sort().map((m) => [m, { doc: modelDocs[m], rels: sorted(models[m]) }])),
  };
}

// --- diff: one entry per doc that owns a structural change.
const setDiff = (a = [], b = []) => {
  const A = new Set(a); const B = new Set(b);
  return { add: b.filter((x) => !A.has(x)), del: a.filter((x) => !B.has(x)) };
};

export function diff(base, cur, unmappedDoc = DEFAULT_DOC) {
  const byDoc = {};
  const note = (doc, line) => (byDoc[doc] ||= []).push(line);
  const names = new Set([...Object.keys(base.areas || {}), ...Object.keys(cur.areas || {})]);
  for (const n of names) {
    const b = base.areas?.[n]; const c = cur.areas?.[n];
    const doc = c?.doc || b?.doc;
    if (!b) { note(doc, `area ${n}: new`); continue; }
    if (!c) { note(doc, `area ${n}: removed`); continue; }
    for (const [field, label] of [['files', 'file'], ['deps', 'depends on'], ['external', 'package']]) {
      const d = setDiff(b[field], c[field]);
      d.add.forEach((x) => note(doc, `${n}: + ${label} ${x}`));
      d.del.forEach((x) => note(doc, `${n}: - ${label} ${x}`));
    }
  }
  const u = setDiff(base.unmapped, cur.unmapped);
  u.add.forEach((x) => note(unmappedDoc, `unmapped: + file ${x} (map it to an area)`));
  const models = new Set([...Object.keys(base.models || {}), ...Object.keys(cur.models || {})]);
  for (const m of models) {
    const b = base.models?.[m]; const c = cur.models?.[m];
    const doc = c?.doc || b?.doc;
    if (!b) { note(doc, `model ${m}: new`); continue; }
    if (!c) { note(doc, `model ${m}: removed`); continue; }
    const d = setDiff(b.rels, c.rels);
    d.add.forEach((x) => note(doc, `model ${m}: + relation ${x}`));
    d.del.forEach((x) => note(doc, `model ${m}: - relation ${x}`));
  }
  return byDoc;
}

export function mermaid(g) {
  const id = (s) => s.replace(/[^\w]/g, '_');
  const lines = ['# Graph (generated: never edit by hand)', '', '## Areas', '', '```mermaid', 'flowchart LR'];
  for (const [n, a] of Object.entries(g.areas)) {
    lines.push(`  ${id(n)}["${n} (${a.files.length})"]`);
    a.deps.forEach((d) => lines.push(`  ${id(n)} --> ${id(d)}`));
  }
  lines.push('```');
  if (Object.keys(g.models).length) {
    lines.push('', '## Models', '', '```mermaid', 'flowchart LR');
    for (const [m, { rels }] of Object.entries(g.models)) {
      lines.push(`  ${id(m)}["${m}"]`);
      rels.forEach((r) => { const [k, t] = r.split(' '); lines.push(`  ${id(m)} -- ${k} --> ${id(t)}`); });
    }
    lines.push('```');
  }
  return lines.join('\n') + '\n';
}

export function writeGraph(root, cfg, g, docs) {
  const path = join(root, cfg.graph);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify({ ...g, docs }, null, 2) + '\n');
  writeFileSync(join(dirname(path), 'graph.md'), mermaid(g));
}

export function docsOf(root, cfg, g) {
  const docs = new Set([cfg.unmappedDoc]);
  Object.values(g.areas).forEach((a) => docs.add(a.doc));
  Object.values(g.models).forEach((m) => docs.add(m.doc));
  return Object.fromEntries([...docs].filter(Boolean).sort().map((d) => [d, docSha(root, d)]));
}
