#!/usr/bin/env python3
"""Extract exefs/ and romfs/ from a decrypted MHRise NSP (PFS0) for the OHOS port.

Usage:
  python3 ohos/scripts/extract_game.py <game.nsp> <out_dir>

Prereqs: pip install nsz ; prod.keys at /root/.switch/prod.keys (or KEYS env).
The NSP's .tik ticket supplies the title key for the rights-managed Program NCA.
ExeFS = Program NCA section[0] (PFS0: main/main.npdm/rtld/sdk/subsdk0).
RomFS = Program NCA section[1] (Rom, recursive).
"""
import glob
import os
import pathlib
import sys

from nsz import Keys
from nsz.nut import Titles
from nsz.Fs import factory

KEYS = os.environ.get("KEYS", "/root/.switch/prod.keys")


def module_id(data: bytes) -> str:
    return data[0x40:0x40 + 20].hex() if data[:4] == b"NSO0" else ""


def main(nsp: str, out_dir: str) -> int:
    Keys.load_default(KEYS)
    work = os.path.join(out_dir, "_nca")
    os.makedirs(work, exist_ok=True)

    # 1) unpack PFS0 -> NCA files
    container = factory(pathlib.Path(nsp))
    container.open(nsp, "rb")
    container.unpack(pathlib.Path(work), ".*")
    container.close()

    # 2) title key from the ticket
    tik = glob.glob(os.path.join(work, "*.tik"))
    if not tik:
        print("ERROR: no .tik ticket in NSP", file=sys.stderr)
        return 2
    t = factory(pathlib.Path(tik[0]))
    t.open(tik[0], "rb")
    tk = t.getTitleKey()
    rid = t.rightsId
    if isinstance(rid, bytes):
        rid = rid.decode()
    Titles.get(rid[0:16].upper()).key = tk.hex() if isinstance(tk, bytes) else f"{tk:032x}"

    # 3) find Program NCA (contentType == 0)
    program = None
    for f in sorted(glob.glob(os.path.join(work, "*.nca"))):
        try:
            nca = factory(pathlib.Path(f))
            nca.open(f, "rb")
            if nca.header.contentType == 0:
                program = nca
                print("Program NCA:", os.path.basename(f))
                break
        except Exception as e:
            print("skip", os.path.basename(f), type(e).__name__, str(e)[:80])
    if program is None:
        print("ERROR: no Program NCA found", file=sys.stderr)
        return 3

    # 4) ExeFS
    exefs = os.path.join(out_dir, "exefs")
    os.makedirs(exefs, exist_ok=True)
    for f in program.sectionFilesystems[0]:
        name = f._path if hasattr(f, "_path") else f.name
        name = name.decode() if isinstance(name, bytes) else str(name)
        f.rewind()
        data = f.read()
        open(os.path.join(exefs, name), "wb").write(data)
        print("  exefs/%s: %d bytes" % (name, len(data)))
    main_path = os.path.join(exefs, "main")
    if os.path.exists(main_path):
        print("main module_id:", module_id(open(main_path, "rb").read(0x100)))

    # 5) RomFS (recursive). Rom entries expose ._path and children via __getitem__.
    romfs = os.path.join(out_dir, "romfs")
    os.makedirs(romfs, exist_ok=True)
    rom = program.sectionFilesystems[1]

    def walk(node, dest):
        for child in node:
            rel = child._path if hasattr(child, "_path") else getattr(child, "name", "")
            rel = rel.decode() if isinstance(rel, bytes) else str(rel)
            if not rel:
                continue
            target = os.path.join(dest, rel)
            # Rom dirs report size 0 and have __getitem__; files have a real size.
            try:
                size = child.size
            except Exception:
                size = 0
            if size == 0 and hasattr(child, "__getitem__"):
                try:
                    n = len(list(child))
                except Exception:
                    n = 0
                if n:
                    os.makedirs(target, exist_ok=True)
                    walk(child, target)
                    continue
            child.rewind()
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                while True:
                    buf = child.read(1 << 20)
                    if not buf:
                        break
                    fh.write(buf)

    walk(rom, romfs)
    print("RomFS extracted to", romfs)
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(1)
    sys.exit(main(sys.argv[1], sys.argv[2]))
