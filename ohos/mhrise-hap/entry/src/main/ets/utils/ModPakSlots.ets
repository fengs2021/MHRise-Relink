/*
 * ModPakSlots — ArkTS port of android/java/io/github/iamwilmar/mhriseport/ModPakSlots.java.
 *
 * Switch loads patch PAKs in numbered order (re_chunk_000.pak.patch_NNN.pak), so every
 * mod that ships one needs a slot no other mod took. This file hands out those numbers:
 * nextSlot() while importing, prepareForLaunch() to renumber the managed PC-resource
 * mods (the ones carrying the .rise-pc-loose marker) by their import order right before
 * the game starts.
 *
 * IO lives here (fileIo); the numbering rules are the same as the Android source.
 */
import { fileIo as fs } from '@kit.CoreFileKit';

const MARKER: string = '.rise-pc-loose';
const LUA_ORDER: string = '.rise-lua-order';
const PATCH_RE: RegExp = new RegExp('^re_chunk_000\\.pak\\.patch_([0-9]{3})\\.pak$', 'i');

export class ModPakSlots {
  // Marks a directory's PAK numbers as taken.
  static reserve(dir: string, taken: Set<number>): void {
    let names: string[] = [];
    try { names = fs.listFileSync(dir); } catch (e) { return; }
    for (const n of names) {
      const m: RegExpMatchArray | null = n.match(PATCH_RE);
      if (m !== null) taken.add(Number(m[1]));
    }
  }

  static slotName(slot: number): string {
    if (slot > 999) throw new Error('没有空闲的 patch 号');
    let s: string = '' + slot;
    while (s.length < 3) s = '0' + s;
    return 're_chunk_000.pak.patch_' + s + '.pak';
  }

  // Smallest free slot at or after the highest number the game and the other mods use.
  static nextSlot(modsDir: string, gameRomfs: string): number {
    const taken: Set<number> = new Set<number>();
    ModPakSlots.reserve(gameRomfs, taken);
    let first: number = 1;
    taken.forEach((n: number) => { if (n >= first) first = n + 1; });
    let mods: string[] = [];
    try { mods = fs.listFileSync(modsDir); } catch (e) { mods = []; }
    for (const m of mods) {
      const dir: string = modsDir + '/' + m;
      try { if (!fs.statSync(dir).isDirectory()) continue; } catch (e0) { continue; }
      ModPakSlots.reserve(dir + '/romfs', taken);
    }
    let slot: number = Math.max(1, first);
    while (taken.has(slot)) slot++;
    return slot;
  }

  private static markerValue(dir: string): number {
    let path: string = dir + '/' + MARKER;
    try { if (!fs.statSync(path).isFile()) path = dir + '/' + LUA_ORDER; } catch (e) { path = dir + '/' + LUA_ORDER; }
    try {
      const raw: string = fs.readTextSync(path).trim();
      const v: number = Number(raw);
      if (Number.isNaN(v)) throw new Error('PC mod 顺序号无效: ' + dir);
      return v;
    } catch (e2) {
      throw new Error('PC mod 顺序号无效: ' + dir);
    }
  }

  static nextOrder(modsDir: string): number {
    let latest: number = 0;
    let mods: string[] = [];
    try { mods = fs.listFileSync(modsDir); } catch (e) { return 1; }
    for (const m of mods) {
      const dir: string = modsDir + '/' + m;
      let marked: boolean = false;
      try { marked = fs.statSync(dir + '/' + MARKER).isFile(); } catch (e0) { marked = false; }
      if (!marked) {
        try { marked = fs.statSync(dir + '/' + LUA_ORDER).isFile(); } catch (e1) { marked = false; }
      }
      if (!marked) continue;
      const v: number = ModPakSlots.markerValue(dir);
      if (v > latest) latest = v;
    }
    return latest + 1;
  }

  // Renumbers the managed PC mods' PAKs by import order before the game starts.
  static prepareForLaunch(modsDir: string, gameRomfs: string): number {
    const managed: string[] = [];        // mod roots (…/romfs)
    const orders: number[] = [];
    const occupied: Set<number> = new Set<number>();
    let mods: string[] = [];
    try { mods = fs.listFileSync(modsDir); } catch (e) { return 0; }
    for (const m of mods) {
      const dir: string = modsDir + '/' + m;
      if (m.startsWith('#')) continue;
      let isDir: boolean = false;
      try { isDir = fs.statSync(dir).isDirectory(); } catch (e0) { isDir = false; }
      if (!isDir) continue;
      const root: string = dir + '/romfs';
      let marked: boolean = false;
      try { marked = fs.statSync(dir + '/' + MARKER).isFile(); } catch (e1) { marked = false; }
      if (marked) {
        managed.push(root);
        orders.push(ModPakSlots.markerValue(dir));
      } else {
        ModPakSlots.reserve(root, occupied);
      }
    }
    if (managed.length === 0) return 0;
    const official: Set<number> = new Set<number>();
    ModPakSlots.reserve(gameRomfs, official);
    let slot: number = 1;
    official.forEach((n: number) => { if (n >= slot) slot = n + 1; });
    // Sort by import order (stable for equal orders).
    const idx: number[] = managed.map((_: string, i: number) => i);
    idx.sort((a: number, b: number) => orders[a] - orders[b]);
    let moved: number = 0;
    for (const i of idx) {
      const root: string = managed[i];
      let paks: string[] = [];
      try { paks = fs.listFileSync(root).filter((n: string) => n.match(PATCH_RE) !== null); } catch (e2) { paks = []; }
      if (paks.length !== 1) throw new Error('转换后的 PAK 数量异常: ' + root);
      while (occupied.has(slot)) slot++;
      const destName: string = ModPakSlots.slotName(slot);
      slot++;
      const src: string = root + '/' + paks[0];
      const dst: string = root + '/' + destName;
      if (src !== dst) {
        try { fs.renameSync(src, dst); moved++; } catch (e3) { /* keep going */ }
      }
    }
    return moved;
  }
}
