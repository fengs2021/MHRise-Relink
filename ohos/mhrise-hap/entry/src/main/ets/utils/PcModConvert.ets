/*
 * PcModConvert — the OHOS side of the Android PC-resource conversion
 * (modules/pc_mod_conversion: PcLooseMod / PcPrefabs / PcPak / RiseTexture).
 *
 * What it does, per mod that ships PC resources under natives/stm/:
 *   1. picks the files that have a known PC -> Switch mapping (the resource versions
 *      verified on Rise 16.0.1: .user.2, .pfb.17, .rcol.20, .scn.20, .motlist.528, …);
 *   2. for RSZ containers (.pfb/.user/.scn/.rcol) swaps the class CRCs for the ones the
 *      Switch game uses, which is what stops the game hanging on a PC prefab;
 *   3. writes the results into one Switch PAK (re_chunk_000.pak.patch_NNN.pak) with the
 *      slot ModPakSlots hands out, and drops the .rise-pc-loose order marker.
 *
 * What it does NOT do yet (reported back to the UI instead of silently dropping files):
 *   texture re-encoding (.tex.28 -> NSW), Wwise bank repacking (.bnk.2.x64), and prefab
 *   path redirection. Those files are counted and returned as "left out".
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { RiseRsz } from './RiseRsz';
import { RisePak, PakEntry, pakHash } from './RisePak';
import { ModPakSlots } from './ModPakSlots';
import { RiseMotionFsm } from './RiseMotionFsm';
import { RiseSoundBank } from './RiseSoundBank';
import { PcPrefabs, PrefabReport } from './PcPrefabs';

function readWholeFile(path: string): Uint8Array {
  const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    const size: number = fs.statSync(path).size;
    const buf: ArrayBuffer = new ArrayBuffer(size);
    let got: number = 0;
    while (got < size) {
      const chunk: ArrayBuffer = new ArrayBuffer(Math.min(1 << 20, size - got));
      const n: number = fs.readSync(file.fd, chunk, { offset: got });
      if (n <= 0) break;
      new Uint8Array(buf).set(new Uint8Array(chunk).subarray(0, n), got);
      got += n;
    }
    return new Uint8Array(buf).subarray(0, got);
  } finally {
    fs.closeSync(file.fd);
  }
}


// Resource versions the Android converter maps one-for-one (PcLooseMod.SHARED).
const SHARED_RE: RegExp = new RegExp(
  '\\.(user\\.2|pfb\\.17|rcol\\.20|motlist\\.528|mesh\\.2109148288|mdf2\\.23|chain\\.48|scn\\.20|clip\\.43|uvs\\.7|jcns\\.21|motfsm2\\.43)$', 'i');
// Containers whose class CRCs have to be rewritten.
const RSZ_RE: RegExp = /\.(pfb\.17|user\.2|scn\.20|rcol\.20)$/i;
// Files that would need texture/bank re-encoding first: counted, not converted.
// Only textures still need an encoder of their own; sound banks are rebuilt by
// RiseSoundBank, motion graphs by RiseMotionFsm.
const NEEDS_ENCODER_RE: RegExp = /\.tex\.28$/i;
// Wwise media banks: swapped by ID against the Switch bank's own samples.
const BANK_RE: RegExp = /\.bnk\.2\.x64$/i;
// Motion graphs: player-flag enum and class CRCs migrated in place.
const MOTION_FSM_RE: RegExp = /\.motfsm2\.43$/i;

const PC_PATH_RE: RegExp = /^(.*?)(?:^|\/)natives\/stm\/(.+)$/i;

export class PcConvertReport {
  converted: number = 0;      // files written into the PAK
  crcUpdated: number = 0;     // files whose class CRCs were rewritten
  classChanged: number = 0;   // objects whose CRC actually changed
  leftOut: number = 0;        // files with no converter (textures, banks)
  unmatched: number = 0;      // classes the Switch game's copies didn't know
  banks: number = 0;          // sound banks rebuilt from the Switch samples
  graphs: number = 0;         // motion graphs whose player flags were migrated
  codecRefused: number = 0;   // WEM tracks needing a codec the Switch bank doesn't use
  prefabsDropped: number = 0; // PC prefabs left out (the Switch build rebuilds them)
  pathsMoved: number = 0;     // files redirected to the standard weapon model path
  pakPath: string = '';
  note: string = '';
}

interface SourceFile {
  rel: string;   // path under natives/stm, as the PAK key is built from natives/NSW/<rel>
  abs: string;   // absolute path on disk
}

export class PcModConvert {
  // rel -> absolute path for every file under `modDir`, limited to natives/stm.
  private static collect(modDir: string): SourceFile[] {
    const out: SourceFile[] = [];
    const walk = (dir: string, rel: string): void => {
      let names: string[] = [];
      try { names = fs.listFileSync(dir); } catch (e) { return; }
      for (const n of names) {
        const abs: string = dir + '/' + n;
        const r: string = rel.length === 0 ? n : rel + '/' + n;
        let isDir: boolean = false;
        try { isDir = fs.statSync(abs).isDirectory(); } catch (e0) { continue; }
        if (isDir) walk(abs, r);
        else {
          const low: string = r.toLowerCase();
          const m: RegExpMatchArray | null = low.match(PC_PATH_RE);
          if (m !== null) out.push({ rel: r.substring(r.toLowerCase().indexOf('natives/stm/') + 'natives/stm/'.length), abs: abs });
        }
      }
    };
    walk(modDir, '');
    return out;
  }

  // Reads the class CRCs the Switch game already has, for the types this mod touches.
  // `originals` maps a wanted PAK key to its entry; `pakBytes` caches containers.
  private static switchCrcs(files: SourceFile[], originals: Map<number, PakEntry>,
                            pakBytes: Map<string, Uint8Array>, crcs: Map<number, number>): void {
    for (const f of files) {
      if (!RSZ_RE.test(f.rel)) continue;
      const key: number = pakHash('natives/NSW/' + f.rel);
      const entry: PakEntry | undefined = originals.get(key);
      if (entry === undefined) continue;
      let bytes: Uint8Array | undefined = pakBytes.get(entry.pak);
      if (bytes === undefined) {
        try { bytes = readWholeFile(entry.pak); } catch (e) { continue; }
        pakBytes.set(entry.pak, bytes);
      }
      try {
        const data: Uint8Array = RisePak.decompress(entry, bytes);
        RiseRsz.collect(data, crcs);
      } catch (e2) { /* skip a container the port can't unpack */ }
    }
  }

  /*
   * Converts one imported mod directory.
   *   modDir     the imported mod folder
   *   gameRomfs  the game's romfs (patch slots are numbered against it, CRCs read from it)
   *   modsDir    the mods root, for slot numbering against the other mods
   *   workDir    scratch space
   */
  static convert(modDir: string, gameRomfs: string, modsDir: string, workDir: string): PcConvertReport {
    const report: PcConvertReport = new PcConvertReport();
    const files: SourceFile[] = PcModConvert.collect(modDir);
    if (files.length === 0) { report.note = '该 MOD 没有 natives/stm 下的 PC 资源'; return report; }

    const convertible: SourceFile[] = [];
    for (const f of files) {
      if (SHARED_RE.test(f.rel) || BANK_RE.test(f.rel) || MOTION_FSM_RE.test(f.rel)) convertible.push(f);
      else if (NEEDS_ENCODER_RE.test(f.rel)) report.leftOut++;
    }
    if (convertible.length === 0) {
      report.note = '没有可转换的 PC 资源' + (report.leftOut > 0 ? '（' + report.leftOut + ' 个需要贴图/音库编码器）' : '');
      return report;
    }

    // The Switch game's own copies, to take CRCs from.
    const crcs: Map<number, number> = new Map<number, number>();
    try {
      const indexes: Map<string, Uint8Array> = PcModConvert.indexGame(gameRomfs);
      const wanted: Map<number, PakEntry> = new Map<number, PakEntry>();
      const toRead: SourceFile[] = convertible.filter((f: SourceFile) => RSZ_RE.test(f.rel));
      for (const f of toRead) {
        const key: number = pakHash('natives/NSW/' + f.rel);
        for (const pakName of indexes.keys()) {
          const bytes: Uint8Array | undefined = indexes.get(pakName);
          if (bytes === undefined) continue;
          let idx: Map<number, PakEntry>;
          try { idx = RisePak.entries(pakName, bytes, 600000); } catch (e) { continue; }
          const e: PakEntry | undefined = idx.get(key);
          if (e !== undefined) { wanted.set(key, e); break; }
        }
      }
      if (wanted.size > 0) {
        const cache: Map<string, Uint8Array> = new Map<string, Uint8Array>();
        const wantedKeys: number[] = Array.from(wanted.keys());
        for (const k of wantedKeys) {
          const e: PakEntry | undefined = wanted.get(k);
          if (e === undefined) continue;
          let bytes: Uint8Array | undefined = cache.get(e.pak);
          if (bytes === undefined) {
            try { bytes = readWholeFile(e.pak); } catch (e0) { continue; }
            cache.set(e.pak, bytes);
          }
          try {
            const data: Uint8Array = RisePak.decompress(e, bytes);
            RiseRsz.collect(data, crcs);
          } catch (e3) { /* unsupported compression: skip */ }
        }
      }
    } catch (e4) { /* no game index: convert without CRC data */ }

    // Index of the game's own copies for the banks this mod ships (their DIDX drives the
    // rebuild), looked up once.
    const originalBanks: Map<number, PakEntry> = new Map<number, PakEntry>();
    const bankCache: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    for (const f of convertible) {
      if (!BANK_RE.test(f.rel)) continue;
      const key: number = pakHash('natives/NSW/' + f.rel);
      try {
        const indexes: Map<string, Uint8Array> = PcModConvert.indexGame(gameRomfs);
        for (const pakAbs of Array.from(indexes.keys())) {
          const bytes: Uint8Array | undefined = indexes.get(pakAbs);
          if (bytes === undefined) continue;
          let idx: Map<number, PakEntry>;
          try { idx = RisePak.entries(pakAbs, bytes, 600000); } catch (e) { continue; }
          const e: PakEntry | undefined = idx.get(key);
          if (e !== undefined) { originalBanks.set(key, e); break; }
        }
      } catch (e0) { /* no game index */ }
    }

    let prefabsApplied: Map<string, Uint8Array> | null = null;
    // Prefabs first: they decide where the model files belong, so the whole set has to be
    // in memory before anything is packed. Materials also get their texture paths fixed
    // here, while the bytes are still mutable.
    {
      const inMemory: Map<string, Uint8Array> = new Map<string, Uint8Array>();
      for (const f of convertible) {
        try { inMemory.set(f.rel, readWholeFile(f.abs)); } catch (e) { /* reported below */ }
      }
      const rep: PrefabReport = new PrefabReport();
      let adjusted: Map<string, Uint8Array>;
      try {
        adjusted = PcPrefabs.apply(inMemory, rep);
      } catch (ePF) {
        report.note = (ePF as Error).message;
        return report;
      }
      report.prefabsDropped = rep.dropped;
      report.pathsMoved = rep.moved;
      // Material path fixes, then re-derive the file list from what survived.
      const fixedRels: string[] = Array.from(adjusted.keys());
      for (const rel of fixedRels) {
        if (!PcPrefabs.isMaterial(rel)) continue;
        const bytes: Uint8Array | undefined = adjusted.get(rel);
        if (bytes !== undefined) adjusted.set(rel, PcPrefabs.fixMaterial(bytes));
      }
      prefabsApplied = adjusted;
    }

    // Rewrite the mod's own RSZ containers, then write them into a PAK.
    const stage: string = workDir + '/pcstage';
    try { fs.mkdirSync(stage, true); } catch (e5) { /* exists */ }
    let failed: number = 0;
    const resources: Map<string, string> = new Map<string, string>();   // pak path -> staged file
    for (const f of convertible) {
      let data: Uint8Array;
      const staged: Uint8Array | undefined =
        prefabsApplied === null ? undefined : (prefabsApplied as Map<string, Uint8Array>).get(f.rel);
      if (staged !== undefined) data = staged;
      else { try { data = readWholeFile(f.abs); } catch (e6) { failed++; continue; } }
      if (RSZ_RE.test(f.rel) && crcs.size > 0) {
        try {
          const changed: number = RiseRsz.update(data, crcs);
          if (changed > 0) { report.crcUpdated++; report.classChanged += changed; }
        } catch (e7) { /* leave the file as it is */ }
      }
      // Motion graphs: migrate the player-flag enum and the class CRC in place.
      if (MOTION_FSM_RE.test(f.rel)) {
        try {
          const rep = RiseMotionFsm.convert(data);
          if (rep.flagsRemapped > 0) { report.graphs++; report.classChanged += rep.flagsRemapped; }
        } catch (e8) {
          failed++;
          continue;   // a half-migrated graph hangs the game when the action fires
        }
      }
      // Sound banks: rebuild from the Switch bank, taking only the changed tracks.
      if (BANK_RE.test(f.rel)) {
        const key: number = pakHash('natives/NSW/' + f.rel);
        const entry: PakEntry | undefined = originalBanks.get(key);
        if (entry === undefined) { report.leftOut++; continue; }
        try {
          let bankBytes: Uint8Array | undefined = bankCache.get(entry.pak);
          if (bankBytes === undefined) { bankBytes = readWholeFile(entry.pak); bankCache.set(entry.pak, bankBytes); }
          data = RiseSoundBank.convert(data, RisePak.decompress(entry, bankBytes));
          report.banks++;
        } catch (e9) {
          report.codecRefused++;
          continue;   // the message says which track and which codec pair
        }
      }
      // The PAK key keeps the mod's path but under natives/NSW/, which is where the
      // Switch game looks for these resources.
      const pakPath: string = 'natives/NSW/' + f.rel;
      const out: string = stage + '/' + resources.size + '.bin';
      try {
        const ab: ArrayBuffer = new ArrayBuffer(data.length);
        new Uint8Array(ab).set(data);
        const fh: fs.File = fs.openSync(out, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try { fs.writeSync(fh.fd, ab); } finally { fs.closeSync(fh.fd); }
        resources.set(pakPath, out);
      } catch (e8) { failed++; }
    }

    if (resources.size > 0) {
      const slot: number = ModPakSlots.nextSlot(modsDir, gameRomfs);
      const pakName: string = ModPakSlots.slotName(slot);
      const pakOut: string = modDir + '/' + pakName;
      try {
        PcModConvert.writePak(pakOut, resources);
        report.pakPath = pakOut;
        report.converted = resources.size;
        // Order marker so prepareForLaunch() can renumber by import order.
        const order: string = '' + ModPakSlots.nextOrder(modsDir);
        const mk: fs.File = fs.openSync(modDir + '/.rise-pc-loose', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try { fs.writeSync(mk.fd, order); } finally { fs.closeSync(mk.fd); }
      } catch (e9) {
        report.note = '写 PAK 失败: ' + (e9 as Error).message;
      }
    }

    const bits: string[] = [];
    if (report.converted > 0) bits.push(report.converted + ' 个资源已转换');
    if (report.classChanged > 0) bits.push(report.classChanged + ' 个类型 CRC 已对齐 Switch');
    if (report.prefabsDropped > 0) bits.push(report.prefabsDropped + ' 个 PC prefab 已剔除');
    if (report.pathsMoved > 0) bits.push(report.pathsMoved + ' 个模型路径已重定向');
    if (report.graphs > 0) bits.push(report.graphs + ' 个动作图已迁移');
    if (report.banks > 0) bits.push(report.banks + ' 个音库已重建');
    if (report.codecRefused > 0) bits.push(report.codecRefused + ' 个音库需 Wwise 重编码，已跳过');
    if (report.leftOut > 0) bits.push(report.leftOut + ' 个需贴图编码器，已跳过');
    if (failed > 0) bits.push(failed + ' 个读取失败');
    report.note = bits.length > 0 ? bits.join('，') : '没有可转换的 PC 资源';
    return report;
  }

  // Index of the game's patch PAKs (name -> bytes), newest patch last.
  private static indexGame(gameRomfs: string): Map<string, Uint8Array> {
    const out: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    let names: string[] = [];
    try { names = fs.listFileSync(gameRomfs); } catch (e) { return out; }
    names.sort();
    for (const n of names) {
      if (!n.toLowerCase().endsWith('.pak')) continue;
      const abs: string = gameRomfs + '/' + n;
      try {
        const size: number = fs.statSync(abs).size;
        if (size <= 0 || size > (256 << 20)) continue;   // skip oversized containers
        out.set(abs, readWholeFile(abs));
      } catch (e0) { /* unreadable: skip */ }
    }
    return out;
  }

  // Writes a KPKA v4 PAK from pakPath -> local file, matching RisePak.write().
  private static writePak(outPath: string, resources: Map<string, string>): void {
    const keys: string[] = Array.from(resources.keys());
    const sizes: number[] = [];
    let offset: number = 16 + 48 * keys.length;
    const row: Uint8Array = new Uint8Array(16 + 48 * keys.length);
    const put32 = (at: number, v: number): void => {
      row[at] = v & 0xff; row[at + 1] = (v >>> 8) & 0xff; row[at + 2] = (v >>> 16) & 0xff; row[at + 3] = (v >>> 24) & 0xff;
    };
    const put64 = (at: number, v: number): void => {
      put32(at, v % 0x100000000);
      put32(at + 4, Math.floor(v / 0x100000000));
    };
    put32(0, 0x414b504b); put32(4, 4); put32(8, keys.length); put32(12, 0);
    const seen: Set<number> = new Set<number>();
    for (let i = 0; i < keys.length; i++) {
      const key: number = pakHash(keys[i]);
      if (seen.has(key)) throw new Error('PAK 路径冲突: ' + keys[i]);
      seen.add(key);
      const size: number = fs.statSync(resources.get(keys[i]) as string).size;
      sizes.push(size);
      const at: number = 16 + 48 * i;
      put64(at, key); put64(at + 8, offset); put64(at + 16, size); put64(at + 24, size);
      put64(at + 32, 0); put64(at + 40, 0);
      offset += size;
    }
    const fh: fs.File = fs.openSync(outPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const head: ArrayBuffer = new ArrayBuffer(row.length);
      new Uint8Array(head).set(row);
      fs.writeSync(fh.fd, head);
      for (const k of keys) {
        const src: fs.File = fs.openSync(resources.get(k) as string, fs.OpenMode.READ_ONLY);
        try {
          const buf: ArrayBuffer = new ArrayBuffer(64 * 1024);
          while (true) {
            const n: number = fs.readSync(src.fd, buf);
            if (n <= 0) break;
            const chunk: ArrayBuffer = new ArrayBuffer(n);
            new Uint8Array(chunk).set(new Uint8Array(buf).subarray(0, n));
            fs.writeSync(fh.fd, chunk);
          }
        } finally { fs.closeSync(src.fd); }
      }
    } finally { fs.closeSync(fh.fd); }
    if (fs.statSync(outPath).size !== offset) throw new Error('PAK 写入不完整');
  }
}
