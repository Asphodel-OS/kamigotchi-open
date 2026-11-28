#!/usr/bin/env node
// Redeploys systems into the running local world as you save them.
//
//   node dev.cjs            (or: stack.sh dev)
//
// A saved system redeploys itself. A saved library (or anything else under src/)
// redeploys every system that imports it, directly or not. A save that doesn't
// compile, or whose deploy would revert, changes nothing on the chain: forge
// simulates the whole upgrade first and nothing is sent unless that succeeds.
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');

const ROOT = path.resolve(__dirname, '../..');
const CONTRACTS = path.join(ROOT, 'packages/contracts');
const SRC = path.join(CONTRACTS, 'src');
const STACK = path.join(__dirname, 'stack.sh');
const DEBOUNCE_MS = 300;

const tty = process.stdout.isTTY;
const paint = (code) => (s) => (tty ? `\x1b[${code}m${s}\x1b[0m` : String(s));
const dim = paint(2);
const red = paint(31);
const green = paint(32);
const yellow = paint(33);
const cyan = paint(36);
const stamp = () => dim(new Date().toLocaleTimeString('en-GB'));
const say = (msg) => console.log(`${stamp()} ${msg}`);

//////////////////
// WHICH SYSTEMS DOES A FILE AFFECT

// first path segment of an import -> directory, from remappings.txt
function remappings() {
  const out = [];
  const text = fs.readFileSync(path.join(CONTRACTS, 'remappings.txt'), 'utf8');
  for (const line of text.split('\n')) {
    const [from, to] = line.trim().split('=');
    if (from && to) out.push([from, path.join(CONTRACTS, to)]);
  }
  return out;
}

function sourceFiles(dir, out = []) {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) sourceFiles(full, out);
    else if (entry.name.endsWith('.sol')) out.push(full);
  }
  return out;
}

// file -> the files that import it
function importers() {
  const maps = remappings();
  const reverse = new Map();
  for (const file of sourceFiles(SRC)) {
    const text = fs.readFileSync(file, 'utf8');
    for (const m of text.matchAll(/^\s*import\s[^"';]*["']([^"']+)["']/gm)) {
      const spec = m[1];
      const mapped = maps.find(([from]) => spec.startsWith(from));
      const target = spec.startsWith('.')
        ? path.resolve(path.dirname(file), spec)
        : mapped
          ? path.join(mapped[1], spec.slice(mapped[0].length))
          : null;
      if (!target || !target.startsWith(SRC)) continue;
      if (!reverse.has(target)) reverse.set(target, new Set());
      reverse.get(target).add(file);
    }
  }
  return reverse;
}

// systems the local deploy knows about
function deployable() {
  const config = JSON.parse(fs.readFileSync(path.join(CONTRACTS, 'deploy.json'), 'utf8'));
  return new Set(config.systems.map((s) => s.name));
}

function affectedSystems(files) {
  const reverse = importers();
  const known = deployable();
  const seen = new Set(files);
  const queue = [...files];
  while (queue.length) {
    for (const parent of reverse.get(queue.pop()) || []) {
      if (seen.has(parent)) continue;
      seen.add(parent);
      queue.push(parent);
    }
  }
  const systemsDir = path.join(SRC, 'systems') + path.sep;
  return [...seen]
    .filter((f) => f.startsWith(systemsDir))
    .map((f) => path.basename(f, '.sol'))
    .filter((name) => known.has(name))
    .sort();
}

//////////////////
// CLIENT ABIS

// build output of the compiler the stack deploys with (set by stack.sh)
const OUT = process.env.STACK_OUT || path.join(CONTRACTS, 'out-solar');
const CLIENT_ABI = path.join(ROOT, 'packages/client/abi');

// compilers order ABI entries differently, so compare them as sets
const abiKey = (abi) => JSON.stringify(abi.map((e) => JSON.stringify(e)).sort());

// copy the ABI of each system whose interface changed into the client, which
// vite then hot-reloads. returns the names written
function syncAbis(systems) {
  const changed = [];
  for (const name of systems) {
    const built = path.join(OUT, `${name}.sol`, `${name}.json`);
    const target = path.join(CLIENT_ABI, `${name}.json`);
    if (!fs.existsSync(built)) continue;
    const { abi, methodIdentifiers } = JSON.parse(fs.readFileSync(built, 'utf8'));
    const current = fs.existsSync(target) ? JSON.parse(fs.readFileSync(target, 'utf8')) : null;
    if (current && abiKey(current.abi) === abiKey(abi)) continue;
    fs.writeFileSync(target, JSON.stringify({ abi, methodIdentifiers }, null, 2) + '\n');
    changed.push(name);
  }
  return changed;
}

//////////////////
// UPGRADE

function upgrade(systems) {
  return new Promise((resolve) => {
    const child = spawn('bash', [STACK, 'upgrade', systems.join(',')], { cwd: ROOT });
    let output = '';
    child.stdout.on('data', (d) => (output += d));
    child.stderr.on('data', (d) => (output += d));
    child.on('close', (code) => resolve({ ok: code === 0, output }));
  });
}

let pending = new Set();
let timer;
let running = false;

async function flush() {
  if (running || pending.size === 0) return;
  running = true;
  const files = [...pending].filter((f) => fs.existsSync(f));
  pending = new Set();

  let systems = [];
  try {
    systems = affectedSystems(files);
  } catch (e) {
    say(red(`could not read the sources: ${e.message}`));
  }
  const names = files.map((f) => path.relative(SRC, f)).join(', ');
  if (systems.length === 0) {
    say(dim(`${names}: no deployed system depends on it`));
  } else {
    const list = systems.length > 6 ? `${systems.length} systems` : systems.join(', ');
    say(`${cyan(names)} → redeploying ${list}`);
    const started = Date.now();
    const { ok, output } = await upgrade(systems);
    const secs = ((Date.now() - started) / 1000).toFixed(1);
    if (ok) {
      say(green(`✓ live in ${secs}s`));
      const abis = syncAbis(systems);
      if (abis.length) {
        say(`${cyan('client ABI updated')}: ${abis.join(', ')}`);
        say(dim('TypeScript types are not regenerated here: pnpm -F contracts build:abi:types'));
      }
    } else {
      say(red(`✗ not deployed (${secs}s) — the running world is unchanged`));
      // stack.sh already trimmed the log to the compiler's or forge's message
      const detail = output
        .split('\n')
        .filter((l) => !/^\s*[▸✗]/.test(l.replace(/\x1b\[\d+m/g, '')));
      console.log(detail.join('\n').trimEnd());
      say(yellow('fix and save again'));
    }
  }
  running = false;
  if (pending.size) flush();
}

function onChange(_event, name) {
  if (!name || !name.endsWith('.sol')) return;
  pending.add(path.join(SRC, name));
  clearTimeout(timer);
  timer = setTimeout(flush, DEBOUNCE_MS);
}

fs.watch(SRC, { recursive: true }, onChange);
say(`watching ${path.relative(ROOT, SRC)} — save a contract to redeploy it (Ctrl-C to stop)`);
