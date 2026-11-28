#!/usr/bin/env node
// Live view of the local chain: one screen that redraws in place, instead of
// anvil's endless block log. Read-only; quit with q or Ctrl-C.
//
//   node watch.cjs            (or: stack.sh watch)
//
// env: RPC, WORLD (default: packages/contracts/.env.local), STATE (.local-stack)
const fs = require('fs');
const path = require('path');

const ROOT = path.resolve(__dirname, '../..');
const CONTRACTS = path.join(ROOT, 'packages/contracts');
const STATE = process.env.STATE || path.join(ROOT, '.local-stack');
const RPC = process.env.RPC || 'http://127.0.0.1:8545';

const SPARK = '▁▂▃▄▅▆▇█';
const WINDOW = 60; // blocks in the activity strip
const MAX_TXS = 200; // transactions kept for the list

const tty = process.stdout.isTTY;
const paint = (code) => (s) => (tty ? `\x1b[${code}m${s}\x1b[0m` : String(s));
const bold = paint(1);
const dim = paint(2);
const red = paint(31);
const green = paint(32);
const yellow = paint(33);
const cyan = paint(36);

//////////////////
// RPC

let rpcId = 0;
async function rpc(calls) {
  const body = calls.map(([method, params = []]) => ({
    jsonrpc: '2.0',
    id: rpcId++,
    method,
    params,
  }));
  const res = await fetch(RPC, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(3000),
  });
  const out = await res.json();
  const byId = new Map(out.map((r) => [r.id, r.result]));
  return body.map((b) => byId.get(b.id));
}
const call = (to, data) => ['eth_call', [{ to, data }, 'latest']];
const num = (hex) => parseInt(hex, 16);
const word = (hex, i) => hex.slice(2 + 64 * i, 2 + 64 * (i + 1));

//////////////////
// WORLD + SYSTEM NAMES

function worldAddress() {
  if (process.env.WORLD) return process.env.WORLD;
  try {
    const env = fs.readFileSync(path.join(CONTRACTS, '.env.local'), 'utf8');
    return /^WORLD="?(0x[0-9a-fA-F]{40})/m.exec(env)?.[1];
  } catch {
    return undefined;
  }
}

// name -> encoded id. the files are generated with trailing commas, so scan them
function readIds(file) {
  try {
    const text = fs.readFileSync(path.join(CONTRACTS, file), 'utf8');
    const out = [];
    const re = /"([^"]+)":\s*\{[^}]*?"encodedID":\s*"(0x[0-9a-fA-F]{64})"/g;
    for (let m; (m = re.exec(text)); ) out.push({ name: m[1], id: m[2] });
    return out;
  } catch {
    return [];
  }
}

const SYSTEMS_SELECTOR = '0x0d59332e'; // World.systems()
const COMPONENTS_SELECTOR = '0xba62fbe4'; // World.components()
const LOOKUP_SELECTOR = '0xfbdfa1ea'; // getEntitiesWithValue(uint256)

// address -> contract name, read from the world's two registries
async function loadNames(world) {
  const names = new Map();
  if (!world) return names;
  const sources = [
    [SYSTEMS_SELECTOR, readIds('systemIDs.json'), ''],
    [COMPONENTS_SELECTOR, readIds('componentIDs.json'), 'Component'],
  ];
  for (const [selector, ids, suffix] of sources) {
    const [registryWord] = await rpc([call(world, selector)]);
    if (!registryWord || registryWord.length < 66) continue;
    const registry = '0x' + registryWord.slice(-40);
    const results = await rpc(ids.map((s) => call(registry, LOOKUP_SELECTOR + s.id.slice(2))));
    results.forEach((r, i) => {
      // uint256[]: offset, length, entries. the entry is the contract's address
      if (!r || num('0x' + word(r, 1)) === 0) return;
      names.set('0x' + word(r, 2).slice(-40), ids[i].name + suffix);
    });
  }
  return names;
}

//////////////////
// STATE

const state = {
  world: worldAddress(),
  names: new Map(),
  head: -1,
  blocks: [], // { number, timestamp, txs, gas } for the last WINDOW blocks
  txs: [], // newest first
  totals: { txs: 0, failed: 0 },
  mining: '',
  notice: '',
  down: false,
  scroll: 0,
};

function reset(reason) {
  state.head = -1;
  state.blocks = [];
  state.txs = [];
  state.totals = { txs: 0, failed: 0 };
  state.notice = reason;
}

async function refreshMining() {
  const [auto, interval] = await rpc([['anvil_getAutomine'], ['anvil_getIntervalMining']]);
  state.mining = auto ? 'instant (one block per tx)' : interval ? `${interval}s blocks` : 'manual';
}

async function tick() {
  let latest;
  try {
    [latest] = await rpc([['eth_blockNumber']]);
    if (latest === undefined) throw new Error('no result');
  } catch {
    if (!state.down) reset('');
    state.down = true;
    return;
  }
  const head = num(latest);

  if (state.down) {
    state.down = false;
    state.world = worldAddress();
    state.names = new Map();
  }
  if (head < state.head) {
    reset(`chain rewound to block ${head} at ${new Date().toLocaleTimeString()}`);
    state.world = worldAddress();
    state.names = new Map();
  }
  if (state.names.size === 0) state.names = await loadNames(state.world).catch(() => new Map());
  await refreshMining().catch(() => {});
  if (head === state.head) return;

  // on first sight, only backfill the window
  const from = Math.max(state.head + 1, head - WINDOW + 1, 0);
  const numbers = [];
  for (let n = from; n <= head; n++) numbers.push(n);
  const blocks = await rpc(
    numbers.map((n) => ['eth_getBlockByNumber', ['0x' + n.toString(16), true]])
  );
  const busy = blocks.filter((b) => b && b.transactions.length);
  const receipts = await rpc(busy.map((b) => ['eth_getBlockReceipts', [b.number]]));
  const receiptOf = new Map();
  receipts.flat().forEach((r) => r && receiptOf.set(r.transactionHash, r));

  let unknown = false;
  for (const b of blocks) {
    if (!b) continue;
    state.blocks.push({
      number: num(b.number),
      timestamp: num(b.timestamp),
      txs: b.transactions.length,
      gas: num(b.gasUsed),
    });
    for (const t of b.transactions) {
      const r = receiptOf.get(t.hash);
      const ok = r ? r.status === '0x1' : undefined;
      const to = t.to ? t.to.toLowerCase() : null;
      if (to && !state.names.has(to) && to !== state.world?.toLowerCase()) unknown = true;
      state.txs.unshift({
        block: num(b.number),
        timestamp: num(b.timestamp),
        from: t.from,
        to,
        created: r?.contractAddress,
        gas: r ? num(r.gasUsed) : 0,
        ok,
      });
      state.totals.txs++;
      if (ok === false) state.totals.failed++;
    }
  }
  state.blocks = state.blocks.slice(-WINDOW);
  state.txs = state.txs.slice(0, MAX_TXS);
  state.head = head;
  // a call to an address the registry didn't name: a system was upgraded
  if (unknown) state.names = await loadNames(state.world).catch(() => state.names);
}

//////////////////
// RENDER

const short = (a) => (a ? `${a.slice(0, 6)}…${a.slice(-4)}` : '');
const gasText = (g) =>
  g >= 1e6 ? `${(g / 1e6).toFixed(2)}M` : g >= 1e3 ? `${(g / 1e3).toFixed(0)}k` : `${g}`;
// signed seconds -> "3h 12m ahead of" / "2y 274d behind"
function span(secs) {
  const a = Math.abs(secs);
  const units = [
    ['y', 31536000],
    ['d', 86400],
    ['h', 3600],
    ['m', 60],
    ['s', 1],
  ];
  const i = units.findIndex(([, size]) => a >= size);
  const [u1, s1] = units[i];
  const next = units[i + 1];
  const rest = next ? ` ${Math.floor((a % s1) / next[1])}${next[0]}` : '';
  return `${Math.floor(a / s1)}${u1}${rest} ${secs > 0 ? 'ahead of' : 'behind'}`;
}
const clock = (ts) => new Date(ts * 1000).toLocaleTimeString('en-GB');

function readState(file) {
  try {
    return fs.readFileSync(path.join(STATE, file), 'utf8').trim();
  } catch {
    return '';
  }
}

function snapshots() {
  try {
    return fs
      .readdirSync(path.join(STATE, 'snapshots'))
      .filter((f) => f.endsWith('.meta'))
      .map((f) => {
        const block = /block=(\d+)/.exec(readState(`snapshots/${f}`))?.[1];
        return `${f.replace(/\.meta$/, '')}${block ? dim(` @${block}`) : ''}`;
      });
  } catch {
    return [];
  }
}

function target(tx) {
  if (!tx.to) return cyan(`deploy ${short(tx.created)}`);
  const name = state.names.get(tx.to);
  if (name) return name;
  if (tx.to === state.world?.toLowerCase()) return 'World';
  return dim(short(tx.to));
}

function render() {
  const cols = process.stdout.columns || 100;
  const rows = process.stdout.rows || 30;
  const lines = [];
  const rule = dim('─'.repeat(Math.min(cols, 100)));

  lines.push(
    `${bold('KAMIGOTCHI LOCAL')}  ${dim(RPC)}   world ${state.world ? short(state.world) : red('unset')}`
  );
  lines.push(rule);

  if (state.down) {
    lines.push(red('anvil is not answering') + dim('  — start it with: stack.sh start'));
  } else if (state.head < 0) {
    lines.push(dim('connecting…'));
  } else {
    const last = state.blocks[state.blocks.length - 1];
    const drift = last ? last.timestamp - Math.floor(Date.now() / 1000) : 0;
    const driftText =
      Math.abs(drift) < 5 ? dim('in step with your clock') : yellow(`${span(drift)} your clock`);
    lines.push(
      `block ${bold(state.head.toLocaleString('en-US'))}   mining ${state.mining}   ` +
        `chain time ${last ? clock(last.timestamp) : '?'} ${driftText}`
    );

    const peak = Math.max(1, ...state.blocks.map((b) => b.txs));
    const strip = state.blocks
      .map((b) => (b.txs === 0 ? dim('·') : SPARK[Math.min(7, Math.ceil((b.txs / peak) * 7))]))
      .join('');
    const windowTxs = state.blocks.reduce((s, b) => s + b.txs, 0);
    const windowGas = state.blocks.reduce((s, b) => s + b.gas, 0);
    lines.push(
      `last ${state.blocks.length} blocks  ${strip}  ${windowTxs} txs, ${gasText(windowGas)} gas`
    );

    const failed = state.totals.failed ? red(`${state.totals.failed} failed`) : dim('0 failed');
    lines.push(
      `since watching  ${state.totals.txs} txs, ${failed}   contracts named ${state.names.size}`
    );

    const checkpoint = readState('checkpoint') ? green('set') : dim('none');
    const snaps = snapshots();
    lines.push(
      `checkpoint ${checkpoint}   snapshots ${snaps.length ? snaps.join(', ') : dim('none')}`
    );
  }
  if (state.notice) lines.push(yellow(`⟲ ${state.notice}`));
  lines.push(rule);

  const room = Math.max(3, rows - lines.length - 3);
  const maxScroll = Math.max(0, state.txs.length - room);
  state.scroll = Math.min(state.scroll, maxScroll);
  lines.push(
    dim('time      block   target                          from          gas      result')
  );
  const shown = state.txs.slice(state.scroll, state.scroll + room);
  for (const tx of shown) {
    const result = tx.ok === undefined ? dim('?') : tx.ok ? green('ok') : red('reverted');
    const name = target(tx);
    // pad on the visible text, not the color codes
    const visible = name.replace(/\x1b\[\d+m/g, '');
    const padded = name + ' '.repeat(Math.max(1, 32 - visible.length));
    lines.push(
      `${clock(tx.timestamp)}  ${String(tx.block).padEnd(6)}  ${padded}${short(tx.from).padEnd(12)}  ` +
        `${gasText(tx.gas).padEnd(7)}  ${result}`
    );
  }
  if (!state.down && state.txs.length === 0) lines.push(dim('no transactions yet'));
  while (lines.length < rows - 2) lines.push('');
  const more = state.scroll > 0 ? `  showing from #${state.scroll + 1}` : '';
  lines.push(dim(`q quit   ↑/↓ scroll   c clear list${more}`));

  // home, then overwrite each line and clear its tail: no flicker, no scrollback
  process.stdout.write('\x1b[H' + lines.map((l) => l + '\x1b[K').join('\n') + '\x1b[J');
}

//////////////////
// MAIN

function quit() {
  if (tty) process.stdout.write('\x1b[?25h\x1b[?1049l'); // cursor back, leave the alternate screen
  process.exit(0);
}

async function main() {
  if (!tty) {
    // piped: print one frame and leave
    await tick();
    render();
    process.stdout.write('\n');
    return;
  }
  process.stdout.write('\x1b[?1049h\x1b[?25l'); // alternate screen, hide cursor
  process.on('SIGINT', quit);
  process.on('SIGTERM', quit);
  process.stdout.on('resize', render);

  process.stdin.setRawMode(true);
  process.stdin.resume();
  process.stdin.on('data', (key) => {
    const k = key.toString();
    if (k === 'q' || k === '\x03') quit();
    if (k === '\x1b[A') state.scroll = Math.max(0, state.scroll - 1);
    if (k === '\x1b[B') state.scroll += 1;
    if (k === 'c') {
      state.txs = [];
      state.totals = { txs: 0, failed: 0 };
      state.notice = '';
    }
    render();
  });

  for (;;) {
    await tick().catch(() => {});
    render();
    await new Promise((r) => setTimeout(r, 1000));
  }
}

main();
