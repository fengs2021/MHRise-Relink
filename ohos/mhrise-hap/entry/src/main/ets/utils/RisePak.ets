/*
 * RisePak — ArkTS port of android/java/io/github/iamwilmar/mhriseport/RisePak.java.
 *
 * A RE Engine PAK is a 16-byte header ("KPKA", version 4, entry count) followed by
 * 48-byte rows of (pathHash, offset, packedSize, size, flags, reserved). The path hash
 * is two murmur3 words over the upper/lower-case UTF-16LE path, so a resource is found
 * by name without a string table.
 *
 * decompress() covers the two compression methods the Switch data uses (raw DEFLATE and
 * method 0); method 2 is zstd, which the port doesn't ship, so those entries report
 * "unsupported" instead of producing garbage. Encrypted rows (flags bits 4..23) are
 * refused the same way the Android source refuses them.
 */
import { inflateRaw } from './SaveConvert';

const PAK_MAGIC: number = 0x414b504b;
const ROW_BYTES: number = 48;

export class PakEntry {
  pak: string = '';       // absolute path of the container
  offset: number = 0;
  packed: number = 0;     // bytes stored
  size: number = 0;       // bytes after decompression
  flags: number = 0;
}

function u32(b: Uint8Array, at: number): number {
  return (b[at] | (b[at + 1] << 8) | (b[at + 2] << 16) | (b[at + 3] << 24)) >>> 0;
}

// Reads a little-endian int64 as a JS number (PAK offsets stay far below 2^53).
function u64(b: Uint8Array, at: number): number {
  const lo: number = u32(b, at);
  const hi: number = u32(b, at + 4);
  return hi * 0x100000000 + lo;
}

function murmur16(text: string): number {
  const bytes: number[] = [];
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    bytes.push(code & 0xff, (code >>> 8) & 0xff);
  }
  let h: number = -1 | 0;
  let i2: number = 0;
  const rot = (v: number, n: number): number => ((v << n) | (v >>> (32 - n))) | 0;
  for (; i2 + 4 <= bytes.length; i2 += 4) {
    let k: number = (bytes[i2] | (bytes[i2 + 1] << 8) | (bytes[i2 + 2] << 16) | (bytes[i2 + 3] << 24)) | 0;
    k = Math.imul(k, 0xcc9e2d51) | 0;
    k = rot(k, 15);
    k = Math.imul(k, 0x1b873593) | 0;
    h ^= k;
    h = rot(h, 13);
    h = (Math.imul(h, 5) + 0xe6546b64) | 0;
  }
  if (i2 + 2 <= bytes.length) {
    let k: number = (bytes[i2] | (bytes[i2 + 1] << 8)) | 0;
    k = Math.imul(k, 0xcc9e2d51) | 0;
    k = rot(k, 15);
    k = Math.imul(k, 0x1b873593) | 0;
    h ^= k;
  }
  h ^= bytes.length;
  h ^= h >>> 16;
  h = Math.imul(h, 0x85ebca6b) | 0;
  h ^= h >>> 13;
  h = Math.imul(h, 0xc2b2ae35) | 0;
  h ^= h >>> 16;
  return h >>> 0;
}

// The 64-bit resource key: upper-case word high, lower-case word low.
export function pakHash(path: string): number {
  const hi: number = murmur16(path.toUpperCase());
  const lo: number = murmur16(path.toLowerCase());
  return hi * 0x100000000 + lo;
}

export class RisePak {
  // Index of a PAK: key -> entry. Invalid rows are refused rather than trusted.
  static entries(pakPath: string, bytes: Uint8Array, maxEntries: number): Map<number, PakEntry> {
    const out: Map<number, PakEntry> = new Map<number, PakEntry>();
    if (bytes.length < 16 || u32(bytes, 0) !== PAK_MAGIC) throw new Error('不是 PAK 文件: ' + pakPath);
    const count: number = u32(bytes, 8);
    if (count < 0 || count > maxEntries || 16 + ROW_BYTES * count > bytes.length) {
      throw new Error('PAK 条目数不合理: ' + pakPath);
    }
    for (let i = 0; i < count; i++) {
      const at: number = 16 + ROW_BYTES * i;
      const key: number = u64(bytes, at);
      const e: PakEntry = new PakEntry();
      e.pak = pakPath;
      e.offset = u64(bytes, at + 8);
      e.packed = u64(bytes, at + 16);
      e.size = u64(bytes, at + 24);
      e.flags = u64(bytes, at + 32);
      if (e.size < 0 || e.packed < 0 || e.offset < 0 || e.offset + e.packed > bytes.length) {
        throw new Error('PAK 条目越界: ' + pakPath);
      }
      out.set(key, e);
    }
    return out;
  }

  // Unpacks one entry. `raw` is the whole PAK in memory (the caller caches it).
  static decompress(entry: PakEntry, raw: Uint8Array): Uint8Array {
    if ((entry.flags & 0x00ff0070) !== 0) throw new Error('PAK 条目加密或未知: ' + entry.pak);
    const method: number = entry.flags & 15;
    const start: number = entry.offset;
    if (method === 0) {
      return raw.subarray(start, start + entry.size);
    }
    if (method !== 1) throw new Error('PAK 条目使用 zstd，本版不支持: ' + entry.pak);
    const packed: Uint8Array = raw.subarray(start, start + entry.packed);
    const out: Uint8Array = inflateRaw(packed);
    if (out.length !== entry.size) throw new Error('PAK 解压长度不符: ' + entry.pak);
    return out;
  }
}
