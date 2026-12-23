/*
 * RiseMotionFsm — ArkTS port of android/java/io/github/iamwilmar/mhriseport/RiseMotionFsm.java.
 *
 * A PC motion graph (.motfsm2.<ver>, MOTFSM2.43) carries action IDs and a player flag
 * whose numbering changed between the PC and Switch builds. The file itself is a tree of
 * pointers ("BHVT") into eleven RSZ blocks, each block a table of (type, classCrc) rows
 * followed by that row's fields laid out per the schema table.
 *
 * convert() walks every field of every row, and for the player flag class it maps the PC
 * enum to the Switch one (values above 30 shift down by one, because the Switch build
 * drops index 30) and rewrites the row's CRC. Any schema the table doesn't know, and the
 * TU4-era graphs whose action IDs need the source enums, are refused rather than written
 * half-migrated — a partially patched graph hangs the game when a quest starts.
 *
 * Everything is validated against the buffer bounds before it is used, so a mod shipping
 * a truncated or hand-edited graph fails here instead of in the game.
 */
import { RiseFsmLayouts } from './RiseFsmLayouts';

// The player flag class and the two CRCs that identify its PC and Switch layouts.
const FLAG_TYPE: number = 839600709;
const PC_CRC: number = 0x1e8c1a7b;
const NS_CRC: number = 0x15902356;
// TU4-era graphs: migrating their action IDs needs the source enum definitions.
const TU4_CRC: number = 0x93b592a5;

const RSZ_MAGIC: number = 0x005a5352;
const BHVT_MAGIC: number = 0x54564842;
const MOTFSM_MAGIC: number = 0x3273666d;
const BLOCK_COUNT: number = 11;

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

// Low 32 bits of a little-endian int64 (section deltas stay far below 2^31 in practice,
// and anything that doesn't is rejected by the bounds check below).
function i64lo(d: Uint8Array, at: number): number {
  const lo: number = u32(d, at);
  const hi: number = i32(d, at + 4);
  if (hi < 0) return -1;              // negative delta
  if (hi > 0) return Number.MAX_SAFE_INTEGER;  // far beyond any real file
  return lo;
}

function alignTo(value: number, alignment: number): number {
  return (value + alignment - 1) & ~(alignment - 1);
}

// The 64-bit (type, crc) pair as the table's 16-hex-digit key.
function schemaKey(type: number, crc: number): string {
  const hi: string = (type >>> 0).toString(16).padStart(8, '0');
  const lo: string = (crc >>> 0).toString(16).padStart(8, '0');
  return hi + lo;
}

export class RiseMotionFsmReport {
  blocks: number = 0;
  rows: number = 0;
  flagsRemapped: number = 0;
}

export class RiseMotionFsm {
  // In-place conversion. Throws with a specific reason when the graph can't be migrated.
  static convert(data: Uint8Array): RiseMotionFsmReport {
    const report: RiseMotionFsmReport = new RiseMotionFsmReport();
    if (data.length < 64 || u32(data, 0) !== 43 || u32(data, 4) !== MOTFSM_MAGIC) {
      throw new Error('需要 Rise MOTFSM2.43 文件');
    }
    const tree: number = RiseMotionFsm.offset(data, 0, 16);
    if (u32(data, tree) !== BHVT_MAGIC) throw new Error('缺少 BHVT 树');

    const layout: Map<string, string> = RiseFsmLayouts.layouts();
    const visited: Set<number> = new Set<number>();
    for (let block = 0; block < BLOCK_COUNT; block++) {
      const base: number = RiseMotionFsm.offset(data, tree, tree + 16 + block * 8);
      if (visited.has(base)) continue;
      visited.add(base);
      RiseMotionFsm.convertBlock(data, base, layout, report);
    }
    return report;
  }

  // A section pointer: 8-byte delta from `base`, bounded by the buffer.
  private static offset(d: Uint8Array, base: number, at: number): number {
    if (at < 0 || at + 8 > d.length) throw new Error('MOTFSM 区段指针越界');
    const delta: number = i64lo(d, at);
    if (delta < 0 || delta > d.length - base) throw new Error('MOTFSM 区段偏移非法');
    return base + delta;
  }

  private static convertBlock(d: Uint8Array, base: number, layout: Map<string, string>,
                              report: RiseMotionFsmReport): void {
    if (base + 48 > d.length) throw new Error('MOTFSM 块越界');
    if (u32(d, base) !== RSZ_MAGIC || u32(d, base + 4) !== 16) throw new Error('不支持的 motion RSZ');
    const n: number = i32(d, base + 12);
    const users: number = i32(d, base + 16);
    const table: number = RiseMotionFsm.offset(d, base, base + 24);
    let pos: number = RiseMotionFsm.offset(d, base, base + 32);
    const userdata: number = RiseMotionFsm.offset(d, base, base + 40);
    if (n < 0 || n > (pos - table) / 8 || users < 0 || users > (pos - userdata) / 16) {
      throw new Error('motion RSZ 表非法');
    }
    report.blocks++;

    // The last flag-typed row marks the end of the rows this converter touches; rows past
    // it belong to other classes the graph carries.
    let last: number = 0;
    for (let i = 1; i < n; i++) {
      if (u32(d, table + 8 * i) === FLAG_TYPE) last = i;
    }
    if (last === 0) return;

    // Rows an external object points at are read elsewhere; converting them twice would
    // shift the same flag again.
    const external: Set<number> = new Set<number>();
    for (let i = 0; i < users; i++) external.add(i32(d, userdata + 16 * i));

    for (let i = 1; i <= last; i++) {
      const row: number = table + 8 * i;
      const type: number = u32(d, row);
      const crc: number = u32(d, row + 4);
      if (type === 0 || external.has(i)) continue;
      if (type === FLAG_TYPE && crc === TU4_CRC) {
        throw new Error('TU4 时代的动作图：迁移其动作 ID 需要源枚举定义或对应的原始 PC 图');
      }
      const ops: string | undefined = layout.get(schemaKey(type, crc));
      if (ops === undefined) {
        throw new Error('动作 RSZ schema ' + schemaKey(type, crc) +
          ' 与 Rise 16.0.1 不符，需要匹配的源 schema 才能迁移该动作');
      }
      report.rows++;
      for (let j = 0; j < ops.length; j++) {
        const op: string = ops.charAt(j);
        const alignment: number = op === 'b' ? 1 : op === 'h' ? 2 : op === 'v' ? 16 : 4;
        pos = alignTo(pos, alignment);
        if (pos > d.length) throw new Error('motion RSZ 被截断');
        if (type === FLAG_TYPE && j === 2) {
          if (crc !== PC_CRC) throw new Error('无法识别的玩家标记 schema');
          const value: number = i32(d, pos);
          if (value < 0 || value > 39 || value === 30) {
            throw new Error('玩家标记在 Switch 上无对应值: ' + value);
          }
          if (value > 30) put32(d, pos, value - 1);
          put32(d, row + 4, NS_CRC);
          report.flagsRemapped++;
        }
        if (op === 'a' || op === 's') {
          const length: number = i32(d, pos);
          if (length < 0) throw new Error('motion RSZ 字段长度为负');
          pos = pos + 4 + length * (op === 's' ? 2 : 4);
        } else {
          pos = pos + (op === 'd' ? 8 : alignment);
        }
        if (pos > d.length) throw new Error('motion RSZ 被截断');
      }
    }
  }
}
