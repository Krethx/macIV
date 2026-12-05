#!/usr/bin/env python3
"""Prepares GTA IV ASI/DLL mods for macIV's static recompiler.

macIV runs GTA IV as code translated ahead of time from x86 to ARM64
(Liberty Pro Max). There is no x86 emulator at run time, so a mod's code has
to be translated along with the game's. This tool picks the mods in a game
folder and writes copies that the translator and the runtime can use:

  * every *.asi in the game folder, scripts/ and plugins/ is a mod, and so is
    every DLL listed in macIV-dlls.txt (one path per line, relative to the
    game folder); mods are loaded when the game starts, like an ASI loader
    would;
  * DLLs they import that are in the game folder (ScriptHook.dll, ...) come
    along as dependencies; any other DLL is left to the runtime, which
    implements the Windows libraries (kernel32, user32, d3d9, ...);
  * each copy is rebased to a free part of the guest address space
    (0x68000000 and up), so every module has a fixed address chosen now;
  * static TLS (__declspec(thread), MSVC's thread-safe statics) is taken out
    of the PE header: the runtime refuses 32-bit DLLs with static TLS, and
    asi_runtime.cpp sets it up instead;
  * known code patches that one mod makes to another at run time (the GTA IV
    1.0.8.0 ScriptHook shim) are applied to the copy, as translated code does
    not see writes to x86 code;
  * switch jump tables (`jmp [index*4+table]`, the CRT's memcpy among them)
    are found in the code and given to the translator, which only has the
    game's from Ghidra and would otherwise stop at them at run time.

Output (--out, emptied first):
  gamedata/<rel>                      the prepared copies, to put over the
                                      game files in the app's GameData
  gamedata/.macIV/asi-originals/...   the originals and manifest.json, so a
                                      later run on that GameData starts again
                                      from the originals
  lift/<name>.dll, symbols/<name>/    recomp_lift --module/--symbols inputs
  lift.args                           extra recomp_lift arguments, one a line
  asi_config.inc                      the module table for asi_runtime.cpp
  report.txt                          what was picked or skipped, and why

Exit status: 0 with mods prepared, 3 when there are none (no mods, or no
usable ones), 1 on errors.
"""

import argparse
import fnmatch
import hashlib
import json
import os
import re
import shutil
import struct
import sys

BASE_START = 0x68000000
BASE_LIMIT = 0x70000000  # the runtime's own modules start here
GUEST_LO = 0x00010000
GUEST_HI = 0x7F000000  # the runtime's import thunks start here
ALIGN = 0x10000

MOD_DIRS = ["", "scripts", "plugins"]
EXTRA_LIST = "macIV-dlls.txt"
BACKUP_DIR = ".macIV/asi-originals"

# DLLs never translated, even when a copy is in the game folder: the runtime
# implements them, or they are ASI loaders and graphics/sound wrappers that
# would take the place of its implementation for the game itself.
SYSTEM_DLLS = {
    "kernel32.dll", "kernelbase.dll", "ntdll.dll", "user32.dll", "gdi32.dll",
    "advapi32.dll", "shell32.dll", "shlwapi.dll", "ole32.dll", "oleaut32.dll",
    "comctl32.dll", "comdlg32.dll", "ws2_32.dll", "wsock32.dll", "winmm.dll",
    "version.dll", "psapi.dll", "imm32.dll", "setupapi.dll", "wininet.dll",
    "winhttp.dll", "iphlpapi.dll", "crypt32.dll", "bcrypt.dll", "dbghelp.dll",
    "d3d8.dll", "d3d9.dll", "d3d10.dll", "d3d11.dll", "dxgi.dll", "ddraw.dll",
    "dinput.dll", "dinput8.dll", "dsound.dll", "xlive.dll", "opengl32.dll",
    "binkw32.dll", "mss32.dll", "wmvcore.dll", "paul.dll", "msacm32.dll",
    "vorbis.dll", "vorbisfile.dll", "ogg.dll", "mscoree.dll", "msvcrt.dll",
}
SYSTEM_PREFIXES = ("api-ms-win-", "ext-ms-win-", "msvcr", "msvcp", "vcruntime",
                   "ucrtbase", "concrt", "vcomp", "mfc", "d3dx9_", "d3dx10",
                   "d3dx11", "d3dcompiler_", "xinput", "x3daudio", "xaudio",
                   "xapofx")

# Mods that cannot work translated (lower-case file name patterns).
INCOMPATIBLE = [
    ("gtaiv.eflc.fusionfix.asi",
     "FusionFix patches the game's x86 code; Liberty Pro Max has its own fixes"),
    ("*fusionfix*.asi", "patches the game's x86 code"),
    ("zolikapatch.asi", "patches the game's x86 code"),
    ("koreanpatch*.asi", "handled natively by macIV's built-in KoreanPatch support"),
    ("scripthookdotnet.asi", "a .NET assembly"),
    ("*.net.dll", "a .NET assembly"),
]

# Code that one mod patches in another at run time, patched now instead.
# The GTA IV 1.0.8.0 ScriptHook (github.com/themonthofjune/IV.1080.ScriptHook)
# is Aru's 1.0.7.0 ScriptHook.dll plus ScriptHookHook.dll, whose DllMain
# rewrites two instructions of ScriptHook.dll:
#  * Game::Initialize's `mov [g_game], <GameVersion107 vtable>` gets the
#    shim's GameVersion108 vtable (ScriptHookHook.dll RVA 0x171E8);
#  * the old function table's `push <1.0.7.0 thread array>` gets 1.0.8.0's
#    (0x0190FDD0, in GTAIV.exe).
# Each patch is (RVA of a dword, its original value, its new value), the new
# value ("rva", "<module>", rva) or ("abs", va).
KNOWN_FIXUPS = [
    {
        "module": "scripthook.dll",
        "needs": "scripthookhook.dll",
        "what": "GTA IV 1.0.8.0 ScriptHook shim",
        "patches": [
            (0x513F, 0x1003ECCC, ("rva", "scripthookhook.dll", 0x171E8)),
            (0x561C, 0x01983328, ("abs", 0x0190FDD0)),
        ],
    },
]

IMAGE_FILE_MACHINE_I386 = 0x014C
IMAGE_FILE_RELOCS_STRIPPED = 0x0001
IMAGE_FILE_DLL = 0x2000
IMAGE_SCN_CNT_CODE = 0x00000020
IMAGE_SCN_MEM_EXECUTE = 0x20000000
DIR_EXPORT, DIR_IMPORT, DIR_BASERELOC, DIR_TLS, DIR_DELAY_IMPORT, DIR_CLR = 0, 1, 5, 9, 13, 14


class PeError(Exception):
    pass


class Pe:
    """The parts of a PE32 image this tool reads and rewrites."""

    def __init__(self, data):
        self.data = bytearray(data)
        d = self.data
        if len(d) < 0x40 or d[:2] != b"MZ":
            raise PeError("not a Windows executable (no MZ header)")
        self.pe = struct.unpack_from("<I", d, 0x3C)[0]
        if self.pe + 24 > len(d) or d[self.pe:self.pe + 4] != b"PE\0\0":
            raise PeError("not a PE image")
        (self.machine, nsec, _, _, _, opt_size,
         self.characteristics) = struct.unpack_from("<HHIIIHH", d, self.pe + 4)
        if self.machine != IMAGE_FILE_MACHINE_I386:
            raise PeError("not a 32-bit x86 image (machine %04X)" % self.machine)
        self.opt = self.pe + 24
        if struct.unpack_from("<H", d, self.opt)[0] != 0x10B:
            raise PeError("not a PE32 image")
        self.entry_rva = self.u32_at(self.opt + 16)
        self.image_base = self.u32_at(self.opt + 28)
        self.size_of_image = self.u32_at(self.opt + 56)
        self.size_of_headers = self.u32_at(self.opt + 60)
        self.dirs_off = self.opt + 96
        self.ndirs = min(self.u32_at(self.opt + 92), 16)
        self.sections = []
        sec = self.opt + opt_size
        for i in range(nsec):
            o = sec + 40 * i
            vsize, va, rawsize, rawptr = struct.unpack_from("<IIII", d, o + 8)
            chars = struct.unpack_from("<I", d, o + 36)[0]
            self.sections.append((va, max(vsize, rawsize), rawptr, rawsize, chars))

    def u32_at(self, off):
        return struct.unpack_from("<I", self.data, off)[0]

    def dir(self, i):
        if i >= self.ndirs:
            return 0, 0
        return struct.unpack_from("<II", self.data, self.dirs_off + 8 * i)

    def clear_dir(self, i):
        struct.pack_into("<II", self.data, self.dirs_off + 8 * i, 0, 0)

    def section_of(self, rva):
        for s in self.sections:
            if s[0] <= rva < s[0] + s[1]:
                return s
        return None

    def off(self, rva, n=1):
        """File offset of the n bytes at rva."""
        if rva < self.size_of_headers:
            o = rva
        else:
            s = self.section_of(rva)
            if not s or rva - s[0] + n > s[3]:
                raise PeError("RVA %08X is not in the file" % rva)
            o = s[2] + rva - s[0]
        if o + n > len(self.data):
            raise PeError("RVA %08X is past the end of the file" % rva)
        return o

    def rd32(self, rva):
        return self.u32_at(self.off(rva, 4))

    def wr32(self, rva, v):
        struct.pack_into("<I", self.data, self.off(rva, 4), v & 0xFFFFFFFF)

    def cstr(self, rva):
        o = self.off(rva)
        end = self.data.find(b"\0", o)
        return bytes(self.data[o:end if end >= 0 else len(self.data)]).decode("latin-1")

    def is_code(self, rva):
        s = self.section_of(rva)
        return bool(s and s[4] & (IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE))

    def imports(self):
        """Names of the DLLs imported, statically or with delayed loading."""
        names = []
        rva, size = self.dir(DIR_IMPORT)
        if rva and size:
            while True:
                oft, _, _, name, ft = struct.unpack_from("<IIIII", self.data, self.off(rva, 20))
                if not (oft or name or ft):
                    break
                names.append(self.cstr(name))
                rva += 20
        rva, size = self.dir(DIR_DELAY_IMPORT)
        if rva and size:
            while True:
                attrs, name = struct.unpack_from("<II", self.data, self.off(rva, 8))
                if not name:
                    break
                # Version 1 descriptors hold RVAs, version 0 ones VAs.
                names.append(self.cstr(name if attrs & 1 else name - self.image_base))
                rva += 32
        return names

    def exports(self):
        """[(rva, name)] of the exported code; forwarders and data left out."""
        rva, size = self.dir(DIR_EXPORT)
        if not rva or not size:
            return []
        (_, _, _, _, _, base, nfuncs, nnames, afuncs, anames,
         aords) = struct.unpack_from("<IIHHIIIIIII", self.data, self.off(rva, 40))
        names = {}
        for i in range(nnames):
            n = self.cstr(self.rd32(anames + 4 * i))
            idx = struct.unpack_from("<H", self.data, self.off(aords + 2 * i, 2))[0]
            names.setdefault(idx, n)
        out = []
        for i in range(nfuncs):
            f = self.rd32(afuncs + 4 * i)
            if not f or rva <= f < rva + size or not self.is_code(f):
                continue
            out.append((f, names.get(i, "Ordinal_%d" % (base + i))))
        return out

    def relocations(self):
        """[(file offset of the entry, type, rva)]"""
        rva, size = self.dir(DIR_BASERELOC)
        out = []
        if not rva or not size:
            return out
        o = self.off(rva, size)
        end = o + size
        while o + 8 <= end:
            page, block = struct.unpack_from("<II", self.data, o)
            if block < 8:
                break
            for e in range(o + 8, min(o + block, end) - 1, 2):
                v = struct.unpack_from("<H", self.data, e)[0]
                out.append((e, v >> 12, page + (v & 0xFFF)))
            o += block
        return out

    def jump_tables(self):
        """{jmp va: [target va]} for the `jmp [table + reg*4]` in the code:
        switch statements and the CRT's memcpy. recomp_lift knows the
        game's tables from Ghidra; a module's it is given here. The
        address of the table and each of its entries carry a relocation,
        which tells them from bytes that only look like one."""
        relocs = {rva for _, kind, rva in self.relocations() if kind == 3}
        checked = bool(relocs)
        sites = []
        for va, size, rawptr, rawsize, chars in self.sections:
            if not chars & (IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE):
                continue
            raw = bytes(self.data[rawptr:rawptr + min(size, rawsize)])
            i = raw.find(b"\xFF\x24")
            while 0 <= i <= len(raw) - 7:
                sib = raw[i + 2]
                # FF /4 with a SIB byte: no base, an index other than esp,
                # scaled by 4, then the table's address.
                if sib & 0xC7 == 0x85 and sib & 0x38 != 0x20 and (not checked or va + i + 3 in relocs):
                    table = (struct.unpack_from("<I", raw, i + 3)[0] - self.image_base) & 0xFFFFFFFF
                    if self.section_of(table):
                        sites.append((va + i, table))
                i = raw.find(b"\xFF\x24", i + 1)
        starts = {table for _, table in sites}
        out = {}
        for jmp, table in sites:
            targets, seen, t = [], set(), table
            while len(targets) < 4096 and (t == table or t not in starts) and t not in seen:
                if checked and t not in relocs:
                    break
                try:
                    v = (self.rd32(t) - self.image_base) & 0xFFFFFFFF
                except PeError:
                    break
                if not self.is_code(v):
                    break
                targets.append(v)
                seen.add(v)
                t += 4
            if targets:
                # Once each: recomp_lift makes a case of every target.
                out[self.image_base + jmp] = [self.image_base + v for v in dict.fromkeys(targets)]
        return out

    def check_relocations(self):
        for _, kind, rva in self.relocations():
            if kind not in (0, 3):
                raise PeError("relocation type %d at RVA %08X is not supported" % (kind, rva))

    def rebase(self, new_base):
        delta = (new_base - self.image_base) & 0xFFFFFFFF
        if delta:
            for _, kind, rva in self.relocations():
                if kind == 3:
                    self.wr32(rva, self.rd32(rva) + delta)
        struct.pack_into("<I", self.data, self.opt + 28, new_base)
        self.image_base = new_base

    def drop_relocation(self, target_rva):
        """Turns the relocation of the dword at target_rva, if any, into padding."""
        for e, kind, rva in self.relocations():
            if kind == 3 and rva == target_rva:
                struct.pack_into("<H", self.data, e, 0)

    def tls(self):
        rva, size = self.dir(DIR_TLS)
        if not rva or not size:
            return None
        start, end, index, callbacks, zero_fill = struct.unpack_from("<IIIII", self.data, self.off(rva, 20))
        return {"raw_start": start, "raw_end": end, "index_va": index,
                "callbacks": callbacks, "zero_fill": zero_fill}


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def find_ci(directory, name, want_dir=False):
    """The entry of directory named name, ignoring case like Windows does."""
    try:
        entries = os.listdir(directory)
    except OSError:
        return None
    low = name.lower()
    kind = os.path.isdir if want_dir else os.path.isfile
    for e in sorted(entries):
        if e.lower() == low and kind(os.path.join(directory, e)):
            return e
    return None


def is_system_dll(name):
    n = name.lower()
    return n in SYSTEM_DLLS or n.startswith(SYSTEM_PREFIXES)


def incompatible(name):
    n = name.lower()
    for pat, why in INCOMPATIBLE:
        if fnmatch.fnmatch(n, pat):
            return why
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--game", required=True, help="the game folder (GTAIV.exe, pc/, common/)")
    ap.add_argument("--exe", help="the GTAIV.exe the game is translated from (default: the game folder's)")
    ap.add_argument("--out", required=True, help="output folder (emptied first)")
    ap.add_argument("--skip", default=os.environ.get("MACIV_ASI_SKIP", ""),
                    help="comma-separated file name patterns of mods to leave out (default: $MACIV_ASI_SKIP)")
    args = ap.parse_args()

    game = os.path.abspath(args.game)
    out = os.path.abspath(args.out)
    exe_path = args.exe or os.path.join(game, "GTAIV.exe")
    if not os.path.isfile(exe_path):
        print("asi_prepare: %s not found" % exe_path, file=sys.stderr)
        return 1
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out)
    report = []

    def log(msg):
        print("asi_prepare: " + msg)
        report.append(msg)

    def finish(rc):
        with open(os.path.join(out, "report.txt"), "w") as f:
            f.write("\n".join(report) + "\n")
        return rc

    def rel_of(path):
        return os.path.relpath(path, game).replace(os.sep, "/")

    # Files an earlier run prepared (an existing app's GameData) start again
    # from their originals.
    backups = {}
    try:
        with open(os.path.join(game, BACKUP_DIR, "manifest.json")) as f:
            backups = json.load(f).get("files", {})
    except (OSError, ValueError, AttributeError):
        backups = {}

    def source(rel):
        path = os.path.join(game, rel)
        b = backups.get(rel)
        if isinstance(b, dict):
            orig = os.path.join(game, BACKUP_DIR, rel)
            if (os.path.isfile(orig) and sha256_file(path) == b.get("prepared")
                    and sha256_file(orig) == b.get("original")):
                return orig
        return path

    skips = [p.strip().lower() for p in args.skip.split(",") if p.strip()]
    # The folders ASI loaders look in, as spelt in this game folder.
    mod_dirs = [""] + [hit for hit in (find_ci(game, d, True) for d in MOD_DIRS if d) if hit]

    # 1. The mods: *.asi where ASI loaders look, and the DLLs listed in
    # macIV-dlls.txt.
    roots = []
    for sub in mod_dirs:
        d = os.path.join(game, sub)
        for e in sorted(os.listdir(d), key=str.lower):
            if e.lower().endswith(".asi") and os.path.isfile(os.path.join(d, e)):
                roots.append(rel_of(os.path.join(d, e)))
    extra = os.path.join(game, EXTRA_LIST)
    if os.path.isfile(extra):
        with open(extra, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.split("#", 1)[0].strip().replace("\\", "/").lstrip("/")
                if not line:
                    continue
                d, n = os.path.split(line)
                hit = None
                if all(part not in ("..", ".") for part in line.split("/")):
                    hit = find_ci(os.path.join(game, d), n)
                if hit:
                    roots.append(rel_of(os.path.join(game, d, hit)))
                else:
                    log("%s lists %s, which is not in the game folder" % (EXTRA_LIST, line))

    if not roots:
        log("no ASI mods found")
        return finish(3)

    # 2. Each mod and the DLLs it needs from the game folder.
    modules = {}  # file name (lower case) -> info
    order = []  # dependencies before the modules that import them
    rejected = {}  # file name (lower case) -> reason

    def load(rel, is_root):
        name = os.path.basename(rel).lower()
        if name in modules:
            if modules[name]["rel"].lower() != rel.lower():
                return "%s is already a mod: the runtime tells modules apart by file name" % modules[name]["rel"]
            modules[name]["is_root"] |= is_root
            return None
        if name in rejected:
            return rejected[name]
        why = incompatible(name)
        if not why and any(fnmatch.fnmatch(name, p) for p in skips):
            why = "left out (MACIV_ASI_SKIP)"
        if why:
            rejected[name] = why
            return why
        src = source(rel)
        try:
            with open(src, "rb") as f:
                pe = Pe(f.read())
            if not pe.characteristics & IMAGE_FILE_DLL:
                raise PeError("not a DLL")
            if pe.dir(DIR_CLR)[1]:
                raise PeError("a .NET assembly (needs the CLR)")
            pe.check_relocations()
            relocatable = bool(pe.dir(DIR_BASERELOC)[1]) and not pe.characteristics & IMAGE_FILE_RELOCS_STRIPPED
            tls = pe.tls()
            if tls and tls["callbacks"] and pe.rd32(tls["callbacks"] - pe.image_base):
                raise PeError("it has TLS callbacks")
            imports = pe.imports()
        except (PeError, struct.error, OSError) as e:
            rejected[name] = str(e)
            return str(e)
        info = {"rel": rel, "src": src, "pe": pe, "is_root": is_root, "deps": [],
                "relocatable": relocatable, "tls": tls}
        modules[name] = info
        for dll in imports:
            if is_system_dll(dll):
                continue
            found = None
            for d in [os.path.dirname(rel)] + mod_dirs:
                hit = find_ci(os.path.join(game, d), dll)
                if hit:
                    found = rel_of(os.path.join(game, d, hit))
                    break
            if not found:
                log("%s imports %s, which is not in the game folder: left to the runtime" % (rel, dll))
                continue
            err = load(found, False)
            if err:
                info["broken"] = "it needs %s, which cannot be used (%s)" % (found, err)
            else:
                info["deps"].append(os.path.basename(found).lower())
        order.append(name)
        return None

    for rel in roots:
        err = load(rel, True)
        if err:
            log("skipping %s: %s" % (rel, err))

    def drop_broken():
        changed = True
        while changed:
            changed = False
            for name in list(order):
                m = modules[name]
                bad = m.get("broken") or next(
                    ("it needs %s, which is skipped" % modules[d]["rel"]
                     for d in m["deps"] if d not in order), None)
                if bad:
                    log("skipping %s: %s" % (m["rel"], bad))
                    order.remove(name)
                    changed = True

    drop_broken()

    # 3. Addresses: modules without relocations stay where they are (when
    # that is free); the others are packed from BASE_START up.
    with open(exe_path, "rb") as f:
        exe = Pe(f.read())
    taken = [(exe.image_base, exe.image_base + exe.size_of_image, "GTAIV.exe"),
             (BASE_LIMIT, GUEST_HI, "the runtime's modules")]

    def overlap(lo, hi):
        return next((t for t in taken if lo < t[1] and t[0] < hi), None)

    def span(m):
        return (m["pe"].size_of_image + ALIGN - 1) & ~(ALIGN - 1)

    for name in list(order):
        m = modules[name]
        if m["relocatable"]:
            continue
        lo = m["pe"].image_base
        hi = lo + span(m)
        t = overlap(lo, hi)
        if lo < GUEST_LO or hi > BASE_LIMIT or t or lo % ALIGN:
            log("skipping %s: it cannot be moved (no relocations) and its address %08X is not free%s" % (
                m["rel"], lo, " (" + t[2] + ")" if t else ""))
            order.remove(name)
            continue
        m["base"] = lo
        taken.append((lo, hi, m["rel"]))
    drop_broken()
    cursor = BASE_START
    for name in order:
        m = modules[name]
        if not m["relocatable"]:
            continue
        size = span(m)
        while True:
            t = overlap(cursor, cursor + size)
            if not t:
                break
            cursor = (t[1] + ALIGN - 1) & ~(ALIGN - 1)
        if cursor + size > BASE_LIMIT:
            log("out of room for the mods at %08X (%s needs %X bytes)" % (cursor, m["rel"], size))
            return finish(1)
        m["base"] = cursor
        taken.append((cursor, cursor + size, m["rel"]))
        cursor += size
    if not any(modules[n]["is_root"] for n in order):
        log("no usable ASI mods")
        return finish(3)

    # 4. The copies, and the translator's inputs.
    stems = set()
    for name in order:
        m = modules[name]
        pe = m["pe"]
        orig_base = pe.image_base
        fixes = []
        for fx in KNOWN_FIXUPS:
            if fx["module"] != name or fx["needs"] not in order:
                continue
            if all(pe.rd32(rva) == old for rva, old, _ in fx["patches"]):
                fixes.append(fx)
            else:
                log("%s: not the build the %s patches are for: left as it is" % (m["rel"], fx["what"]))
        pe.rebase(m["base"])
        for fx in fixes:
            for rva, _, new in fx["patches"]:
                pe.drop_relocation(rva)
                pe.wr32(rva, modules[new[1]]["base"] + new[2] if new[0] == "rva" else new[1])
            log("%s: applied the %s's code patches" % (m["rel"], fx["what"]))
        if m["tls"]:
            m["tls"] = pe.tls()  # the VAs after rebasing
            pe.clear_dir(DIR_TLS)
        data = bytes(pe.data)
        m["size"] = len(data)
        m["prepared"] = hashlib.sha256(data).hexdigest()
        m["original"] = sha256_file(m["src"])

        dst = os.path.join(out, "gamedata", m["rel"])
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "wb") as f:
            f.write(data)
        bak = os.path.join(out, "gamedata", BACKUP_DIR, m["rel"])
        os.makedirs(os.path.dirname(bak), exist_ok=True)
        shutil.copyfile(m["src"], bak)

        # recomp_lift names a module's source files after its file name:
        # make that unique and plain.
        stem = re.sub(r"[^a-z0-9]+", "_", os.path.splitext(name)[0]).strip("_") or "mod"
        unique, n = stem, 2
        while unique in stems:
            unique, n = "%s_%d" % (stem, n), n + 1
        stems.add(unique)
        os.makedirs(os.path.join(out, "lift"), exist_ok=True)
        m["lift"] = os.path.join(out, "lift", unique + ".dll")
        with open(m["lift"], "wb") as f:
            f.write(data)
        sym = os.path.join(out, "symbols", unique)
        os.makedirs(sym)
        entries = pe.exports()
        if pe.entry_rva:
            entries = [(pe.entry_rva, "DllEntryPoint")] + entries
        with open(os.path.join(sym, "exports.tsv"), "w") as f:
            f.write("va\tkind\tmangled\tdemangled\n")
            seen = set()
            for rva, ename in entries:
                if rva not in seen:
                    seen.add(rva)
                    f.write("%08X\tfunc\t%s\t\n" % (pe.image_base + rva, ename))
        with open(os.path.join(sym, "functions.tsv"), "w") as f:
            f.write("entry\tmin\tmax\tchunks\tthunk\tnoreturn\tcallconv\tname\n")
        tables = pe.jump_tables()
        with open(os.path.join(sym, "jumptables.tsv"), "w") as f:
            f.write("jmp\ttargets\n")
            for jmp in sorted(tables):
                f.write("%08X\t%s\n" % (jmp, ",".join("%08X" % t for t in tables[jmp])))
        m["sym"] = sym
        log("%s (%s): %08X-%08X%s%s" % (
            m["rel"], "mod" if m["is_root"] else "needed by a mod", m["base"],
            m["base"] + pe.size_of_image,
            "" if orig_base == m["base"] else ", moved from %08X" % orig_base,
            ", static TLS" if m["tls"] else ""))

    with open(os.path.join(out, "gamedata", BACKUP_DIR, "manifest.json"), "w") as f:
        json.dump({"files": {modules[n]["rel"]: {"original": modules[n]["original"],
                                                 "prepared": modules[n]["prepared"]}
                             for n in order}}, f, indent=1, sort_keys=True)

    with open(os.path.join(out, "lift.args"), "w") as f:
        for name in order:
            f.write("--module\n%s\n--symbols\n%s\n" % (modules[name]["lift"], modules[name]["sym"]))

    def cstr(s):
        return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'

    lines = ["// Generated by macIV tools/asi/asi_prepare.py. Do not edit.",
             "// {guest path, base, load at start, size, SHA-256,",
             "//  static TLS: template start, end, index VA, zero fill}"]
    for name in order:
        m = modules[name]
        t = m["tls"] or {"raw_start": 0, "raw_end": 0, "index_va": 0, "zero_fill": 0}
        lines.append("{%s, 0x%08Xu, %s, %du, \"%s\", 0x%08Xu, 0x%08Xu, 0x%08Xu, %du}," % (
            cstr(m["rel"].replace("/", "\\")), m["base"], "true" if m["is_root"] else "false",
            m["size"], m["prepared"], t["raw_start"], t["raw_end"], t["index_va"], t["zero_fill"]))
    with open(os.path.join(out, "asi_config.inc"), "w") as f:
        f.write("\n".join(lines) + "\n")

    print("asi_prepare: %d module(s) ready, %d of them mods" % (
        len(order), sum(1 for n in order if modules[n]["is_root"])))
    return finish(0)


if __name__ == "__main__":
    sys.exit(main())
