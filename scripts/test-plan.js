'use strict';
// What test.sh runs: the commands for the whole "test" list, one test, or what a diff touches.
// A tab-separated line each: "run\t<command>" (in the repository's root) and "why\t<text>".
//   node test-plan.js <repo> all
//   node test-plan.js <repo> one <file|name>     a file relative to the repository's root
//   node test-plan.js <repo> changed [<rev>]     changed since <rev> (default: the merge base
//                                                with origin/main), committed or not, and new files
//
// The test map (ops/test-map.json, else scripts/test-map.json; star's format, README.md
// "Tests"): "tests" {name: {file}}, "benches", "everything" (globs whose change runs
// everything), "map" [{files: [globs], run: [names]}] (["*"] everything, [] nothing; "unit" is
// the "test" list). Optional: "run", the repository's own harness for named tests, with
// {names} and {files}; "always", names every scoped run includes.

const fs = require('fs');
const path = require('path');
const { spawnSync } = require('child_process');

const [top, mode, arg] = process.argv.slice(2);
const out = (k, v) => console.log(`${k}\t${v}`);
const die = (m) => { console.error(`test: ${m}`); process.exit(1); };
const exists = (f) => { try { return fs.statSync(path.join(top, f)); } catch { return null; } };
const q = (s) => (/^[A-Za-z0-9._\/:=@+-]+$/.test(s) ? s : `'${s.replace(/'/g, `'\\''`)}'`);
const py = process.platform === 'win32' ? 'python' : 'python3';

const cfg = JSON.parse(fs.readFileSync(path.join(top, 'ops/build.json'), 'utf8'));
const unit = cfg.test;
if (!Array.isArray(unit) || !unit.length || unit.some((x) => typeof x !== 'string' || !x.trim() || /[\r\n]/.test(x)))
  die('ops/build.json needs "test", a list of commands (v15-build README.md, "Tests")');
for (const x of unit)
  for (const part of x.split(/&&|\|\||;|\|/))
    if (/\bcargo\s+(\+\S+\s+)?(build|check|test|clippy|run|bench|doc|nextest)\b/.test(part) && !/\s--(locked|frozen)\b/.test(part))
      die('cargo without --locked: ' + x);

const mapFile = ['ops/test-map.json', 'scripts/test-map.json'].find((f) => exists(f));
const MAP = mapFile ? JSON.parse(fs.readFileSync(path.join(top, mapFile), 'utf8')) : null;
const mapDir = mapFile ? path.posix.dirname(mapFile) : '.';
const tests = (MAP && MAP.tests) || {};
// a test's file, relative to the root: beside the map, else from the root
const fileOf = (name) => {
  const f = tests[name].file;
  const beside = path.posix.join(mapDir, f);
  return exists(beside) ? beside : f;
};
const bun = !!(exists('bun.lock') || exists('bun.lockb') || /"packageManager"\s*:\s*"bun@/.test(exists('package.json') ? fs.readFileSync(path.join(top, 'package.json'), 'utf8') : ''));

// ** any folders (or none), * within a name, ? one character (scripts/test-select.js in star)
function globRe(glob) {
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
  return new RegExp('^' + re + '$');
}
const matches = (file, globs) => (globs || []).some((g) => globRe(g).test(file));

// a script run directly (a map's test prints its own verdict)
function runScript(f) {
  if (/\.py$/.test(f)) return `${py} ${q(f)}`;
  if (/\.sh$/.test(f)) return `bash ${q(f)}`;
  if (/\.[cm]?tsx?$/.test(f)) return `bun ${q(f)}`;
  return `node ${q(f)}`;
}

// named map tests: through the map's "run" harness, else each file by itself
function mapCmds(names) {
  const list = names.filter((n) => n !== 'unit');
  const cmds = names.includes('unit') ? [...unit] : [];
  if (!list.length) return cmds;
  if (MAP.run) return [...cmds, MAP.run.replace(/\{names\}/g, list.join(' ')).replace(/\{files\}/g, list.map((n) => q(fileOf(n))).join(' '))];
  return [...cmds, ...list.map((n) => runScript(fileOf(n)))];
}

const everything = () => [...unit, ...(Object.keys(tests).length ? mapCmds(Object.keys(tests)) : [])];

// files → the names they run, or null for everything (star's select)
function select(files) {
  const run = new Set();
  let all = false;
  for (const f of files) {
    if (matches(f, MAP.everything)) { all = true; out('why', `${f}: everything (the harness, or what every test loads)`); continue; }
    const hit = (MAP.map || []).filter((e) => matches(f, e.files));
    if (!hit.length) { all = true; out('why', `${f}: no entry in ${mapFile}: everything`); continue; }
    const names = [...new Set(hit.flatMap((e) => e.run))];
    if (names.includes('*')) { all = true; out('why', `${f}: everything`); continue; }
    for (const n of names) {
      if (!(n in tests) && !(n in (MAP.benches || {})) && n !== 'unit') die(`${mapFile}: ${f} runs "${n}", which isn't a test, a bench or "unit"`);
      if (n in tests || n === 'unit') run.add(n);
    }
    out('why', `${f}: ${names.length ? names.join(', ') : 'nothing'}`);
  }
  if (all) return null;
  const always = (MAP.always || []).filter((n) => n in tests);
  return run.size ? [...new Set([...always, ...run])] : [];
}

const git = (...args) => {
  const r = spawnSync('git', args, { cwd: top, encoding: 'utf8', timeout: 60000, windowsHide: true });
  return r.status === 0 ? r.stdout.trim() : null;
};

// the nearest crate above a file: its folder and package name
function crateOf(f) {
  for (let d = path.posix.dirname(f); ; d = path.posix.dirname(d)) {
    const toml = path.join(top, d, 'Cargo.toml');
    if (fs.existsSync(toml)) {
      const m = /^\[package\][^[]*?^name\s*=\s*"([^"]+)"/m.exec(fs.readFileSync(toml, 'utf8'));
      if (m) return { dir: d, pkg: m[1] };
    }
    if (d === '.' || d === '') return null;
  }
}

function rustCmd(f) {
  const c = crateOf(f);
  if (!c) die(`${f}: no crate (Cargo.toml with a [package]) above it`);
  const rel = c.dir === '.' ? f : f.slice(c.dir.length + 1);
  const cd = c.dir === '.' ? '' : `cd ${q(c.dir)} && `;
  const base = `${cd}cargo test --locked -p ${q(c.pkg)}`;
  const stem = (p) => p.split('/')[1].replace(/\.rs$/, '');
  if (/^tests\//.test(rel)) return `${base} --test ${q(stem(rel))}`;
  if (/^benches\//.test(rel)) return `${base} --bench ${q(stem(rel))}`;
  if (/^examples\//.test(rel)) return `${base} --example ${q(stem(rel))}`;
  if (/^src\/bin\//.test(rel)) return `${base} --bin ${q(rel.split('/')[2].replace(/\.rs$/, ''))}`;
  if (rel === 'src/lib.rs') return `${base} --lib`;
  if (rel === 'src/main.rs') return `${base} --bins`;
  if (rel === 'build.rs') die(`${f}: a build script has no tests`);
  const mod = rel.replace(/^src\//, '').replace(/\.rs$/, '').replace(/\/mod$/, '').split('/').join('::');
  return `${base} ${q(mod + '::')}`;
}

const testy = (f) => /\.(test|spec)\.[cm]?[jt]sx?$/.test(f) || /(^|\/)test[-_][^/]*\.[cm]?[jt]sx?$/.test(f) || /(^|\/)(test|tests|__tests__)\//.test(f);
const testyScript = (f) => /(^|\/)(test_[^/]*|[^/]*_test)\.py$/.test(f) || /(^|\/)test[-_][^/]*\.sh$/.test(f) || /(^|\/)tests?\//.test(f);

function one(sel) {
  const f = sel.replace(/\\/g, '/').replace(/^\.\//, '');
  const st = exists(f);
  if (st && st.isFile()) {
    const name = Object.keys(tests).find((n) => fileOf(n) === f);
    if (name) return out('why', `${f}: the map's test ${name}`), mapCmds([name]);
    if (/\.rs$/.test(f)) return out('why', `${f}: its crate's tests in that file`), [rustCmd(f)];
    if (/\.(py|sh)$/.test(f) && testyScript(f)) return out('why', `${f}: a test script`), [runScript(f)];
    if (/\.[cm]?[jt]sx?$/.test(f) && testy(f)) {
      out('why', `${f}: a test file`);
      return [bun ? `bun test ${q('./' + f)}` : `node --test ${q(f)}`];
    }
    if (MAP) {
      out('why', `${f}: not a test; what the map runs for it`);
      const names = select([f]);
      return names === null ? everything() : mapCmds(names);
    }
    die(`${f}: not a test file (and no test map says what it runs)`);
  }
  if (st) die(`${f}: a folder, not a test`);
  if (sel in tests) return out('why', `${sel}: the map's test`), mapCmds([sel]);
  if (sel === 'unit') return out('why', 'unit: the "test" list'), [...unit];
  if (!/^[A-Za-z0-9_:.\-]+$/.test(sel)) die(`${sel}: no such file, and not a test name`);
  const dir = cfg.dir || '.';
  if (exists(path.posix.join(dir, 'Cargo.toml'))) {
    out('why', `${sel}: cargo tests whose name has it`);
    return [`${dir === '.' ? '' : `cd ${q(dir)} && `}cargo test --workspace --locked ${q(sel)}`];
  }
  if (bun) return out('why', `${sel}: bun tests whose name has it`), [`bun test -t ${q(sel)}`];
  die(`${sel}: no such file or test (a cargo or bun repository takes a test's name)`);
}

function changed(since) {
  if (!MAP) return out('why', 'no test map (ops/test-map.json): the whole "test" list'), [...unit];
  let base = since;
  if (!base) base = git('rev-parse', '-q', '--verify', 'origin/main') ? git('merge-base', 'HEAD', 'origin/main') : 'HEAD';
  if (!base || git('cat-file', '-e', `${base}^{commit}`) === null) return out('why', `${since || 'origin/main'}: not known here: everything`), everything();
  const diff = git('diff', '--name-only', base);
  const added = git('ls-files', '--others', '--exclude-standard');
  if (diff == null) return out('why', 'git diff failed: everything'), everything();
  const files = [...new Set([...diff.split('\n'), ...(added || '').split('\n')].map((x) => x.trim().replace(/\\/g, '/')).filter(Boolean))];
  out('why', `since ${base.slice(0, 7)}: ${files.length} file(s) changed`);
  if (!files.length) return [];
  const names = select(files);
  return names === null ? everything() : mapCmds(names);
}

let cmds;
if (mode === 'all') cmds = [...unit];
else if (mode === 'one') cmds = one(arg || die('one: a file or a test name'));
else if (mode === 'changed') cmds = changed(arg);
else die('usage: test-plan.js <repo> all|one <file|name>|changed [<rev>]');
for (const c of cmds) out('run', c);
