export const MUSU_INDEX = 1;
export const VIPP_INDEX = 2;
export const GACHA_TICKET_INDEX = 10;
export const REROLL_TICKET_INDEX = 11;
export const ONYX_INDEX = 100;
export const ETH_INDEX = 103;
export const STONE_INDEX = 1002;
export const OBOL_INDEX = 1015;
export const HOLY_DUST_INDEX = 11011;
export const MOCHI_INDICES = [11110, 11120, 11130, 11140];
export const MOCHI_CAP_FALLBACK = 2; // until the mochi registry has synced
export const RESPEC_POTION_INDEX = 11403;
export const WONDER_EGG_INDEX = 21003;
export const SEXTANT_INDEX = 100004;

// most lootboxes opened in one go. opening N boxes makes one commit of N rolls, and its
// reveal must estimate under the Yominet RPC's ~13.5M cap. measured on-chain on a 22-item
// box: 1,324 rolls 5.2M, 5,000 rolls 13.2M, so 3,000 is about 9M, leaving ~1/3 headroom
// for boxes with more items. larger stacks open in several goes
export const MAX_LOOTBOX_OPEN = 3000;
