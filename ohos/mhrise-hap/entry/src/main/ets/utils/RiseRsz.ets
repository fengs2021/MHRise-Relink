/*
 * RiseRsz — ArkTS port of android/java/io/github/iamwilmar/mhriseport/RiseRsz.java.
 *
 * The RSZ data inside .pfb/.user/.scn/.rcol names each object's class by a type hash
 * and a CRC of the class layout. The game refuses to build an object whose CRC isn't
 * its own, so a PC mod's prefab with a stale CRC hangs the game (stuck when equipping,
 * or black after Continue). When the layout matches, swapping in the Switch CRC per
 * type is the whole fix — that's what update() does.
 *
 * Pure functions over Uint8Array: no IO, so the same code runs on the HAP.
 */

const RSZ_MAGIC: number = 0x005a5352; // "RSZ\0"

function rszU32(data: Uint8Array, at: number): number {
  if (at < 0 || at + 4 > data.length) return 0;
  return (data[at] | (data[at + 1] << 8) | (data[at + 2] << 16) | (data[at + 3] << 24)) >>> 0;
}

function rszPutU32(data: Uint8Array, at: number, value: number): void {
  if (at < 0 || at + 4 > data.length) return;
  data[at] = value & 0xff;
  data[at + 1] = (value >>> 8) & 0xff;
  data[at + 2] = (value >>> 16) & 0xff;
  data[at + 3] = (value >>> 24) & 0xff;
}

// Low 32 bits of a LE int64 at `at`.
function rszU32Lo(data: Uint8Array, at: number): number {
  return rszU32(data, at);
}

export class RiseRsz {
  // Walks every RSZ block and calls visit(offset, type, crc) for each instance row.
  private static each(data: Uint8Array, visit: (at: number, type: number, crc: number) => void): void {
    for (let i = 0; i + 48 <= data.length; i += 4) {
      if (rszU32(data, i) !== RSZ_MAGIC) continue;
      const version = rszU32(data, i + 4);
      const count = rszU32(data, i + 12);
      const instances = rszU32Lo(data, i + 24);
      const payload = rszU32Lo(data, i + 32);
      if (version <= 0 || version > 64 || count <= 0 || instances < 48 || payload < instances) continue;
      if (i + instances + 8 * count > data.length) continue;
      for (let k = 0; k < count; k++) {
        const at = i + instances + 8 * k;
        visit(at, rszU32(data, at), rszU32(data, at + 4));
      }
    }
  }

  // Fills type -> CRC from a file that already works (the Switch game's own copy).
  static collect(data: Uint8Array, crcs: Map<number, number>): void {
    RiseRsz.each(data, (at: number, type: number, crc: number) => {
      if (type !== 0 && !crcs.has(type)) crcs.set(type, crc);
    });
  }

  // The set of class types a file's objects use.
  static types(data: Uint8Array, out: Set<number>): void {
    RiseRsz.each(data, (at: number, type: number, crc: number) => {
      if (type !== 0) out.add(type);
    });
  }

  // Puts the known CRC on every object whose type is known and currently differs.
  static update(data: Uint8Array, crcs: Map<number, number>): number {
    let changed: number = 0;
    RiseRsz.each(data, (at: number, type: number, crc: number) => {
      if (type === 0) return;
      const own: number | undefined = crcs.get(type);
      if (own !== undefined && own !== crc) {
        rszPutU32(data, at + 4, own);
        changed++;
      }
    });
    return changed;
  }
}
