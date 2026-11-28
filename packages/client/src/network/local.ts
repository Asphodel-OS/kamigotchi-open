import { Observable } from 'rxjs';

// anvil's chain id, and the id older local setups used
const LOCAL_CHAIN_IDS = [31337, 1337];

export const isLocalChain = (chainId: number) => LOCAL_CHAIN_IDS.includes(chainId);

type BlockReader = { getBlock(n: number): Promise<{ hash: string | null } | null> };

// A local chain can be rolled back, restored from a snapshot or redeployed while
// the page is open (scripts/services: rollback, snapshot restore, start:fresh).
// The synced state and the tx queue's nonce then describe a chain that no longer
// exists, and a transaction sent with the old nonce is never mined. Starting over
// is the only safe response.
//
// The block number alone misses a restore that lands further ahead (save a
// snapshot, roll back, restore it) and a one-block rewind. So each new block also
// checks that the last block seen still has the hash it had: any rewrite of
// history changes it, or removes the block.
export function reloadOnHistoryChange(blockNumber$: Observable<number>, provider: BlockReader) {
  let last: { number: number; hash: string } | undefined;
  let busy = false;

  const reload = (why: string) => {
    console.warn(`[local] chain history changed (${why}), reloading`);
    window.location.reload();
  };

  return blockNumber$.subscribe(async (blockNumber) => {
    if (busy) return; // the next block checks again
    busy = true;
    try {
      if (last) {
        if (blockNumber < last.number) {
          return reload(`went back from block ${last.number} to ${blockNumber}`);
        }
        const seen = await provider.getBlock(last.number);
        if (seen?.hash !== last.hash) return reload(`block ${last.number} was replaced`);
      }
      const head = await provider.getBlock(blockNumber);
      if (head?.hash) last = { number: blockNumber, hash: head.hash };
    } catch {
      // anvil restarting mid-restore: keep the last block and check it next time
    } finally {
      busy = false;
    }
  });
}
