/*
 * RiseSoundBank — ArkTS port of android/java/io/github/iamwilmar/mhriseport/RiseSoundBank.java.
 *
 * A Rise sound bank is a Wwise media-only bank: BKHD (identity/version), DIDX (12-byte
 * rows of id/offset/size) and DATA (the WEM samples). A PC mod ships the whole bank, but
 * only the tracks it actually changed differ — the rest are stock audio that the Switch
 * build already has in its own encoding.
 *
 * convert() therefore rebuilds the Switch bank's DATA from the Switch samples, taking the
 * mod's sample only where the ID isn't a stock track (RiseStockMedia holds the ID+fingerprint
 * list). When a changed track's codec tag differs from the Switch one the file can't be
 * swapped without re-encoding, so that's refused with the tag pair in the message instead
 * of shipping audio the engine would fail to decode.
 *
 * SHA-256 and Base64 are implemented here because the OHOS crypto kit is Promise-based and
 * this runs synchronously on the import path (same reason SaveConvert carries its own AES).
 */
import { RiseStockMedia } from './RiseStockMedia';

const BKHD: number = 0x44484b42;
const DIDX: number = 0x58444944;
const DATA: number = 0x41544144;

function u16(d: Uint8Array, at: number): number {
  return d[at] | (d[at + 1] << 8);
}

function u32(d: Uint8Array, at: number): number {
  return (d[at] | (d[at + 1] << 8) | (d[at + 2] << 16) | (d[at + 3] << 24)) >>> 0;
}

function i32(d: Uint8Array, at: number): number {
  return d[at] | (d[at + 1] << 8) | (d[at + 2] << 16) | (d[at + 3] << 24);
}

function put32(d: Uint8Array, at: number, v: number): void {
  d[at] = v & 0xff;
  d[at + 1] = (v >>> 8) & 0xff;
  d[at + 2] = (v >>> 16) & 0xff;
  d[at + 3] = (v >>> 24) & 0xff;
}

// SHA-256 words are big-endian; the Wwise bank fields above are little-endian. Mixing the
// two up produces a plausible-looking but wrong digest, which is why they are separate.
function be32(d: Uint8Array, at: number): number {
  return ((d[at] << 24) | (d[at + 1] << 16) | (d[at + 2] << 8) | d[at + 3]) >>> 0;
}

function putBe32(d: Uint8Array, at: number, v: number): void {
  d[at] = (v >>> 24) & 0xff;
  d[at + 1] = (v >>> 16) & 0xff;
  d[at + 2] = (v >>> 8) & 0xff;
  d[at + 3] = v & 0xff;
}

// ---- SHA-256 (FIPS 180-4), enough for the stock-media fingerprints ----------------

const K256: number[] = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
];

function rotr(v: number, n: number): number {
  return ((v >>> n) | (v << (32 - n))) >>> 0;
}

export function sha256(data: Uint8Array): Uint8Array {
  const h: number[] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                       0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
  // Padding: 0x80, zeros, then the 64-bit bit length.
  const total: number = ((data.length + 9 + 63) >> 6) << 6;
  const buf: Uint8Array = new Uint8Array(total);
  buf.set(data, 0);
  buf[data.length] = 0x80;
  const bitLen: number = data.length * 8;
  putBe32(buf, total - 8, Math.floor(bitLen / 0x100000000));
  putBe32(buf, total - 4, bitLen >>> 0);

  const w: number[] = new Array<number>(64);
  for (let off = 0; off < total; off += 64) {
    for (let i = 0; i < 16; i++) w[i] = be32(buf, off + i * 4);
    for (let i = 16; i < 64; i++) {
      const s0: number = (rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3)) >>> 0;
      const s1: number = (rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10)) >>> 0;
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }
    let a: number = h[0], b: number = h[1], c: number = h[2], d: number = h[3];
    let e: number = h[4], f: number = h[5], g: number = h[6], hh: number = h[7];
    for (let i = 0; i < 64; i++) {
      const S1: number = (rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)) >>> 0;
      const ch: number = ((e & f) ^ (~e & g)) >>> 0;
      const t1: number = (hh + S1 + ch + K256[i] + w[i]) >>> 0;
      const S0: number = (rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)) >>> 0;
      const maj: number = ((a & b) ^ (a & c) ^ (b & c)) >>> 0;
      const t2: number = (S0 + maj) >>> 0;
      hh = g; g = f; f = e;
      e = (d + t1) >>> 0;
      d = c; c = b; b = a;
      a = (t1 + t2) >>> 0;
    }
    h[0] = (h[0] + a) >>> 0; h[1] = (h[1] + b) >>> 0; h[2] = (h[2] + c) >>> 0; h[3] = (h[3] + d) >>> 0;
    h[4] = (h[4] + e) >>> 0; h[5] = (h[5] + f) >>> 0; h[6] = (h[6] + g) >>> 0; h[7] = (h[7] + hh) >>> 0;
  }
  const out: Uint8Array = new Uint8Array(32);
  for (let i = 0; i < 8; i++) putBe32(out, i * 4, h[i]);
  return out;
}

const B64: string = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

export function base64(data: Uint8Array): string {
  let out: string = '';
  let i: number = 0;
  for (; i + 2 < data.length; i += 3) {
    const n: number = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2];
    out += B64.charAt((n >>> 18) & 63) + B64.charAt((n >>> 12) & 63) +
           B64.charAt((n >>> 6) & 63) + B64.charAt(n & 63);
  }
  const left: number = data.length - i;
  if (left === 1) {
    const n: number = data[i] << 16;
    out += B64.charAt((n >>> 18) & 63) + B64.charAt((n >>> 12) & 63) + '==';
  } else if (left === 2) {
    const n: number = (data[i] << 16) | (data[i + 1] << 8);
    out += B64.charAt((n >>> 18) & 63) + B64.charAt((n >>> 12) & 63) + B64.charAt((n >>> 6) & 63) + '=';
  }
  return out;
}

// ---- bank parsing ----------------------------------------------------------------

class Bank {
  header: Uint8Array = new Uint8Array(0);
  media: Map<number, Uint8Array> = new Map<number, Uint8Array>();
  order: number[] = [];   // insertion order, matching the Java LinkedHashMap

  static parse(bytes: Uint8Array): Bank {
    let at: number = 0;
    const chunk = (tag: number, what: string): Uint8Array => {
      if (at + 8 > bytes.length) throw new Error('Wwise 库结构不支持: 缺 ' + what);
      if (u32(bytes, at) !== tag) throw new Error('需要 media-only 的 BKHD/DIDX/DATA 音库: 缺 ' + what);
      const n: number = i32(bytes, at + 4);
      if (n < 0 || n > bytes.length - at - 8) throw new Error('Wwise 块不完整: ' + what);
      const body: Uint8Array = bytes.subarray(at + 8, at + 8 + n);
      at += 8 + n;
      return body;
    };
    const bank: Bank = new Bank();
    bank.header = chunk(BKHD, 'BKHD');
    const index: Uint8Array = chunk(DIDX, 'DIDX');
    const samples: Uint8Array = chunk(DATA, 'DATA');
    if (at !== bytes.length) throw new Error('Wwise 库尾部有多余数据');
    if (bank.header.length < 16 || index.length % 12 !== 0) throw new Error('Wwise 库结构不支持');
    for (let p = 0; p + 12 <= index.length; p += 12) {
      const id: number = u32(index, p);
      const pos: number = i32(index, p + 4);
      const size: number = i32(index, p + 8);
      if (pos < 0 || size < 22 || size > samples.length - pos) throw new Error('Wwise 媒体条目非法');
      bank.media.set(id, samples.subarray(pos, pos + size));
      bank.order.push(id);
    }
    return bank;
  }
}

function writeChunk(out: number[], tag: number, bytes: Uint8Array): void {
  const head: Uint8Array = new Uint8Array(8);
  put32(head, 0, tag);
  put32(head, 4, bytes.length);
  for (let i = 0; i < head.length; i++) out.push(head[i]);
  for (let i = 0; i < bytes.length; i++) out.push(bytes[i]);
}

export class RiseSoundBank {
  /*
   * Rebuilds one Switch bank with the mod's changed tracks.
   *   pcBytes  the mod's bank (any platform)
   *   nsBytes  the Switch bank for the same resource
   * Returns the converted bank; throws when the two are for different banks or a changed
   * track needs a codec the Switch bank doesn't use.
   */
  static convert(pcBytes: Uint8Array, nsBytes: Uint8Array): Uint8Array {
    const pc: Bank = Bank.parse(pcBytes);
    const ns: Bank = Bank.parse(nsBytes);
    // Same bank, same Wwise version: the first 16 header bytes must agree, and the set of
    // media IDs must be exactly the same (a mod adding tracks needs a Wwise project).
    for (let i = 0; i < 16; i++) {
      if (pc.header[i] !== ns.header[i]) throw new Error('Wwise 音库身份或版本不一致');
    }
    if (pc.media.size !== ns.media.size) throw new Error('Wwise 媒体数量不一致');
    for (const id of ns.order) {
      if (!pc.media.has(id)) throw new Error('Wwise 媒体 ID 不一致: ' + (id >>> 0).toString(16));
    }

    const samples: number[] = [];
    const index: Uint8Array = new Uint8Array(ns.order.length * 12);
    let stockKept: number = 0;
    let replaced: number = 0;
    for (let k = 0; k < ns.order.length; k++) {
      const id: number = ns.order[k];
      const base: Uint8Array = ns.media.get(id) as Uint8Array;
      const mod: Uint8Array = pc.media.get(id) as Uint8Array;
      // ID + a digest of the PC bytes identifies the stock track.
      const digest: string = base64(sha256(mod));
      const stock: boolean = RiseStockMedia.matches(id, digest);
      if (!stock && u16(base, 20) !== u16(mod, 20)) {
        const want: string = u16(base, 20).toString(16).padStart(4, '0');
        const got: string = u16(mod, 20).toString(16).padStart(4, '0');
        throw new Error('WEM ' + (id >>> 0).toString(16) + ' 需要转码 (' + got + ' → ' + want +
          ')，请在 Wwise 中重新编码该音轨');
      }
      const use: Uint8Array = stock ? base : mod;
      if (stock) stockKept++; else replaced++;
      // DIDX offsets are 16-byte aligned, as the format requires.
      while (samples.length % 16 !== 0) samples.push(0);
      const p: number = k * 12;
      put32(index, p, id);
      put32(index, p + 4, samples.length);
      put32(index, p + 8, use.length);
      for (let i = 0; i < use.length; i++) samples.push(use[i]);
    }

    const out: number[] = [];
    writeChunk(out, BKHD, ns.header);
    writeChunk(out, DIDX, index);
    writeChunk(out, DATA, Uint8Array.from(samples));
    return Uint8Array.from(out);
  }
}
