#!/usr/bin/env bash
# Batch-extract MHRise AddOnContent DLC RomFS from NSZ files into aoc/<index>/ folders.
# Usage: bash ohos/scripts/extract_dlc.sh <DLC_DIR> <OUT_DIR>
# Each unique DLC title id (e.g. ...1741001) maps to aoc index = (last4hex - 0x1001).
# Skips "(1)" duplicate copies; keeps the first original per title id.
set -euo pipefail
DLC_DIR="${1:?need DLC dir}"
OUT="${2:?need out dir}"
WS="$(cd "$(dirname "$0")/../.." && pwd)"
KEYS="${KEYS:-/mnt/d/backup/switch/prod.keys}"
NSTOOL="${NSTOOL:-$WS/tools/nstool/nstool}"
HACTOOL="${HACTOOL:-$WS/tools/hactool-src/hactool}"
CLEAN="${CLEAN:-$WS/build/mhrise-game/prod_clean.keys}"
TMP="${TMP:-/tmp/mhrise-dlc-work}"
mkdir -p "$OUT/aoc" "$TMP"

[ -f "$CLEAN" ] || {
  grep -E '^(header_key|master_key_[0-9a-f]{2}|titlekek_[0-9a-f]{2}|key_area_key_(application|ocean|system)_[0-9a-f]{2}|aes_kek_generation_source|aes_key_generation_source|header_kek_source|header_key_source) = ' "$KEYS" > "$CLEAN"
}

python3 - "$DLC_DIR" "$TMP" <<'PY'
import os, re, sys
dlc, tmp = sys.argv[1], sys.argv[2]
seen = set()
for f in sorted(os.listdir(dlc)):
    if not f.lower().endswith('.nsz') or '(1)' in f:
        continue
    m = re.search(r'-(0100[0-9A-Fa-f]{12})--', f) or re.search(r'\[(0100[0-9A-Fa-f]{12})\]', f)
    if not m:
        continue
    tid = m.group(1).upper()
    if tid in seen:
        continue
    seen.add(tid)
    idx = int(tid[-4:], 16) - 0x1001
    print(f'{tid}\t{idx}\t{f}')
PY

python3 - "$DLC_DIR" "$OUT" "$TMP" "$NSTOOL" "$HACTOOL" "$CLEAN" <<'PY'
import os, re, sys, subprocess, shutil, glob
dlc, out, tmp, nstool, hactool, clean = sys.argv[1:]
entries = []
for f in sorted(os.listdir(dlc)):
    if not f.lower().endswith('.nsz') or '(1)' in f:
        continue
    m = re.search(r'-(0100[0-9A-Fa-f]{12})--', f) or re.search(r'\[(0100[0-9A-Fa-f]{12})\]', f)
    if m:
        tid = m.group(1).upper()
        entries.append((tid, int(tid[-4:], 16) - 0x1001, f))
print('unique DLC:', len(entries))
ok = fail = 0
for tid, idx, fn in entries:
    work = os.path.join(tmp, tid)
    os.makedirs(work, exist_ok=True)
    try:
        # 1) NSZ -> NSP
        subprocess.run(['nsz', '-D', '-o', work, os.path.join(dlc, fn)],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=120)
        nsps = [os.path.join(work, f) for f in os.listdir(work) if f.endswith('.nsp')]
        if not nsps:
            raise RuntimeError('no nsp')
        # 2) NSP -> NCA
        nca_dir = os.path.join(work, 'nca')
        os.makedirs(nca_dir, exist_ok=True)
        subprocess.run([nstool, '-k', '/mnt/d/backup/switch/prod.keys', '-x', nca_dir, nsps[0]],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        ncas = glob.glob(os.path.join(nca_dir, '*.nca'))
        data = [n for n in ncas if 'PublicData' in subprocess.run(
            [nstool, '-k', '/mnt/d/backup/switch/prod.keys', n],
            capture_output=True, text=True).stdout]
        cnmt = [n for n in ncas if n.endswith('.cnmt.nca')]
        # 3) title key from ticket
        tik = glob.glob(os.path.join(nca_dir, '*.tik'))[0]
        tk = ''
        p = subprocess.run([nstool, '-k', '/mnt/d/backup/switch/prod.keys', tik],
                           capture_output=True, text=True)
        lines = p.stdout.splitlines()
        grab = False
        for line in lines:
            if 'Title Key:' in line:
                grab = True
            elif grab and 'Data:' in line:
                grab = 'data'
                continue
            elif grab == 'data' and re.match(r'^\s+[0-9A-F]+\s*$', line):
                tk = line.strip(); break
        dest = os.path.join(out, 'aoc', str(idx))
        os.makedirs(dest, exist_ok=True)
        if data and tk:
            subprocess.run([hactool, '-k', clean, f'--titlekey={tk}', '-t', 'nca',
                            '--romfsdir', dest, data[0]],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
        ok += 1
        if idx % 20 == 0:
            print(f'  progress {ok}/{len(entries)} idx={idx}', flush=True)
    except Exception as e:
        fail += 1
        print(f'  FAIL {tid} idx={idx}: {type(e).__name__} {str(e)[:60]}', flush=True)
    finally:
        shutil.rmtree(work, ignore_errors=True)
print(f'DONE ok={ok} fail={fail}')
PY
echo "aoc folders: $(find "$OUT/aoc" -mindepth 1 -maxdepth 1 -type d | wc -l)"
