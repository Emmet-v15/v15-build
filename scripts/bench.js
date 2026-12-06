'use strict';
// Benchmarks for every app (WORKFLOW.md §7; bench.sh runs them): numbers, never pass marks. A
// bench command prints `BENCH {"name":…,"value":…,"unit":…,"better":"lower"|"higher"}` lines
// (optional "floor": a ratio's least change worth a flag, in its unit; "abs": compare by
// difference, flagged when worse by more than this). Each run's numbers are appended to the
// app's history and compared with their baseline, the median of the last 5 ok runs on this
// machine (3 at least): 3x worse is flagged, and nothing ever fails for it.
// The history is state/bench/history.jsonl in the main checkout (gitignored; a worktree shares
// it), or BENCH_DIR: the same records star's scripts/bench.js writes, so one file serves both.
//   node bench.js plan <repo> [name]        the commands: "run\t<label>\t<cmd>", "skip\t<label>\t<why>"
//   node bench.js collect <repo> <runs>     <runs>: "label\tok(0|1)\tlog" lines; records and prints
//   node bench.js show <repo>               the last run against its baselines
//   node bench.js record <repo> <name> <value> [unit] [lower|higher]   one number

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const FACTOR = 3;
const WINDOW = 5;
const MIN_RUNS = 3;

const [cmd, top, ...args] = process.argv.slice(2);
const die = (m) => { console.error(`bench: ${m}`); process.exit(2); };
if (!cmd || !top) die('usage: bench.js plan|collect|show|record <repo> …');
const git = (...a) => {
  const r = spawnSync('git', a, { cwd: top, encoding: 'utf8', timeout: 10000, windowsHide: true });
  return r.status === 0 ? r.stdout.trim() : null;
};

// state/bench of the main checkout (a worktree's git common dir is the main one's .git)
function dir() {
  if (process.env.BENCH_DIR) return process.env.BENCH_DIR;
  const common = git('rev-parse', '--path-format=absolute', '--git-common-dir');
  if (common && path.basename(common) === '.git') return path.join(path.dirname(common), 'state', 'bench');
  return path.join(top, 'state', 'bench');
}
const historyFile = () => path.join(dir(), 'history.jsonl');
const history = () => {
  try {
    return fs.readFileSync(historyFile(), 'utf8').split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
  } catch { return []; }
};
const median = (xs) => { const s = [...xs].sort((a, b) => a - b); const n = s.length; return n % 2 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2; };
const fmt = (v) => (Math.abs(v) >= 100 ? v.toFixed(0) : Math.abs(v) >= 1 ? v.toFixed(2) : v.toPrecision(2));

function compare(b, hist, host = os.hostname()) {
  const past = hist.filter((h) => h.name === b.name && h.host === host && h.ok).slice(-WINDOW);
  if (past.length < MIN_RUNS) return { base: null, n: past.length, flag: false, why: `${past.length} run(s) so far` };
  const base = median(past.map((h) => h.value));
  const lower = (b.better || 'lower') !== 'higher';
  const diff = lower ? b.value - base : base - b.value;
  if (b.abs != null) {
    const flag = diff > b.abs;
    return { base, n: past.length, worse: diff, flag, why: `${diff >= 0 ? '+' : ''}${diff.toFixed(2)} ${b.unit || ''} on ${fmt(base)}`.trim() };
  }
  const tiny = 1e-9;
  const ratio = lower ? Math.max(b.value, tiny) / Math.max(base, tiny) : Math.max(base, tiny) / Math.max(b.value, tiny);
  const flag = ratio >= FACTOR && diff > (b.floor ?? 0);
  return { base, n: past.length, worse: ratio, flag, why: `${ratio.toFixed(2)}x ${lower ? 'its' : 'below its'} baseline ${fmt(base)}` };
}

function record(numbers, run = Date.now().toString(36)) {
  const hist = history();
  const host = os.hostname();
  const sha = git('rev-parse', 'HEAD');
  const rows = numbers.map((b) => ({ ...b, ...compare(b, hist, host) }));
  try {
    fs.mkdirSync(dir(), { recursive: true });
    fs.appendFileSync(historyFile(), numbers.map((b) => JSON.stringify({ t: new Date().toISOString(), run, sha, host, name: b.name, value: b.value,
      unit: b.unit, better: b.better, ...(b.floor != null && { floor: b.floor }), ...(b.abs != null && { abs: b.abs }), test: b.test, ok: !!b.ok })).join('\n') + (numbers.length ? '\n' : ''));
  } catch (e) { console.log(`bench: the history wasn't written (${e.message})`); }
  return rows;
}

function table(rows) {
  const w = Math.max(4, ...rows.map((r) => r.name.length));
  return rows.map((r) => `${r.flag ? 'FLAG' : '    '}  ${r.name.padEnd(w)}  ${fmt(r.value).padStart(8)} ${(r.unit || '').padEnd(5)}  ${r.base == null ? `(no baseline: ${r.why})` : r.why}`);
}

function parse(line) {
  const m = /^BENCH (\{.*\})\s*$/.exec(line);
  if (!m) return null;
  try {
    const b = JSON.parse(m[1]);
    if (!b || typeof b.name !== 'string' || !Number.isFinite(b.value)) return null;
    return { name: b.name, value: +b.value.toFixed(4), unit: b.unit || '', better: b.better === 'higher' ? 'higher' : 'lower',
      ...(b.floor != null && { floor: b.floor }), ...(b.abs != null && { abs: b.abs }) };
  } catch { return null; }
}

function report(rows) {
  console.log(table(rows).join('\n'));
  const flagged = rows.filter((r) => r.flag).length;
  console.log(`bench: ${rows.length} number(s)${flagged ? `, ${flagged} flagged (3x their baseline or past their abs; not blocking)` : ''}; ${historyFile()}`);
}

if (cmd === 'plan') {
  const name = args[0] || '';
  const cfg = JSON.parse(fs.readFileSync(path.join(top, 'ops/build.json'), 'utf8'));
  const list = cfg.bench || [];
  if (!Array.isArray(list) || list.some((x) => typeof x !== 'string' || /[\r\n]/.test(x))) die('ops/build.json "bench": a list of commands');
  const mapFile = ['ops/test-map.json', 'scripts/test-map.json'].find((f) => fs.existsSync(path.join(top, f)));
  const map = mapFile ? JSON.parse(fs.readFileSync(path.join(top, mapFile), 'utf8')) : {};
  let n = 0;
  list.forEach((c, i) => {
    if (name && !c.includes(name)) return;
    n++;
    console.log(`run\tbench ${i + 1}\t${c}`);
  });
  for (const [k, b] of Object.entries(map.benches || {})) {
    if (name && k !== name) continue;
    n++;
    if (b.env && process.env[b.env] !== '1') { console.log(`skip\t${k}\tonly with ${b.env}=1`); continue; }
    const beside = path.posix.join(path.posix.dirname(mapFile), b.file);
    const f = fs.existsSync(path.join(top, beside)) ? beside : b.file;
    const run = map.benchRun ? map.benchRun.replace(/\{names\}/g, k).replace(/\{files\}/g, f) : `${/\.py$/.test(f) ? (process.platform === 'win32' ? 'python' : 'python3') : 'node'} ${f}`;
    console.log(`run\t${k}\t${run}`);
  }
  if (!n) die(name ? `no bench named or running "${name}"` : 'no benches: ops/build.json "bench", or the test map\'s "benches"');
} else if (cmd === 'collect') {
  const runs = fs.readFileSync(args[0], 'utf8').split('\n').filter(Boolean).map((l) => l.replace(/\r$/, '').split('\t'));
  const numbers = [];
  for (const [label, ok, log] of runs) {
    let text = '';
    try { text = fs.readFileSync(log, 'utf8'); } catch {}
    for (const line of text.split(/\r?\n/)) { const b = parse(line); if (b) numbers.push({ ...b, test: label, ok: ok === '1' }); }
  }
  if (!numbers.length) { console.log('bench: no BENCH lines'); process.exit(0); }
  report(record(numbers));
} else if (cmd === 'show') {
  const hist = history();
  const lastRun = hist.length ? hist[hist.length - 1].run : null;
  const rows = hist.filter((h) => h.run === lastRun);
  if (!rows.length) { console.log(`no numbers yet (${historyFile()})`); process.exit(0); }
  const before = hist.filter((h) => h.run !== lastRun);
  console.log(`the run of ${rows[0].t} (${rows[0].sha ? rows[0].sha.slice(0, 7) : 'no commit'}), ${rows.length} numbers:`);
  console.log(table(rows.map((r) => ({ ...r, ...compare(r, before, r.host) }))).join('\n'));
} else if (cmd === 'record') {
  const [name, v, unit = '', better = 'lower'] = args;
  const value = Number(v);
  if (!name || !Number.isFinite(value) || !['lower', 'higher'].includes(better)) die('record <name> <value> [unit] [lower|higher]');
  report(record([{ name, value: +value.toFixed(4), unit, better, test: 'record', ok: true }]));
} else die(`unknown command ${cmd}`);
