import { describe, expect, it } from 'vitest';

import { GasEstimationCache, isGasCacheable } from './gasCache';

describe('isGasCacheable', () => {
  it('skips reveals, whose cost depends on how many rolls the commits hold', () => {
    expect(isGasCacheable('system.droptable.item.reveal')).toBe(false);
    expect(isGasCacheable('system.kami.gacha.reveal')).toBe(false);
    expect(isGasCacheable('system.kami.sacrifice.reveal')).toBe(false);
  });
  it('caches everything else', () => {
    expect(isGasCacheable('system.account.move')).toBe(true);
    expect(isGasCacheable('system.harvest.collect')).toBe(true);
  });
});

describe('GasEstimationCache.generateKey', () => {
  it('gives two reveals of one commit the same key, which is why reveals skip the cache', () => {
    const cache = new GasEstimationCache();
    const small = cache.generateKey('system.droptable.item.reveal', 'executeTyped', [['0x1']]);
    const big = cache.generateKey('system.droptable.item.reveal', 'executeTyped', [['0x2']]);
    expect(small).toBe(big);
  });
});
