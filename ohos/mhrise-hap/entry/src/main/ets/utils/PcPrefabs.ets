/*
 * PcPrefabs — ArkTS port of modules/pc_mod_conversion/.../PcPrefabs.java.
 *
 * Two separate problems, both about paths written inside PC resources:
 *
 * 1. Prefabs. A PC mod's .pfb points at its own model files, which live under a folder
 *    that means nothing to the Switch build. The Switch game only finds a weapon's model
 *    where it expects it, so those files are redirected to the standard location and the
 *    prefab itself is dropped (a PC prefab carries class data the Switch build rejects;
 *    the game rebuilds it from the model at the standard path).
 *
 * 2. Materials. A .mdf2 names its textures; PC mods often use spaces or backslashes,
 *    neither of which resolves on the Switch (which stores paths with '/' and '_'). Those
 *    strings are rewritten in place, keeping the UTF-16 length identical.
 *
 * Both operate on the mod's file set before it's packed, so the string surgery is pure
 * byte work with no IO.
 */

// A weapon model folder like "wpn_longsword001" — the Switch layout this has to become.
const WEAPON_DIR: RegExp = /^([A-Za-z_]+)(\d{3})$/;
// Runs of printable UTF-16LE characters (what a Rise resource uses for its paths).
const STRINGS_5: RegExp = /(?:[\x20-\x7e]\x00){5,}/g;
const STRINGS_4: RegExp = /(?:[\x20-\x7e]\x00){4,}/g;
const TEXTURE_PATH: RegExp = /\.(tex|mesh|mdf2|mmtr)$/i;
const MDF2: RegExp = /\.mdf2\.\d+$/i;

export class PrefabReport {
  dropped: number = 0;   // prefabs left out (the Switch build can't take them)
  moved: number = 0;     // files whose path was redirected to the standard location
}

interface Entry {
  rel: string;
  data: Uint8Array;
}

function decodeUtf16Le(bytes: Uint8Array): string {
  let s: string = '';
  for (let i = 0; i + 1 < bytes.length; i += 2) s += String.fromCharCode(bytes[i] | (bytes[i + 1] << 8));
  return s;
}

function encodeUtf16Le(text: string): Uint8Array {
  const out: Uint8Array = new Uint8Array(text.length * 2);
  for (let i = 0; i < text.length; i++) {
    const c: number = text.charCodeAt(i);
    out[i * 2] = c & 0xff;
    out[i * 2 + 1] = (c >>> 8) & 0xff;
  }
  return out;
}

// Latin-1 view: one char per byte, which is how the Java source scans for UTF-16 runs.
function decodeLatin1(bytes: Uint8Array): string {
  let s: string = '';
  for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
  return s;
}

// Walks printable UTF-16LE runs and lets `fix` return a replacement (or null to keep it).
function subUtf16(data: Uint8Array, minChars: number, fix: (text: string) => Uint8Array | null,
                  pattern: RegExp): Uint8Array {
  const text: string = decodeLatin1(data);
  const re: RegExp = new RegExp(pattern.source, pattern.flags);
  const pieces: Uint8Array[] = [];
  let last: number = 0;
  let changed: boolean = false;
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    const old: Uint8Array = data.subarray(m.index, m.index + m[0].length);
    const replacement: Uint8Array | null = fix(decodeUtf16Le(old));
    if (replacement !== null) {
      pieces.push(data.subarray(last, m.index));
      pieces.push(replacement);
      last = m.index + m[0].length;
      changed = true;
    }
    m = re.exec(text);
  }
  if (!changed) return data;
  pieces.push(data.subarray(last));
  let total: number = 0;
  for (const p of pieces) total += p.length;
  const out: Uint8Array = new Uint8Array(total);
  let at: number = 0;
  for (const p of pieces) { out.set(p, at); at += p.length; }
  return out;
}

export class PcPrefabs {
  // A .pfb.<ver> living under prefab/ (or <something>/prefab/).
  static isPrefab(rel: string): boolean {
    const low: string = rel.toLowerCase();
    const parts: string[] = low.split('/');
    let under: boolean = false;
    for (let i = 0; i < Math.min(2, parts.length); i++) under = under || parts[i] === 'prefab';
    return under && parts[parts.length - 1].indexOf('.pfb.') >= 0;
  }

  static isMaterial(rel: string): boolean {
    return MDF2.test(rel.toLowerCase());
  }

  /*
   * Drops the prefabs and rewrites the paths of the files they pointed at.
   * Throws when the mod is nothing but prefabs (nothing would be installed).
   */
  static apply(selected: Map<string, Uint8Array>, report: PrefabReport): Map<string, Uint8Array> {
    report.dropped = 0;
    report.moved = 0;
    const prefabs: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    const rels: string[] = Array.from(selected.keys());
    for (const rel of rels) {
      if (PcPrefabs.isPrefab(rel)) prefabs.set(rel, selected.get(rel) as Uint8Array);
    }
    const redirect: Map<string, string> = prefabs.size === 0
      ? new Map<string, string>() : PcPrefabs.redirects(prefabs, rels);

    const out: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    for (const rel of rels) {
      if (prefabs.has(rel)) { report.dropped++; continue; }
      const mapped: string | undefined = redirect.get(rel);
      let to: string = mapped === undefined ? rel : mapped;
      if (to !== rel) report.moved++;
      to = to.split(' ').join('_');
      if (out.has(to)) throw new Error('prefab 模型改名后有两个文件落在同一路径: ' + to);
      out.set(to, selected.get(rel) as Uint8Array);
    }
    if (out.size === 0 && report.dropped > 0) {
      throw new Error('该 PC MOD 只含无法在 Switch 上安装的 prefab');
    }
    return out;
  }

  // rel -> new rel for every file the prefabs' custom model folder owned.
  static redirects(prefabs: Map<string, Uint8Array>, rels: string[]): Map<string, string> {
    const lowmap: Map<string, string> = new Map<string, string>();
    for (const r of rels) lowmap.set(r.toLowerCase(), r);
    const mapping: Map<string, string> = new Map<string, string>();
    const keys: string[] = Array.from(prefabs.keys()).sort();
    for (const rel of keys) {
      const data: Uint8Array = prefabs.get(rel) as Uint8Array;
      const parts: string[] = rel.split('/');
      let k: number = -1;
      for (let i = 0; i < Math.min(2, parts.length); i++) {
        if (parts[i].toLowerCase() === 'prefab') { k = i; break; }
      }
      if (k < 0) continue;
      const after: string[] = parts.slice(k + 1);
      if (after.length < 2) continue;
      const stem: string = after[after.length - 1].split('.')[0];
      let std: string;
      if (after[0].toLowerCase() === 'weapon' && after.length >= 3) {
        std = 'weapon/' + after[1] + '/' + stem;
      } else {
        const s: string[] = parts.slice(0, k).concat(after.slice(0, after.length - 1));
        std = s.join('/');
      }

      // The prefab names its own model; a standard weapon path needs no redirect.
      let customDir: string | null = null;
      let customName: string | null = null;
      const text: string = decodeLatin1(data);
      const re: RegExp = new RegExp(STRINGS_5.source, 'g');
      let m: RegExpExecArray | null = re.exec(text);
      while (m !== null) {
        const t: string = decodeUtf16Le(data.subarray(m.index, m.index + m[0].length));
        if (!t.toLowerCase().endsWith('.mesh') || t.indexOf('/') < 0) { m = re.exec(text); continue; }
        const slash: number = t.lastIndexOf('/');
        const d: string = t.substring(0, slash);
        const name: string = t.substring(slash + 1);
        const lastDir: string = d.substring(d.lastIndexOf('/') + 1);
        const base: string = name.substring(0, name.length - 5);
        const standard: boolean = WEAPON_DIR.test(lastDir) &&
          base.endsWith(lastDir.substring(lastDir.length - 3));
        if (standard) { m = re.exec(text); continue; }
        customDir = d + '/';
        customName = base;
        break;
      }
      if (customDir === null || customName === null) continue;
      const prefix: string = (customDir + customName + '.').toLowerCase();
      const lows: string[] = Array.from(lowmap.keys());
      for (const low of lows) {
        if (!low.startsWith(prefix)) continue;
        const orig: string = lowmap.get(low) as string;
        const ext: string = orig.substring(customDir.length + customName.length);
        mapping.set(orig, (std + '/' + stem + ext).toLowerCase());
      }
    }
    return mapping;
  }

  // Materials: spaces become underscores and backslashes become slashes in texture paths.
  static fixMaterial(data: Uint8Array): Uint8Array {
    return subUtf16(data, 4, (t: string): Uint8Array | null => {
      const hasSep: boolean = t.indexOf('/') >= 0 || t.indexOf('\\') >= 0;
      if (!hasSep || !TEXTURE_PATH.test(t)) return null;
      if (!(t.indexOf(' ') >= 0 || t.indexOf('\\') >= 0)) return null;
      const fixed: string = t.split(' ').join('_').split('\\').join('/');
      const bytes: Uint8Array = encodeUtf16Le(fixed);
      // In-place: the byte length has to stay the same or every offset after it shifts.
      return bytes.length === t.length * 2 ? bytes : null;
    }, STRINGS_4);
  }
}
