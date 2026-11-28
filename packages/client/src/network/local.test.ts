import { Subject } from 'rxjs';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { reloadOnHistoryChange } from './local';

// a chain whose blocks can be rewritten, the way a restore or rollback does
const chain = () => {
  const hashes = new Map<number, string>();
  return {
    hashes,
    provider: { getBlock: async (n: number) => (hashes.has(n) ? { hash: hashes.get(n)! } : null) },
  };
};

const flush = () => new Promise((r) => setTimeout(r, 0));

describe('reloadOnHistoryChange', () => {
  const reload = vi.fn();
  beforeEach(() => vi.stubGlobal('window', { location: { reload } }));
  afterEach(() => {
    reload.mockReset();
    vi.unstubAllGlobals();
  });

  const run = async (blocks$: Subject<number>, n: number) => {
    blocks$.next(n);
    await flush();
  };

  it('keeps going on a steady chain', async () => {
    const { hashes, provider } = chain();
    const blocks$ = new Subject<number>();
    reloadOnHistoryChange(blocks$, provider);
    for (let n = 1; n <= 5; n++) {
      hashes.set(n, `0x${n}`);
      await run(blocks$, n);
    }
    expect(reload).not.toHaveBeenCalled();
  });

  it('reloads when the block number goes back', async () => {
    const { hashes, provider } = chain();
    const blocks$ = new Subject<number>();
    reloadOnHistoryChange(blocks$, provider);
    hashes.set(10, '0xa');
    await run(blocks$, 10);
    await run(blocks$, 4);
    expect(reload).toHaveBeenCalledOnce();
  });

  it('reloads on a forward restore onto another history', async () => {
    const { hashes, provider } = chain();
    const blocks$ = new Subject<number>();
    reloadOnHistoryChange(blocks$, provider);
    hashes.set(80, '0xours');
    await run(blocks$, 80);
    // restore a snapshot saved at block 100 on a different branch
    hashes.set(80, '0xtheirs');
    hashes.set(100, '0xc');
    await run(blocks$, 100);
    expect(reload).toHaveBeenCalledOnce();
  });

  it('reloads on a one-block rewind that is mined over', async () => {
    const { hashes, provider } = chain();
    const blocks$ = new Subject<number>();
    reloadOnHistoryChange(blocks$, provider);
    hashes.set(7, '0x7');
    await run(blocks$, 7);
    hashes.set(7, '0x7b');
    hashes.set(8, '0x8');
    await run(blocks$, 8);
    expect(reload).toHaveBeenCalledOnce();
  });

  it('waits out an rpc error instead of reloading', async () => {
    const { hashes, provider } = chain();
    const blocks$ = new Subject<number>();
    let down = false;
    const flaky = {
      getBlock: (n: number) => (down ? Promise.reject(new Error('down')) : provider.getBlock(n)),
    };
    reloadOnHistoryChange(blocks$, flaky);
    hashes.set(3, '0x3');
    await run(blocks$, 3);
    down = true;
    await run(blocks$, 4);
    down = false;
    hashes.set(5, '0x5');
    await run(blocks$, 5);
    expect(reload).not.toHaveBeenCalled();
  });
});
