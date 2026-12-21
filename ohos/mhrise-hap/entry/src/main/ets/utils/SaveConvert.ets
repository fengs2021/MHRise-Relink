/*
 * SaveConvert — MH Rise save conversion (Switch <-> Steam), ArkTS port of
 * android/java/io/github/iamwilmar/mhriseport/SaveData.java.
 *
 * Pure functions, no IO: you hand it a Map<name, Uint8Array> of save files and it hands back a new Map.
 * The three public entry points mirror SaveFiles.java's toSwitch/toSteam:
 *   - switchToSteam(files, steamIdHex)
 *   - steamToSwitch(files)
 *   - steamIdFromSave(files)
 *
 * Same file names on both: data001Slot.bin / data002Slot.bin / data003Slot.bin (hunters) and data00-1.bin
 * (options, system data); plus SS1_*.bin (in-game photos). The container is "DSSS" v2 around the game's
 * serialized data, closed by a murmur3(seed ~0) of everything before it. See SaveData.java lines 23-40 and
 * the per-function line notes below.
 *
 * Dependency notes (why not the kits the brief suggested):
 *   - @kit.ArkTS util IS used (TextDecoder for the Goldberg/GSE configs.user.ini text).
 *   - deflate/inflate: @ohos.zlib / @kit.BasicServicesKit zlib is file-based and async, so it cannot live in a
 *     pure synchronous function. A small self-contained raw DEFLATE codec is used instead (puff-style inflate;
 *     stored-block deflate). It is checked against node:zlib in the self test.
 *   - AES/EC/SHA3 for Steam's "Citrus" encryption: cryptoFramework's AES is also async (Promise) and it has no
 *     hook for the game's custom 128 EC curves, so AES-128-CBC, SHA3-256 and the EC ElGamal wrap are implemented
 *     here in plain arithmetic (BigInt). Also checked in the self test.
 */
import { util } from '@kit.ArkTS';

// ---------------------------------------------------------------------------------------------------------------------
// byte helpers
// ---------------------------------------------------------------------------------------------------------------------

function le32(d: Uint8Array, at: number): number {
  return ((d[at] & 0xff) | ((d[at + 1] & 0xff) << 8) | ((d[at + 2] & 0xff) << 16) | ((d[at + 3] & 0xff) << 24)) >>> 0;
}

function le64(d: Uint8Array, at: number): bigint {
  let v: bigint = BigInt(0);
  for (let i = 7; i >= 0; i--) v = (v << BigInt(8)) | BigInt(d[at + i] & 0xff);
  return v;
}

function putLe32(a: Uint8Array, at: number, v: number): void {
  a[at] = v & 0xff;
  a[at + 1] = (v >>> 8) & 0xff;
  a[at + 2] = (v >>> 16) & 0xff;
  a[at + 3] = (v >>> 24) & 0xff;
}

function putLe64(a: Uint8Array, at: number, v: bigint): void {
  const u: bigint = BigInt.asUintN(64, v);
  for (let i = 0; i < 8; i++) a[at + i] = Number((u >> BigInt(8 * i)) & BigInt(0xff));
}

function concat(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

export function bytesToHex(b: Uint8Array): string {
  let s: string = '';
  for (let i = 0; i < b.length; i++) {
    const h = b[i].toString(16);
    s += h.length === 1 ? '0' + h : h;
  }
  return s;
}

function hexToBytes(hex: string): Uint8Array {
  let s: string = hex.trim();
  if (s.startsWith('0x') || s.startsWith('0X')) s = s.substring(2);
  if (s.length % 2 === 1) s = '0' + s;
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(s.substring(i * 2, i * 2 + 2), 16) & 0xff;
  return out;
}

// ---------------------------------------------------------------------------------------------------------------------
// murmur3 (x86_32, seed 0 — the game's own hash of the file). SaveData.java 489-510
// ---------------------------------------------------------------------------------------------------------------------

export function murmur3(d: Uint8Array, len: number): number {
  const c1: number = 0xcc9e2d51;
  const c2: number = 0x1b873593;
  let h: number = 0xffffffff | 0;
  const n: number = (len / 4) | 0;
  for (let i = 0; i < n; i++) {
    let k: number = le32(d, i * 4) | 0;
    k = Math.imul(k, c1);
    k = (k << 15) | (k >>> 17);
    k = Math.imul(k, c2);
    h ^= k;
    const r = (h << 13) | (h >>> 19);
    h = (Math.imul(r, 5) + 0xe6546b64) | 0;
  }
  let k2: number = 0;
  for (let i = len - 1; i >= n * 4; i--) k2 = ((k2 << 8) | (d[i] & 0xff)) | 0;
  if (len % 4 !== 0) {
    k2 = Math.imul((k2 << 15) | (k2 >>> 17), c2);
    h ^= k2;
  }
  h ^= len;
  h ^= h >>> 16;
  h = Math.imul(h, 0x85ebca6b);
  h ^= h >>> 13;
  h = Math.imul(h, 0xc2b2ae35);
  h ^= h >>> 16;
  return h | 0;
}

// ---------------------------------------------------------------------------------------------------------------------
// raw DEFLATE.  Inflate is full (stored + fixed + dynamic Huffman) so real Switch saves read; deflate emits stored
// blocks (always valid, deterministic, byte-identical across a round trip). See SaveData.java 548-621.
// ---------------------------------------------------------------------------------------------------------------------

class BitReader {
  private d: Uint8Array;
  private p: number = 0;
  private buf: number = 0;
  private cnt: number = 0;

  constructor(d: Uint8Array) {
    this.d = d;
  }

  bit(): number {
    if (this.cnt === 0) {
      if (this.p >= this.d.length) throw new Error('inflate: out of input');
      this.buf = this.d[this.p++];
      this.cnt = 8;
    }
    const b: number = this.buf & 1;
    this.buf >>= 1;
    this.cnt--;
    return b;
  }

  bits(n: number): number {
    let v: number = 0;
    for (let i = 0; i < n; i++) v |= this.bit() << i;
    return v >>> 0;
  }

  alignToByte(): void {
    this.cnt = 0;
    this.buf = 0;
  }

  byteAt(): number {
    if (this.p >= this.d.length) throw new Error('inflate: out of input');
    return this.d[this.p++];
  }
}

class Huffman {
  count: Int32Array = new Int32Array(16);
  symbol: Int32Array;

  constructor(n: number) {
    this.symbol = new Int32Array(n);
  }
}

// Build canonical Huffman from code lengths (puff.c construct). throws on over-subscribed.
function huffBuild(h: Huffman, lengths: Int32Array, off: number, n: number): void {
  h.count.fill(0);
  for (let i = 0; i < n; i++) h.count[lengths[off + i]]++;
  let left: number = 1;
  for (let len = 1; len < 16; len++) {
    left = (left << 1) - h.count[len];
    if (left < 0) throw new Error('inflate: over-subscribed code');
  }
  const offs = new Int32Array(16);
  offs[1] = 0;
  for (let len = 1; len < 15; len++) offs[len + 1] = offs[len] + h.count[len];
  for (let i = 0; i < n; i++) {
    const l = lengths[off + i];
    if (l !== 0) h.symbol[offs[l]++] = i;
  }
}

function huffDecode(r: BitReader, h: Huffman): number {
  let code: number = 0;
  let first: number = 0;
  let index: number = 0;
  for (let len = 1; len < 16; len++) {
    code |= r.bit();
    const count = h.count[len];
    if (code - count < first) return h.symbol[index + (code - first)];
    index += count;
    first = (first + count) << 1;
    code <<= 1;
  }
  throw new Error('inflate: bad code');
}

const LENGTH_BASE: number[] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LENGTH_EXTRA: number[] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DIST_BASE: number[] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
const DIST_EXTRA: number[] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];

export function inflateRaw(input: Uint8Array): Uint8Array {
  const r = new BitReader(input);
  let out = new Uint8Array(Math.max(64, input.length * 4));
  let o: number = 0;
  const ensure = (need: number): void => {
    if (o + need <= out.length) return;
    let cap = out.length * 2;
    while (cap < o + need) cap *= 2;
    const bigger = new Uint8Array(cap);
    bigger.set(out.subarray(0, o), 0);
    out = bigger;
  };
  let fixedLit: Huffman | null = null;
  let fixedDist: Huffman | null = null;
  let last: number = 0;
  while (last === 0) {
    last = r.bit();
    const type = r.bits(2);
    if (type === 0) {
      r.alignToByte();
      const len = r.byteAt() | (r.byteAt() << 8);
      const nlen = r.byteAt() | (r.byteAt() << 8);
      if (((len ^ 0xffff) & 0xffff) !== nlen) throw new Error('inflate: stored block length');
      ensure(len);
      for (let i = 0; i < len; i++) out[o++] = r.byteAt();
    } else if (type === 1 || type === 2) {
      let lit: Huffman;
      let dist: Huffman;
      if (type === 1) {
        if (fixedLit === null) {
          const ll = new Int32Array(288);
          for (let i = 0; i < 144; i++) ll[i] = 8;
          for (let i = 144; i < 256; i++) ll[i] = 9;
          for (let i = 256; i < 280; i++) ll[i] = 7;
          for (let i = 280; i < 288; i++) ll[i] = 8;
          fixedLit = new Huffman(288);
          huffBuild(fixedLit, ll, 0, 288);
          const dl = new Int32Array(30);
          for (let i = 0; i < 30; i++) dl[i] = 5;
          fixedDist = new Huffman(30);
          huffBuild(fixedDist, dl, 0, 30);
        }
        lit = fixedLit;
        dist = fixedDist as Huffman;
      } else {
        const hlit = r.bits(5) + 257;
        const hdist = r.bits(5) + 1;
        const hclen = r.bits(4) + 4;
        const order: number[] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];
        const clens = new Int32Array(19);
        for (let i = 0; i < hclen; i++) clens[order[i]] = r.bits(3);
        const ch = new Huffman(19);
        huffBuild(ch, clens, 0, 19);
        const lengths = new Int32Array(hlit + hdist);
        let i = 0;
        while (i < hlit + hdist) {
          const sym = huffDecode(r, ch);
          if (sym < 16) lengths[i++] = sym;
          else if (sym === 16) {
            if (i === 0) throw new Error('inflate: repeat with no prev');
            const prev = lengths[i - 1];
            const rep = 3 + r.bits(2);
            for (let k = 0; k < rep; k++) lengths[i++] = prev;
          } else if (sym === 17) {
            const rep = 3 + r.bits(3);
            for (let k = 0; k < rep; k++) lengths[i++] = 0;
          } else {
            const rep = 11 + r.bits(7);
            for (let k = 0; k < rep; k++) lengths[i++] = 0;
          }
        }
        lit = new Huffman(hlit);
        huffBuild(lit, lengths, 0, hlit);
        dist = new Huffman(hdist);
        huffBuild(dist, lengths, hlit, hdist);
      }
      // decode symbols
      for (;;) {
        const sym = huffDecode(r, lit);
        if (sym < 256) {
          ensure(1);
          out[o++] = sym;
        } else if (sym === 256) {
          break;
        } else {
          const li = sym - 257;
          if (li >= LENGTH_BASE.length) throw new Error('inflate: bad length code');
          const len = LENGTH_BASE[li] + r.bits(LENGTH_EXTRA[li]);
          const ds = huffDecode(r, dist);
          if (ds >= DIST_BASE.length) throw new Error('inflate: bad dist code');
          const d = DIST_BASE[ds] + r.bits(DIST_EXTRA[ds]);
          if (d > o) throw new Error('inflate: distance too far');
          ensure(len);
          for (let k = 0; k < len; k++) {
            out[o] = out[o - d];
            o++;
          }
        }
      }
    } else {
      throw new Error('inflate: bad block type');
    }
  }
  return out.subarray(0, o);
}

export function deflateRawStored(data: Uint8Array): Uint8Array {
  const maxBlock: number = 0xffff;
  const n: number = data.length;
  const blocks: number = Math.max(1, Math.ceil(n / maxBlock));
  const out = new Uint8Array(n + blocks * 5);
  let o: number = 0;
  let i: number = 0;
  for (let b = 0; b < blocks; b++) {
    const len = Math.min(maxBlock, n - i);
    out[o++] = b === blocks - 1 ? 1 : 0; // BFINAL, BTYPE=00
    out[o++] = len & 0xff;
    out[o++] = (len >>> 8) & 0xff;
    const nlen = (~len) & 0xffff;
    out[o++] = nlen & 0xff;
    out[o++] = (nlen >>> 8) & 0xff;
    for (let k = 0; k < len; k++) out[o++] = data[i++];
  }
  return out.subarray(0, o);
}

// ---------------------------------------------------------------------------------------------------------------------
// the data's tree.  SaveData.java 62-335
// ---------------------------------------------------------------------------------------------------------------------

class VNode {}

class Cls extends VNode {
  hash: number = 0;
  fields: Field[] = [];
}

class Arr extends VNode {
  memberType: number = 0;
  memberSize: number = 0;
  kind: number = 0;
  hashes: Int32Array | null = null;
  packed: Uint8Array | null = null;
  count: number = 0;
  itemsCls: Cls[] = [];
  itemsRaw: Uint8Array[] = [];

  size(): number {
    if (this.packed !== null) return this.count;
    return this.kind === 1 ? this.itemsCls.length : this.itemsRaw.length;
  }
}

class Str extends VNode {
  utf16: Uint8Array;
  constructor(b: Uint8Array) {
    super();
    this.utf16 = b;
  }
}

class Val extends VNode {
  data: Uint8Array;
  constructor(b: Uint8Array) {
    super();
    this.data = b;
  }
}

class Field {
  hash: number;
  type: number;
  value: VNode;
  constructor(hash: number, type: number, value: VNode) {
    this.hash = hash;
    this.type = type;
    this.value = value;
  }
}

class Root {
  hash: number;
  cls: Cls;
  constructor(hash: number, cls: Cls) {
    this.hash = hash;
    this.cls = cls;
  }
}

// (pos + a - 1) & ~(a - 1) counted from the file start; even when a isn't a power of two (SaveData.java 121-125)
function align(pos: number, a: number, base: number): number {
  return a > 1 ? (((pos + base + a - 1) & ~(a - 1)) - base) : pos;
}

class Reader {
  private b: Uint8Array;
  private base: number;
  p: number = 0;

  constructor(b: Uint8Array, base: number) {
    this.b = b;
    this.base = base;
  }

  al(a: number): void {
    this.p = align(this.p, a, this.base);
  }

  need(n: number): void {
    if (n < 0 || this.p + n > this.b.length) throw new Error('the data ends early');
  }

  u32(): number {
    this.need(4);
    const v = le32(this.b, this.p);
    this.p += 4;
    return v;
  }

  bytes(n: number): Uint8Array {
    this.need(n);
    const out = this.b.subarray(this.p, this.p + n).slice();
    this.p += n;
    return out;
  }

  cls(): Cls {
    const n = this.u32();
    const c = new Cls();
    c.hash = this.u32();
    if (n < 0 || n > 65536) throw new Error('not a class');
    for (let i = 0; i < n; i++) {
      const h = this.u32();
      const t = this.u32() | 0; // field type is a signed int in the file: -1 = array, 0x11 = class, 0xf = string
      const f = new Field(h, t, this.value(t));
      this.al(4);
      c.fields.push(f);
    }
    return c;
  }

  value(t: number): VNode {
    if (t === -1) {
      this.al(4);
      const a = new Arr();
      a.memberType = this.u32();
      a.memberSize = this.u32();
      const len = this.u32();
      a.kind = this.u32();
      if (len > this.b.length - this.p) throw new Error('an array longer than the file');
      if (a.kind !== 1 && a.memberType !== 0xf) {
        const size = a.memberSize;
        if (len * size > this.b.length - this.p) throw new Error('an array longer than the file');
        a.count = len;
        a.packed = new Uint8Array(len * size);
        for (let i = 0; i < len; i++) {
          this.al(a.memberSize);
          this.need(size);
          a.packed.set(this.b.subarray(this.p, this.p + size), i * size);
          this.p += size;
        }
        this.al(4);
        return a;
      }
      if (a.kind === 1) {
        if (this.p + 4 <= this.b.length && this.u32() === 0xffeeffee) {
          a.hashes = new Int32Array(len);
          for (let i = 0; i < len; i++) a.hashes[i] = this.u32() | 0;
        } else {
          this.p -= 4;
        }
      }
      for (let i = 0; i < len; i++) {
        if (a.kind === 1) {
          a.itemsCls.push(this.cls());
        } else if (a.memberType === 0xf) {
          this.al(4);
          const cnt = this.u32();
          a.itemsRaw.push(this.bytes(2 * cnt));
        } else {
          this.al(a.memberSize);
          a.itemsRaw.push(this.bytes(a.memberSize));
        }
      }
      this.al(4);
      return a;
    }
    if (t === 0x11) return this.cls();
    if (t === 0xf) {
      this.al(4);
      const cnt = this.u32();
      return new Str(this.bytes(2 * cnt));
    }
    if (t === 0) throw new Error('a field of type 0');
    this.al(4);
    const size = this.u32();
    if (size > this.b.length) throw new Error('a value larger than the file');
    this.al(size);
    return new Val(this.bytes(size));
  }
}

class Writer {
  private o: number[] = [];
  private base: number;

  constructor(base: number) {
    this.base = base;
  }

  private size(): number {
    return this.o.length;
  }

  al(a: number): void {
    const q = align(this.size(), a, this.base);
    while (this.o.length < q) this.o.push(0);
  }

  u32(v: number): void {
    this.o.push(v & 0xff, (v >>> 8) & 0xff, (v >>> 16) & 0xff, (v >>> 24) & 0xff);
  }

  raw(b: Uint8Array): void {
    for (let i = 0; i < b.length; i++) this.o.push(b[i]);
  }

  cls(c: Cls): void {
    this.u32(c.fields.length);
    this.u32(c.hash);
    for (let i = 0; i < c.fields.length; i++) {
      const f = c.fields[i];
      this.u32(f.hash);
      this.u32(f.type);
      this.value(f.value);
      this.al(4);
    }
  }

  value(v: VNode): void {
    if (v instanceof Arr) {
      const a = v as Arr;
      this.al(4);
      this.u32(a.memberType);
      this.u32(a.memberSize);
      this.u32(a.size());
      this.u32(a.kind);
      if (a.kind === 1 && a.hashes !== null) {
        this.u32(0xffeeffee);
        for (let i = 0; i < a.itemsCls.length; i++) this.u32(a.itemsCls[i].hash);
      }
      if (a.packed !== null) {
        const packed: Uint8Array = a.packed;
        for (let i = 0; i < a.count; i++) {
          this.al(a.memberSize);
          this.raw(packed.subarray(i * a.memberSize, i * a.memberSize + a.memberSize));
        }
      }
      if (a.kind === 1) {
        for (let i = 0; i < a.itemsCls.length; i++) this.cls(a.itemsCls[i]);
      } else if (a.memberType === 0xf) {
        for (let i = 0; i < a.itemsRaw.length; i++) {
          this.al(4);
          this.u32(a.itemsRaw[i].length / 2);
          this.raw(a.itemsRaw[i]);
        }
      } else {
        for (let i = 0; i < a.itemsRaw.length; i++) {
          this.al(a.memberSize);
          this.raw(a.itemsRaw[i]);
        }
      }
      this.al(4);
    } else if (v instanceof Cls) {
      this.cls(v as Cls);
    } else if (v instanceof Str) {
      const s = v as Str;
      this.al(4);
      this.u32(s.utf16.length / 2);
      this.raw(s.utf16);
    } else {
      const d = (v as Val).data;
      this.al(4);
      this.u32(d.length);
      this.al(d.length);
      this.raw(d);
    }
  }

  toBytes(): Uint8Array {
    return Uint8Array.from(this.o);
  }
}

function parseRoots(body: Uint8Array, base: number): Root[] {
  const r = new Reader(body, base);
  const out: Root[] = [];
  while (r.p + 12 <= body.length) {
    const h = r.u32();
    out.push(new Root(h, r.cls()));
  }
  if (out.length === 0) throw new Error('no data in it');
  return out;
}

function writeRoots(roots: Root[], base: number): Uint8Array {
  const w = new Writer(base);
  for (let i = 0; i < roots.length; i++) {
    w.u32(roots[i].hash);
    w.cls(roots[i].cls);
  }
  return w.toBytes();
}

// ---------------------------------------------------------------------------------------------------------------------
// converting one platform's save into the other's layout.  SaveData.java 337-458
// ---------------------------------------------------------------------------------------------------------------------

const STEAM_ONLY_SLOT: number[] = [0xbb431b76, 0x5a04dbf9];
const STEAM_ONLY_SYSTEM: number[] = [0x649e38ff, 0x5a04dbf9, 0x819571e6];
const REVISION_HASH: number = 0xef10b158;

export class Counts {
  taken: number = 0;
  kept: number = 0;
  dropped: number = 0;
}

function revision(c: Cls): number {
  for (let i = 0; i < c.fields.length; i++) {
    const f = c.fields[i];
    if (f.hash === REVISION_HASH && f.value instanceof Val && (f.value as Val).data.length === 4) {
      return le32((f.value as Val).data, 0);
    }
  }
  return -1;
}

function containsRoot(roots: Root[], hash: number): boolean {
  for (let i = 0; i < roots.length; i++) if (roots[i].hash === hash) return true;
  return false;
}

function fillClass(into: Cls, from: Cls | null, n: Counts): Cls {
  if (from === null || from.hash !== into.hash) return into;
  const map = new Map<number, Field>();
  for (let i = 0; i < from.fields.length; i++) map.set(from.fields[i].hash, from.fields[i]);
  const out = new Cls();
  out.hash = into.hash;
  for (let i = 0; i < into.fields.length; i++) {
    const f = into.fields[i];
    const s = map.get(f.hash);
    if (s !== undefined && s.type === f.type) {
      map.delete(f.hash);
      out.fields.push(new Field(f.hash, f.type, fillValue(f.value, s.value, n)));
    } else {
      n.kept++;
      out.fields.push(f);
    }
  }
  n.dropped += map.size;
  return out;
}

function fillValue(into: VNode, from: VNode, n: Counts): VNode {
  if (into.constructor !== from.constructor) {
    n.kept++;
    return into;
  }
  if (into instanceof Cls) return fillClass(into as Cls, from as Cls, n);
  if (into instanceof Arr) {
    const a = into as Arr;
    const s = from as Arr;
    if (a.memberType !== s.memberType || a.memberSize !== s.memberSize || a.kind !== s.kind) {
      n.kept++;
      return into;
    }
    n.taken++;
    if (a.kind !== 1) return from;
    const out = new Arr();
    out.memberType = a.memberType;
    out.memberSize = a.memberSize;
    out.kind = 1;
    const first: Cls | null = a.itemsCls.length === 0 ? null : a.itemsCls[0];
    for (let i = 0; i < s.itemsCls.length; i++) {
      const e = s.itemsCls[i];
      if (i < a.itemsCls.length) out.itemsCls.push(fillClass(a.itemsCls[i], e, n));
      else out.itemsCls.push(first !== null && first.hash === e.hash ? fillClass(first, e, n) : e);
    }
    for (let i = s.itemsCls.length; i < a.itemsCls.length; i++) {
      out.itemsCls.push(a.itemsCls[i]);
      n.kept++;
    }
    if (a.hashes !== null || s.hashes !== null) out.hashes = new Int32Array(out.itemsCls.length);
    return out;
  }
  if (into instanceof Val && (into as Val).data.length !== (from as Val).data.length) {
    n.kept++;
    return into;
  }
  n.taken++;
  return from;
}

export function fill(template: Root[] | null, source: Root[], name: string, toSwitch: boolean, n: Counts): Root[] {
  if (template === null) {
    const out: Root[] = [];
    const skip: number[] = toSwitch ? (name === SYSTEM ? STEAM_ONLY_SYSTEM : STEAM_ONLY_SLOT) : [];
    for (let i = 0; i < source.length; i++) {
      const r = source[i];
      let drop: boolean = false;
      for (let j = 0; j < skip.length; j++) drop = drop || r.hash === skip[j];
      if (drop) n.dropped++;
      else out.push(r);
    }
    return out;
  }
  const from = new Map<number, Cls>();
  for (let i = 0; i < source.length; i++) if (!from.has(source[i].hash)) from.set(source[i].hash, source[i].cls);
  const out: Root[] = [];
  for (let i = 0; i < template.length; i++) {
    const r = template[i];
    const src = from.get(r.hash);
    if (src !== undefined && revision(src) !== revision(r.cls)) {
      n.kept++;
      out.push(r);
      continue;
    }
    out.push(new Root(r.hash, fillClass(r.cls, src !== undefined ? src : null, n)));
  }
  for (let i = 0; i < source.length; i++) if (!containsRoot(template, source[i].hash)) n.dropped++;
  return out;
}

// ---------------------------------------------------------------------------------------------------------------------
// Steam "Citrus" encryption: AES-128-CBC (+ per-16-byte XOR), EC ElGamal key wrap on the game's 128 curves, SHA3-256.
// SaveData.java 665-965
// ---------------------------------------------------------------------------------------------------------------------

// AES-128 tables, generated once.
const AES_SBOX = new Uint8Array(256);
const AES_INV = new Uint8Array(256);
let aesTablesReady: boolean = false;

function ensureAesTables(): void {
  if (aesTablesReady) return;
  const gmul = (a0: number, b0: number): number => {
    let a = a0 & 0xff;
    let b = b0 & 0xff;
    let p = 0;
    for (let i = 0; i < 8; i++) {
      if (b & 1) p ^= a;
      const hi = a & 0x80;
      a = (a << 1) & 0xff;
      if (hi) a ^= 0x1b;
      b >>= 1;
    }
    return p & 0xff;
  };
  const gpow = (a0: number, e: number): number => {
    let a = a0 & 0xff;
    let r = 1;
    let n = e;
    while (n > 0) {
      if (n & 1) r = gmul(r, a);
      a = gmul(a, a);
      n >>= 1;
    }
    return r;
  };
  for (let i = 0; i < 256; i++) {
    const inv = i === 0 ? 0 : gpow(i, 254);
    let s = inv;
    for (let r = 1; r <= 4; r++) s ^= ((inv << r) | (inv >> (8 - r))) & 0xff;
    s ^= 0x63;
    AES_SBOX[i] = s & 0xff;
    AES_INV[s & 0xff] = i;
  }
  aesTablesReady = true;
}

function aesGmul(a0: number, b0: number): number {
  let a = a0 & 0xff;
  let b = b0 & 0xff;
  let p = 0;
  for (let i = 0; i < 8; i++) {
    if (b & 1) p ^= a;
    const hi = a & 0x80;
    a = (a << 1) & 0xff;
    if (hi) a ^= 0x1b;
    b >>= 1;
  }
  return p & 0xff;
}

function aesExpandKey(key: Uint8Array): Uint8Array {
  ensureAesTables();
  const w = new Uint8Array(176);
  w.set(key.subarray(0, 16), 0);
  const rcon: number[] = [0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36];
  let i = 16;
  let rc = 0;
  while (i < 176) {
    let t0 = w[i - 4];
    let t1 = w[i - 3];
    let t2 = w[i - 2];
    let t3 = w[i - 1];
    if (i % 16 === 0) {
      const tmp = t0;
      t0 = AES_SBOX[t1] ^ rcon[rc++];
      t1 = AES_SBOX[t2];
      t2 = AES_SBOX[t3];
      t3 = AES_SBOX[tmp];
    }
    w[i] = w[i - 16] ^ t0;
    w[i + 1] = w[i - 15] ^ t1;
    w[i + 2] = w[i - 14] ^ t2;
    w[i + 3] = w[i - 13] ^ t3;
    i += 4;
  }
  return w;
}

function aesAddRoundKey(s: Uint8Array, w: Uint8Array, round: number): void {
  const off = round * 16;
  for (let i = 0; i < 16; i++) s[i] ^= w[off + i];
}

function aesSubBytes(s: Uint8Array): void {
  for (let i = 0; i < 16; i++) s[i] = AES_SBOX[s[i]];
}

function aesInvSubBytes(s: Uint8Array): void {
  for (let i = 0; i < 16; i++) s[i] = AES_INV[s[i]];
}

function aesShiftRows(s: Uint8Array): void {
  // state column-major: s[r + 4c]
  const t = s.slice();
  for (let r = 1; r < 4; r++) for (let c = 0; c < 4; c++) s[r + 4 * c] = t[r + 4 * ((c + r) % 4)];
}

function aesInvShiftRows(s: Uint8Array): void {
  const t = s.slice();
  for (let r = 1; r < 4; r++) for (let c = 0; c < 4; c++) s[r + 4 * c] = t[r + 4 * ((c - r + 4) % 4)];
}

function aesMixColumns(s: Uint8Array): void {
  for (let c = 0; c < 4; c++) {
    const a0 = s[4 * c];
    const a1 = s[4 * c + 1];
    const a2 = s[4 * c + 2];
    const a3 = s[4 * c + 3];
    s[4 * c] = aesGmul(a0, 2) ^ aesGmul(a1, 3) ^ a2 ^ a3;
    s[4 * c + 1] = a0 ^ aesGmul(a1, 2) ^ aesGmul(a2, 3) ^ a3;
    s[4 * c + 2] = a0 ^ a1 ^ aesGmul(a2, 2) ^ aesGmul(a3, 3);
    s[4 * c + 3] = aesGmul(a0, 3) ^ a1 ^ a2 ^ aesGmul(a3, 2);
  }
}

function aesInvMixColumns(s: Uint8Array): void {
  for (let c = 0; c < 4; c++) {
    const a0 = s[4 * c];
    const a1 = s[4 * c + 1];
    const a2 = s[4 * c + 2];
    const a3 = s[4 * c + 3];
    s[4 * c] = aesGmul(a0, 14) ^ aesGmul(a1, 11) ^ aesGmul(a2, 13) ^ aesGmul(a3, 9);
    s[4 * c + 1] = aesGmul(a0, 9) ^ aesGmul(a1, 14) ^ aesGmul(a2, 11) ^ aesGmul(a3, 13);
    s[4 * c + 2] = aesGmul(a0, 13) ^ aesGmul(a1, 9) ^ aesGmul(a2, 14) ^ aesGmul(a3, 11);
    s[4 * c + 3] = aesGmul(a0, 11) ^ aesGmul(a1, 13) ^ aesGmul(a2, 9) ^ aesGmul(a3, 14);
  }
}

function aesEncryptBlock(s: Uint8Array, w: Uint8Array): void {
  aesAddRoundKey(s, w, 0);
  for (let r = 1; r <= 9; r++) {
    aesSubBytes(s);
    aesShiftRows(s);
    aesMixColumns(s);
    aesAddRoundKey(s, w, r);
  }
  aesSubBytes(s);
  aesShiftRows(s);
  aesAddRoundKey(s, w, 10);
}

function aesDecryptBlock(s: Uint8Array, w: Uint8Array): void {
  aesAddRoundKey(s, w, 10);
  for (let r = 9; r >= 1; r--) {
    aesInvShiftRows(s);
    aesInvSubBytes(s);
    aesAddRoundKey(s, w, r);
    aesInvMixColumns(s);
  }
  aesInvShiftRows(s);
  aesInvSubBytes(s);
  aesAddRoundKey(s, w, 0);
}

function aesCbc(encrypt: boolean, data: Uint8Array, key: Uint8Array, iv: Uint8Array): Uint8Array {
  const w = aesExpandKey(key);
  const out = new Uint8Array(data.length);
  let prev = iv.slice();
  const blk = new Uint8Array(16);
  for (let at = 0; at + 16 <= data.length; at += 16) {
    if (encrypt) {
      for (let i = 0; i < 16; i++) blk[i] = data[at + i] ^ prev[i];
      aesEncryptBlock(blk, w);
      out.set(blk, at);
      prev = blk.slice();
    } else {
      blk.set(data.subarray(at, at + 16), 0);
      aesDecryptBlock(blk, w);
      for (let i = 0; i < 16; i++) out[at + i] = blk[i] ^ prev[i];
      prev = data.subarray(at, at + 16).slice();
    }
  }
  return out;
}

function xorAfterFirst(d: Uint8Array, k: Uint8Array, iv: Uint8Array): void {
  for (let i = 16; i < d.length; i++) d[i] = (d[i] ^ (k[i & 15] ^ iv[i & 15])) & 0xff;
}

// AES-128-CBC NoPadding with the game's extra XOR; key = 32 bytes (key|iv) at keyAt. SaveData.java 764-784
function citrusAes(encrypt: boolean, buf: Uint8Array, at: number, len: number, key: Uint8Array, keyAt: number): Uint8Array {
  ensureAesTables();
  const k = key.subarray(keyAt, keyAt + 16).slice();
  const iv = key.subarray(keyAt + 16, keyAt + 32).slice();
  const data = buf.subarray(at, at + len).slice();
  if (encrypt) {
    xorAfterFirst(data, k, iv);
    return aesCbc(true, data, k, iv);
  }
  const out = aesCbc(false, data, k, iv);
  xorAfterFirst(out, k, iv);
  return out;
}

// SHA3-256 (FIPS 202).  SaveData.java 913-965
const SHA3_RC: bigint[] = [
  BigInt('0x0000000000000001'), BigInt('0x0000000000008082'), BigInt('0x800000000000808a'), BigInt('0x8000000080008000'),
  BigInt('0x000000000000808b'), BigInt('0x0000000080000001'), BigInt('0x8000000080008081'), BigInt('0x8000000000008009'),
  BigInt('0x000000000000008a'), BigInt('0x0000000000000088'), BigInt('0x0000000080008009'), BigInt('0x000000008000000a'),
  BigInt('0x000000008000808b'), BigInt('0x800000000000008b'), BigInt('0x8000000000008089'), BigInt('0x8000000000008003'),
  BigInt('0x8000000000008002'), BigInt('0x8000000000000080'), BigInt('0x000000000000800a'), BigInt('0x800000008000000a'),
  BigInt('0x8000000080008081'), BigInt('0x8000000000008080'), BigInt('0x0000000080000001'), BigInt('0x8000000080008008')
];
const SHA3_ROT: number[] = [0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43, 25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14];
const MASK64: bigint = (BigInt(1) << BigInt(64)) - BigInt(1);

function rotl64(x: bigint, n: number): bigint {
  if (n === 0) return x & MASK64;
  const b = BigInt(n);
  return ((x << b) | (x >> (BigInt(64) - b))) & MASK64;
}

class Sha3 {
  private s: bigint[] = new Array<bigint>(25).fill(BigInt(0));
  private buf: Uint8Array = new Uint8Array(136);
  private n: number = 0;

  update(b: Uint8Array): void {
    for (let i = 0; i < b.length; i++) {
      this.buf[this.n++] = b[i];
      if (this.n === 136) this.absorb();
    }
  }

  private absorb(): void {
    for (let i = 0; i < 17; i++) this.s[i] ^= le64(this.buf, i * 8);
    this.permute();
    this.n = 0;
  }

  digest(): Uint8Array {
    for (let i = this.n; i < 136; i++) this.buf[i] = 0;
    this.buf[this.n] ^= 0x06;
    this.buf[135] ^= 0x80;
    this.absorb();
    const out = new Uint8Array(32);
    for (let i = 0; i < 4; i++) putLe64(out, i * 8, this.s[i]);
    return out;
  }

  private permute(): void {
    const c = new Array<bigint>(5);
    const b = new Array<bigint>(25).fill(BigInt(0));
    for (let round = 0; round < 24; round++) {
      for (let x = 0; x < 5; x++) c[x] = this.s[x] ^ this.s[x + 5] ^ this.s[x + 10] ^ this.s[x + 15] ^ this.s[x + 20];
      for (let x = 0; x < 5; x++) {
        const d = c[(x + 4) % 5] ^ rotl64(c[(x + 1) % 5], 1);
        for (let y = 0; y < 25; y += 5) this.s[y + x] ^= d;
      }
      for (let x = 0; x < 5; x++) for (let y = 0; y < 5; y++) {
        b[y + 5 * ((2 * x + 3 * y) % 5)] = rotl64(this.s[x + 5 * y], SHA3_ROT[x + 5 * y]);
      }
      for (let y = 0; y < 25; y += 5) for (let x = 0; x < 5; x++) {
        this.s[y + x] = b[y + x] ^ (~b[y + ((x + 1) % 5)] & b[y + ((x + 2) % 5)]);
        this.s[y + x] &= MASK64;
      }
      this.s[0] ^= SHA3_RC[round];
    }
  }
}

// EC helpers over BigInt
function mod(a: bigint, p: bigint): bigint {
  const r = a % p;
  return r < BigInt(0) ? r + p : r;
}

function modPow(base: bigint, exp: bigint, p: bigint): bigint {
  let r = BigInt(1);
  let b = mod(base, p);
  let e = exp;
  while (e > BigInt(0)) {
    if (e & BigInt(1)) r = mod(r * b, p);
    b = mod(b * b, p);
    e >>= BigInt(1);
  }
  return r;
}

function modInv(a: bigint, p: bigint): bigint {
  return modPow(a, p - BigInt(2), p);
}

// point = [x, y] or null (infinity)
function ecAdd(P: bigint[] | null, Q: bigint[] | null, a: bigint, p: bigint): bigint[] | null {
  if (P === null) return Q;
  if (Q === null) return P;
  const pP = P as bigint[];
  const qQ = Q as bigint[];
  let l: bigint;
  if (pP[0] === qQ[0]) {
    if (pP[1] !== qQ[1] || pP[1] === BigInt(0)) return null;
    const num = mod(BigInt(3) * pP[0] * pP[0] + a, p);
    l = mod(num * modInv(mod(BigInt(2) * pP[1], p), p), p);
  } else {
    const num = mod(qQ[1] - pP[1], p);
    l = mod(num * modInv(mod(qQ[0] - pP[0], p), p), p);
  }
  const x = mod(l * l - pP[0] - qQ[0], p);
  const y = mod(l * (pP[0] - x) - pP[1], p);
  return [x, y];
}

function ecMul(k: bigint, P: bigint[], a: bigint, p: bigint): bigint[] | null {
  let r: bigint[] | null = null;
  const bits = k.toString(2).length;
  for (let i = bits - 1; i >= 0; i--) {
    r = ecAdd(r, r, a, p);
    if (((k >> BigInt(i)) & BigInt(1)) === BigInt(1)) r = ecAdd(r, P, a, p);
  }
  return r;
}

function ecSqrt(n0: bigint, p: bigint): bigint | null {
  const n = mod(n0, p);
  if (n === BigInt(0)) return n;
  const one = BigInt(1);
  const pm1 = p - one;
  if (modPow(n, pm1 >> BigInt(1), p) !== one) return null;
  if ((p & BigInt(3)) === BigInt(3)) return modPow(n, (p + one) >> BigInt(2), p);
  let q = pm1;
  let s = 0;
  while ((q & BigInt(1)) === BigInt(0)) {
    q >>= BigInt(1);
    s++;
  }
  let z = BigInt(2);
  while (modPow(z, pm1 >> BigInt(1), p) === one) z = z + one;
  let c = modPow(z, q, p);
  let r = modPow(n, (q + one) >> BigInt(1), p);
  let t = modPow(n, q, p);
  let m = s;
  while (t !== one) {
    let i = 0;
    let t2 = t;
    while (t2 !== one) {
      t2 = mod(t2 * t2, p);
      i++;
    }
    const bb = modPow(c, one << BigInt(m - i - 1), p);
    r = mod(r * bb, p);
    c = mod(bb * bb, p);
    t = mod(t * c, p);
    m = i;
  }
  return r;
}

// x = value*100 + j for the first j on the curve.  SaveData.java 873-882
function ecPoint(x100: bigint, a: bigint, b: bigint, p: bigint): bigint[] {
  for (let j = 0; j < 100; j++) {
    const x = x100 + BigInt(j);
    const rhs = mod(x * x * x + a * x + b, p);
    const y = ecSqrt(rhs, p);
    if (y !== null) return [x, y];
  }
  throw new Error('no point for a key');
}

function readLeBig(b: Uint8Array, at: number, n: number): bigint {
  let v = BigInt(0);
  for (let i = n - 1; i >= 0; i--) v = (v << BigInt(8)) | BigInt(b[at + i] & 0xff);
  return v;
}

function putLeBig(b: Uint8Array, at: number, v: bigint): void {
  const u = BigInt.asUintN(256, v);
  for (let i = 0; i < 32; i++) b[at + i] = Number((u >> BigInt(8 * i)) & BigInt(0xff));
}

// A small xorshift PRNG (seeded per call) — replace with a CSPRNG on the device if you care about the ephemeral key.
class Rng {
  private s: number;
  constructor(seed: number) {
    this.s = (seed ^ 0x9e3779b9) >>> 0;
    if (this.s === 0) this.s = 0x1234567;
  }
  nextU32(): number {
    let x = this.s;
    x ^= (x << 13) >>> 0;
    x >>>= 0;
    x ^= x >>> 17;
    x ^= (x << 5) >>> 0;
    x >>>= 0;
    this.s = x >>> 0;
    return this.s;
  }
  bytes(n: number): Uint8Array {
    const out = new Uint8Array(n);
    for (let i = 0; i < n; i++) out[i] = this.nextU32() & 0xff;
    return out;
  }
  bits64NonZero(): bigint {
    while (true) {
      let v = BigInt(0);
      for (let i = 0; i < 8; i++) v = (v << BigInt(8)) | BigInt(this.nextU32() & 0xff);
      if (v !== BigInt(0)) return v;
    }
  }
}

// what Citrus.decrypt hands back (ArkTS: no ad-hoc object literals, so a small class)
export class DecryptedResult {
  body: Uint8Array;
  curve: number;
  constructor(body: Uint8Array, curve: number) {
    this.body = body;
    this.curve = curve;
  }
}

export class Citrus {
  static readonly KEYS: number = 0x200;  static readonly DATA: number = 0x40000;
  static readonly BLOCK: number = 0x20 + 0x200 + 0x40000 + 0x20;
  static readonly TRAILER: number = 0x1000;

  private curves: bigint[][];

  constructor(table: Uint8Array) {
    if (table.length !== 128 * 5 * 32) throw new Error('the curve table is damaged');
    this.curves = new Array<bigint[]>(128);
    for (let i = 0; i < 128; i++) {
      const c = new Array<bigint>(5);
      for (let j = 0; j < 5; j++) c[j] = readLeBig(table, (i * 5 + j) * 32, 32);
      this.curves[i] = c;
    }
  }

  private static privateKey(steamId: bigint): bigint {
    return BigInt.asUintN(64, ~BigInt.asUintN(64, steamId));
  }

  // one 64-bit half from its 128 bytes; null if not a point.  SaveData.java 742-752
  private half(k: Uint8Array, at: number, d: bigint, c: bigint[]): bigint | null {
    const p = c[0];
    const a = c[1];
    const c1x = readLeBig(k, at, 32);
    const c1y = readLeBig(k, at + 32, 32);
    const c2x = readLeBig(k, at + 64, 32);
    const c2y = readLeBig(k, at + 96, 32);
    if (c1x >= p || c2x >= p) return null;
    const s = ecMul(d, [c1x, c1y], a, p);
    if (s === null) return null;
    const m = ecAdd([c2x, c2y], [s[0], mod(-s[1], p)], a, p);
    if (m === null) return null;
    return m[0] / BigInt(100);
  }

  private realKeys(keys: Uint8Array, d: bigint, c: bigint[]): Uint8Array | null {
    const out = new Uint8Array(32);
    for (let i = 0; i < 4; i++) {
      const v = this.half(keys, i * 128, d, c);
      if (v === null) return null;
      putLe64(out, i * 8, v);
    }
    return out;
  }

  // null: no curve (of those tried) opens it with this ID.  SaveData.java 787-829
  decrypt(file: Uint8Array, steamId: bigint, curveHint: number): DecryptedResult | null {
    const KEYS = Citrus.KEYS;
    const DATA = Citrus.DATA;
    const BLOCK = Citrus.BLOCK;
    const TRAILER = Citrus.TRAILER;
    const end = file.length - 4;
    if (end < 0x10 + BLOCK + TRAILER + 8) throw new Error('the encrypted file is too short');
    const size = Number(le64(file, end - 8));
    const blocks = Math.floor((end - 0x10 - TRAILER - 8) / BLOCK);
    if (size < 0 || size > blocks * DATA) throw new Error("the encrypted file's size is wrong");
    const d = Citrus.privateKey(steamId);
    const keys = citrusAes(false, file, 0x10 + 0x20, KEYS, file, 0x10);
    let curve = -1;
    let first: Uint8Array | null = null;
    for (let n = -1; n < 128 && curve < 0; n++) {
      const i = n < 0 ? curveHint : n;
      if (i < 0 || i >= 128 || (n >= 0 && i === curveHint)) continue;
      const real = this.realKeys(keys, d, this.curves[i]);
      if (real === null) continue;
      const t = citrusAes(false, file, 0x10 + 0x20 + KEYS, DATA, real, 0);
      let zeros = 0;
      for (let k = 0; k < t.length; k++) if (t[k] === 0) zeros++;
      if (zeros > DATA / 2) {
        curve = i;
        first = t;
      }
    }
    if (curve < 0 || first === null) return null;
    const body = new Uint8Array(size);
    let got = 0;
    for (let i = 0; i < blocks && got < size; i++) {
      const at = 0x10 + i * BLOCK;
      let t: Uint8Array = first;
      if (i > 0) {
        const real = this.realKeys(citrusAes(false, file, at + 0x20, KEYS, file, at), d, this.curves[curve]);
        if (real === null) throw new Error('block ' + i + " doesn't open");
        t = citrusAes(false, file, at + 0x20 + KEYS, DATA, real, 0);
      }
      const n = Math.min(DATA, size - got);
      body.set(t.subarray(0, n), got);
      got += n;
    }
    return new DecryptedResult(body, curve);
  }

  // SaveData.java 831-869
  encrypt(body: Uint8Array, steamId: bigint, curve: number, seed: number): Uint8Array {
    const KEYS = Citrus.KEYS;
    const DATA = Citrus.DATA;
    const BLOCK = Citrus.BLOCK;
    const TRAILER = Citrus.TRAILER;
    const c = this.curves[curve];
    const p = c[0];
    const a = c[1];
    const b = c[2];
    const g: bigint[] = [c[3], c[4]];
    const pub = ecMul(Citrus.privateKey(steamId), g, a, p);
    if (pub === null) throw new Error('a key did not encrypt');
    const blocks = Math.max(1, Math.ceil(body.length / DATA));
    const out = new Uint8Array(blocks * BLOCK + TRAILER + 8);
    const rng = new Rng(seed);
    for (let i = 0; i < blocks; i++) {
      const at = i * BLOCK;
      const outer = rng.bytes(32);
      const real = rng.bytes(32);
      const keys = new Uint8Array(KEYS);
      for (let h = 0; h < 4; h++) {
        const val = le64(real, h * 8) & MASK64;
        const m = ecPoint(val * BigInt(100), a, b, p);
        let k = rng.bits64NonZero();
        const c1 = ecMul(k, g, a, p);
        const c2 = ecAdd(m, ecMul(k, pub, a, p), a, p);
        if (c1 === null || c2 === null) throw new Error('a key did not encrypt');
        putLeBig(keys, h * 128, c1[0]);
        putLeBig(keys, h * 128 + 32, c1[1]);
        putLeBig(keys, h * 128 + 64, c2[0]);
        putLeBig(keys, h * 128 + 96, c2[1]);
      }
      const plain = new Uint8Array(DATA);
      plain.set(body.subarray(i * DATA, Math.min((i + 1) * DATA, body.length)), 0);
      out.set(outer, at);
      out.set(citrusAes(true, keys, 0, KEYS, outer, 0), at + 0x20);
      out.set(citrusAes(true, plain, 0, DATA, real, 0), at + 0x20 + KEYS);
      const sha = new Sha3();
      sha.update(outer);
      sha.update(keys);
      sha.update(plain.subarray(0, DATA - 0x20));
      out.set(sha.digest(), at + 0x20 + KEYS + DATA);
    }
    putLe64(out, blocks * BLOCK + TRAILER, BigInt(body.length));
    return out;
  }
}

// ---------------------------------------------------------------------------------------------------------------------
// the DSSS container.  SaveData.java 460-663
// ---------------------------------------------------------------------------------------------------------------------

export const SLOT: string = 'data001Slot.bin';
export const SYSTEM: string = 'data00-1.bin';
export const SLOTS: string[] = [SLOT, 'data002Slot.bin', 'data003Slot.bin'];
const FLAG_HAS_ID: number = 0x2;
const FLAG_CITRUS: number = 0x4;
const FLAG_DEFLATE: number = 0x8;
const SWITCH_BASE: number = 12;
const STEAM_BASE: number = 16;
const STEAM_SS1_BASE: number = 24;

export function isSlot(name: string): boolean {
  for (let i = 0; i < SLOTS.length; i++) if (SLOTS[i] === name) return true;
  return false;
}

function isSs1(name: string): boolean {
  return name.startsWith('SS1_');
}

// murmur3 over the (zero-padded) head+rest, appended as the last u32.  SaveData.java 524-530
function withHash(head: Uint8Array, rest: Uint8Array): Uint8Array {
  const total = ((head.length + rest.length + 3) & ~3) >>> 0;
  const out = new Uint8Array(total + 4);
  out.set(head, 0);
  out.set(rest, head.length);
  putLe32(out, total, murmur3(out, total));
  return out;
}

export class Opened {
  name: string = '';
  flags: number = 0;
  steam: boolean = false;
  base: number = 0;
  body: Uint8Array = new Uint8Array(0);
  roots: Root[] = [];
  curve: number = -1;
  steamId: bigint = BigInt(0);
  foreign: boolean = false;
}

// Read a save file.  citrus may be null (only needed for flags 4).  SaveData.java 532-603
export function open(name: string, d: Uint8Array, steamIds: bigint[], citrus: Citrus | null, curveHint: number): Opened {
  if (d.length < 20 || d[0] !== 0x44 || d[1] !== 0x53 || d[2] !== 0x53 || d[3] !== 0x53 || le32(d, 4) !== 2) {
    throw new Error(name + " isn't an MH Rise save");
  }
  const o = new Opened();
  o.name = name;
  o.flags = le32(d, 8);
  const end = d.length - 4;
  if (o.flags === 0) {
    o.body = d.subarray(12, end).slice();
  } else if (o.flags === FLAG_HAS_ID) {
    o.body = d.subarray(0x18, end).slice();
    o.steam = true;
  } else if (o.flags === FLAG_DEFLATE) {
    const csize = le32(d, 0x1c);
    const size = Number(le64(d, 0x20));
    if (0x28 + csize > end || size > (1 << 28)) throw new Error(name + ': its sizes are wrong');
    o.body = inflateRaw(d.subarray(0x28, 0x28 + csize));
    if (o.body.length !== size) throw new Error(name + ' is cut short');
  } else if (o.flags === FLAG_CITRUS) {
    if (citrus === null) throw new Error(name + ' is encrypted');
    let got: DecryptedResult | null = null;
    for (let i = 0; i < steamIds.length; i++) {
      got = citrus.decrypt(d, steamIds[i], curveHint);
      o.steamId = steamIds[i];
      if (got !== null) break;
    }
    if (got === null) throw new Error(steamIds.length === 0 ? "it's encrypted with a Steam ID" : "that Steam ID doesn't open it");
    o.body = got.body;
    o.curve = got.curve;
    o.steam = true;
  } else {
    throw new Error(name + ': a kind of save this does not know (flags ' + o.flags + ')');
  }
  const bases: number[] = o.flags === FLAG_HAS_ID ? [STEAM_SS1_BASE] : o.flags === FLAG_CITRUS ? [STEAM_BASE] : [SWITCH_BASE, STEAM_BASE];
  let lastErr = '';
  for (let i = 0; i < bases.length; i++) {
    try {
      o.roots = parseRoots(o.body, bases[i]);
      o.base = bases[i];
      if (bases[i] !== SWITCH_BASE || containsRoot(o.roots, STEAM_ONLY_SLOT[1])) o.steam = true;
      o.foreign = !o.steam && o.flags === 0 && (isSlot(name) || name === SYSTEM);
      return o;
    } catch (e) {
      lastErr = (e as Error).message;
    }
  }
  throw new Error(name + ': ' + lastErr);
}

// The Switch's file: deflated, except the SS1_* ones.  SaveData.java 605-621
export function switchFile(name: string, body: Uint8Array): Uint8Array {
  if (name.startsWith('SS1_')) return plainFile(body);
  const stream = deflateRawStored(body);
  const h = new Uint8Array(0x28);
  h[0] = 0x44;
  h[1] = 0x53;
  h[2] = 0x53;
  h[3] = 0x53;
  putLe32(h, 4, 2);
  putLe32(h, 8, FLAG_DEFLATE);
  h.set(body.subarray(0, 4), 0x0c);
  putLe64(h, 0x10, BigInt(stream.length + 0x10));
  putLe32(h, 0x18, 1);
  putLe32(h, 0x1c, stream.length);
  putLe64(h, 0x20, BigInt(body.length));
  return withHash(h, stream);
}

export function plainFile(body: Uint8Array): Uint8Array {
  const h = new Uint8Array(12);
  h[0] = 0x44;
  h[1] = 0x53;
  h[2] = 0x53;
  h[3] = 0x53;
  putLe32(h, 4, 2);
  putLe32(h, 8, 0);
  return withHash(h, body);
}

// Steam's SS1_* file: the account number (low half of the Steam ID) as u64 at 0x10.  SaveData.java 629-635
export function steamSs1File(body: Uint8Array, steamId: bigint): Uint8Array {
  const h = new Uint8Array(0x18);
  h[0] = 0x44;
  h[1] = 0x53;
  h[2] = 0x53;
  h[3] = 0x53;
  putLe32(h, 4, 2);
  putLe32(h, 8, FLAG_HAS_ID);
  putLe32(h, 0x0c, 0);
  putLe64(h, 0x10, steamId & BigInt('0xffffffff'));
  return withHash(h, body);
}

// Steam's file, encrypted.  SaveData.java 639-648
export function steamFile(body: Uint8Array, steamId: bigint, citrus: Citrus, curve: number, seed: number): Uint8Array {
  const h = new Uint8Array(16);
  h[0] = 0x44;
  h[1] = 0x53;
  h[2] = 0x53;
  h[3] = 0x53;
  putLe32(h, 4, 2);
  putLe32(h, 8, FLAG_CITRUS);
  putLe32(h, 0x0c, 0);
  const enc = citrus.encrypt(body, steamId, curve, seed);
  const out = withHash(h, enc);
  const back = citrus.decrypt(out, steamId, curve);
  if (back === null || !bytesEqual(back.body, body)) throw new Error("the encrypted file doesn't read back");
  return out;
}

export function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

// A Steam ID as people write it.  0 if it isn't one.  SaveData.java 650-663
export function parseSteamId(s: string): bigint {
  if (s === null || s === undefined) return BigInt(0);
  let t = s.trim();
  if (t.startsWith('[U:1:') && t.endsWith(']')) t = t.substring(5, t.length - 1);
  const base = BigInt('0x0110000100000000');
  let v: bigint;
  if ((t.startsWith('0x') || t.startsWith('0X')) && /^0x[0-9a-fA-F]+$/.test(t)) {
    v = BigInt(t);
  } else if (/^[0-9]+$/.test(t)) {
    v = BigInt(t);
  } else if (/^[0-9a-fA-F]{16}$/.test(t)) {
    v = BigInt('0x' + t);
  } else {
    return BigInt(0);
  }
  if (v > BigInt(0) && v < (BigInt(1) << BigInt(32))) return base | v;
  if ((v >> BigInt(32)) === BigInt('0x01100001')) return v;
  return BigInt(0);
}

// ---------------------------------------------------------------------------------------------------------------------
// the public API
// ---------------------------------------------------------------------------------------------------------------------

function baseName(p: string): string {
  const i = Math.max(p.lastIndexOf('/'), p.lastIndexOf('\\'));
  return i >= 0 ? p.substring(i + 1) : p;
}

const USERDATA_RE = /userdata\/(\d{1,10})\/1446780\//i;
const GSE_ID_RE = /^\s*account_steamid\s*=\s*(\d+)/m;

export class SaveConvert {
  // optional: a curve table + a curve let switchToSteam actually encrypt for a Steam account.
  private static citrus: Citrus | null = null;
  private static curve: number = -1;
  private static cryptoSeed: number = 0x2545f491;

  static initCitrus(curveTable: Uint8Array): void {
    SaveConvert.citrus = new Citrus(curveTable);
  }

  // Which curve the account's key is on (only known from a file it already encrypted). -1 = unknown → plain output.
  static setSteamCurve(curve: number): void {
    SaveConvert.curve = curve >= 0 && curve < 128 ? curve : -1;
  }

  // SaveFiles.java Incoming.offer: what account a save set gives away.
  static steamIdFromSave(files: Map<string, Uint8Array>): string {
    const keys = Array.from(files.keys());
    for (let i = 0; i < keys.length; i++) {
      const p = keys[i].replace(/\\/g, '/');
      const data = files.get(keys[i]) as Uint8Array;
      const m = USERDATA_RE.exec(p);
      if (m !== null) {
        const id = parseSteamId(m[1]);
        if (id !== BigInt(0)) return bytesToHex(u64ToBytes(id));
      }
      const name = baseName(p);
      if (name.startsWith('SS1_') && data.length > 0x18 && le32(data, 8) === FLAG_HAS_ID) {
        const id = parseSteamId(le64(data, 0x10).toString());
        if (id !== BigInt(0)) return bytesToHex(u64ToBytes(id));
      }
      if (name.toLowerCase() === 'configs.user.ini') {
        const text = util.TextDecoder.create('utf-8').decodeToString(data);
        const g = GSE_ID_RE.exec(text);
        if (g !== null) {
          const id = parseSteamId(g[1]);
          if (id !== BigInt(0)) return bytesToHex(u64ToBytes(id));
        }
      }
    }
    return '';
  }

  // Switch's save → Steam's.  Without a known curve the main files come out plain (what SaveFiles does); SS1 photos
  // carry the account number when an id is given.  files are keyed by file name (basename).
  static switchToSteam(files: Map<string, Uint8Array>, steamIdHex: string): Map<string, Uint8Array> {
    const id = parseSteamId(steamIdHex);
    const out = new Map<string, Uint8Array>();
    const keys = Array.from(files.keys());
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      const name = baseName(key);
      const data = files.get(key) as Uint8Array;
      const o = open(name, data, [], null, -1);
      if (isSs1(name)) {
        if (id !== BigInt(0)) out.set(name, steamSs1File(writeRoots(o.roots, STEAM_SS1_BASE), id));
        else out.set(name, plainFile(writeRoots(o.roots, SWITCH_BASE)));
        continue;
      }
      const roots = fill(null, o.roots, name, false, new Counts());
      if (id !== BigInt(0) && SaveConvert.curve >= 0 && SaveConvert.citrus !== null) {
        out.set(name, steamFile(writeRoots(roots, STEAM_BASE), id, SaveConvert.citrus, SaveConvert.curve, SaveConvert.cryptoSeed++));
      } else {
        out.set(name, plainFile(writeRoots(roots, SWITCH_BASE)));
      }
    }
    return out;
  }

  // Steam's save → Switch's.  Fills into the (absent here) Switch layout, then re-deflates.  Encrypted (flags 4)
  // saves are decrypted with the ids the set gives away and whichever curve opens them (needs initCitrus).
  static steamToSwitch(files: Map<string, Uint8Array>): Map<string, Uint8Array> {
    const out = new Map<string, Uint8Array>();
    const ids = discoverIds(files);
    const keys = Array.from(files.keys());
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      const name = baseName(key);
      const data = files.get(key) as Uint8Array;
      const o = open(name, data, ids, SaveConvert.citrus, -1);
      const roots = fill(null, o.roots, name, true, new Counts());
      out.set(name, switchFile(name, writeRoots(roots, SWITCH_BASE)));
    }
    return out;
  }
}

function u64ToBytes(v: bigint): Uint8Array {
  const b = new Uint8Array(8);
  putLe64(b, 0, v);
  return b;
}

// ids a Steam save set gives away (SS1 files first, then a Goldberg/GSE ini).
function discoverIds(files: Map<string, Uint8Array>): bigint[] {
  const ids: bigint[] = [];
  const push = (id: bigint): void => {
    if (id !== BigInt(0) && !ids.some((x) => x === id)) ids.push(id);
  };
  const keys = Array.from(files.keys());
  for (let i = 0; i < keys.length; i++) {
    const p = keys[i].replace(/\\/g, '/');
    const data = files.get(keys[i]) as Uint8Array;
    const m = USERDATA_RE.exec(p);
    if (m !== null) push(parseSteamId(m[1]));
    const name = baseName(p);
    if (name.startsWith('SS1_') && data.length > 0x18 && le32(data, 8) === FLAG_HAS_ID) push(parseSteamId(le64(data, 0x10).toString()));
    if (name.toLowerCase() === 'configs.user.ini') {
      const g = GSE_ID_RE.exec(util.TextDecoder.create('utf-8').decodeToString(data));
      if (g !== null) push(parseSteamId(g[1]));
    }
  }
  return ids;
}

// ---------------------------------------------------------------------------------------------------------------------
// self test
// ---------------------------------------------------------------------------------------------------------------------

function oneFile(name: string, data: Uint8Array): Map<string, Uint8Array> {
  const m = new Map<string, Uint8Array>();
  m.set(name, data);
  return m;
}

function makeSampleBody(base: number): Uint8Array {
  // A tiny save: one root class with an array-of-class field, a string field and a fixed-value array field.
  const root = new Root(0x11223344, new Cls());
  root.cls.hash = 0x11223344;
  const arr = new Arr();
  arr.memberType = 0x11;
  arr.memberSize = 0;
  arr.kind = 1;
  for (let i = 0; i < 3; i++) {
    const e = new Cls();
    e.hash = 0x2000 + i;
    const v = new Val(new Uint8Array([i, i + 1, i + 2, i + 3]));
    e.fields.push(new Field(0x10, 0x8, v));
    arr.itemsCls.push(e);
  }
  root.cls.fields.push(new Field(0x20, -1, arr));
  const s = new Str(new Uint8Array([0x41, 0x00, 0x42, 0x00])); // "AB" in UTF-16LE
  root.cls.fields.push(new Field(0x30, 0xf, s));
  const pack = new Arr();
  pack.memberType = 0x5;
  pack.memberSize = 2;
  pack.kind = 0;
  pack.count = 3;
  pack.packed = new Uint8Array([1, 0, 2, 0, 3, 0]);
  root.cls.fields.push(new Field(0x40, -1, pack));
  return writeRoots([root], base);
}

export function selfTest(): boolean {
  const fail = (m: string): never => {
    throw new Error('[SaveConvert selfTest] ' + m);
  };
  // murmur3 known vectors (x86_32, seed ~0 = 0xffffffff, which is what the game's files carry)
  if ((murmur3(new Uint8Array(0), 0) >>> 0) !== 0x81f16f39) fail('murmur3 empty');
  if ((murmur3(new Uint8Array([0x68, 0x65, 0x6c, 0x6c, 0x6f]), 5) >>> 0) !== 0x8fc2eb0a) fail('murmur3 hello');

  // deflate/inflate round trip
  const payload = new Uint8Array(1000);
  for (let i = 0; i < payload.length; i++) payload[i] = (i * 37) & 0xff;
  if (!bytesEqual(inflateRaw(deflateRawStored(payload)), payload)) fail('deflate/inflate');

  // the conversion round trip: Switch -> Steam -> Switch, byte for byte
  const body = makeSampleBody(SWITCH_BASE);
  const switchSave = switchFile(SLOT, body);
  const toSteam = SaveConvert.switchToSteam(oneFile(SLOT, switchSave), '76561197960287930');
  const steamSave = toSteam.get(SLOT) as Uint8Array;
  if (le32(steamSave, 0) !== 0x53535344) fail('steam file not DSSS'); // "DSSS" LE
  const back = SaveConvert.steamToSwitch(oneFile(SLOT, steamSave));
  const backSave = back.get(SLOT) as Uint8Array;
  if (!bytesEqual(backSave, switchSave)) fail('Switch->Steam->Switch not byte-identical');

  // the SS1 path carries the account number
  const ss1Switch = switchFile('SS1_001.bin', makeSampleBody(SWITCH_BASE));
  const ss1Steam = SaveConvert.switchToSteam(oneFile('SS1_001.bin', ss1Switch), '76561197960287930').get('SS1_001.bin') as Uint8Array;
  if (le32(ss1Steam, 8) !== FLAG_HAS_ID) fail('SS1 not flags 2');
  if ((le64(ss1Steam, 0x10) & BigInt('0xffffffff')) !== (BigInt('76561197960287930') & BigInt('0xffffffff'))) fail('SS1 id');

  return true;
}

// self test for the encrypted path; needs the curve table (assets/citrus_curves.bin).  Encrypt then decrypt.
export function selfTestCitrus(curveTable: Uint8Array): boolean {
  const c = new Citrus(curveTable);
  const body = makeSampleBody(STEAM_BASE);
  const id = BigInt('76561197960287930');
  for (let curve = 0; curve < 3; curve++) {
    // steamFile encrypts and reads its own output back, throwing if it doesn't match
    const file = steamFile(body, id, c, curve, 0x1234 + curve);
    const dec = c.decrypt(file, id, curve);
    if (dec === null || !bytesEqual(dec.body, body) || dec.curve !== curve) {
      throw new Error('[SaveConvert selfTestCitrus] curve ' + curve + ' round trip failed');
    }
    // a wrong id must not open it
    const wrong = c.decrypt(file, BigInt('76561198000000000'), curve);
    if (wrong !== null && bytesEqual(wrong.body, body)) throw new Error('[SaveConvert selfTestCitrus] wrong id opened curve ' + curve);
  }
  return true;
}
