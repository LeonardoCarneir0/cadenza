#!/usr/bin/env python3
"""
ios4ld - a tiny Mach-O (ARMv6 / ARMv7, 32 bit) executable linker + ad-hoc code signer.

Why this exists: the Theos install on this machine has no iOS linker (ld64) and
the only Mach-O linker around (Android's LLD 9) cannot link ARM ObjC objects.
This tool links exactly what a plain Objective-C iPhoneOS 4.x application needs:

  * MH_OBJECT inputs (armv6 or armv7, ARM mode, no movw/movt: clang -marm -mno-movt)
  * dylib / framework inputs from the SDK (thin slice is picked from fat files)
  * non-lazy binding only (dyld compressed LINKEDIT, bind/rebase opcodes)
  * stubs for BR24 calls into dylibs, LC_UNIXTHREAD entry, ad-hoc code signature

It is NOT a general linker: no C++ coalescing, no dead stripping, no archives.
"""
import hashlib, os, struct, sys, uuid

CPU_TYPE_ARM = 12
CPU_SUBTYPE_V6 = 6
CPU_SUBTYPE_V7 = 9
CPU_SUBTYPE_V7S = 11
ARCH_SUBTYPES = {"armv6": CPU_SUBTYPE_V6, "armv7": CPU_SUBTYPE_V7, "armv7s": CPU_SUBTYPE_V7S}
TARGET_SUBTYPE = CPU_SUBTYPE_V6     # which slice / subtype we are linking for (see set_arch)
BASE = 0x1000
PAGE = 0x1000

# section types
S_REGULAR, S_ZEROFILL, S_CSTRING_LITERALS = 0, 1, 2
S_NON_LAZY_SYMBOL_POINTERS, S_LAZY_SYMBOL_POINTERS, S_SYMBOL_STUBS = 6, 7, 8
S_ATTR_PURE_INSTRUCTIONS, S_ATTR_SOME_INSTRUCTIONS = 0x80000000, 0x00000400

N_EXT, N_TYPE, N_UNDF, N_ABS, N_SECT = 0x01, 0x0E, 0x00, 0x02, 0x0E
N_WEAK_REF = 0x40
N_WEAK_DEF = 0x80

INDIRECT_LOCAL, INDIRECT_ABS = 0x80000000, 0x40000000

LC_SEGMENT, LC_SYMTAB, LC_DYSYMTAB, LC_LOAD_DYLIB, LC_ID_DYLIB = 1, 2, 0xB, 0xC, 0xD
LC_LOAD_DYLINKER, LC_UUID, LC_UNIXTHREAD, LC_MAIN = 0xE, 0x1B, 5, 0x80000028
LC_DYLD_INFO_ONLY, LC_VERSION_MIN_IPHONEOS, LC_CODE_SIGNATURE = 0x80000022, 0x25, 0x1D
LC_REEXPORT_DYLIB = 0x8000001F


class LinkError(Exception):
    pass


def cstr(b):
    i = b.find(b"\0")
    return (b if i < 0 else b[:i]).decode("latin-1")


def align_up(v, a):
    return (v + a - 1) // a * a


def uleb(v):
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def sleb(v):
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and not b & 0x40) or (v == -1 and b & 0x40):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


# --------------------------------------------------------------------------- fat / thin

def read_file(path):
    """Read a file; the SDK on this machine has symlinks flattened into tiny text files."""
    for _ in range(8):
        d = open(path, "rb").read()
        if len(d) < 256 and d[:4] not in (b"\xca\xfe\xba\xbe", b"\xce\xfa\xed\xfe"):
            tgt = d.decode("latin-1").strip()
            path = tgt if tgt.startswith("/") and os.path.exists(tgt) else os.path.join(os.path.dirname(path), tgt)
            continue
        return d, path
    raise LinkError("symlink loop at " + path)

def set_arch(arch):
    global TARGET_SUBTYPE
    if arch not in ARCH_SUBTYPES:
        raise LinkError("unsupported architecture %s (have: %s)" % (arch, ", ".join(sorted(ARCH_SUBTYPES))))
    TARGET_SUBTYPE = ARCH_SUBTYPES[arch]


def fat_slices(data):
    """[(cputype, subtype, offset, size, align)] of a fat file, or None for a thin one."""
    if struct.unpack(">I", data[:4])[0] != 0xCAFEBABE:
        return None
    n = struct.unpack(">I", data[4:8])[0]
    out = []
    for i in range(n):
        ct, st, off, size, al = struct.unpack(">iiIII", data[8 + 20 * i:28 + 20 * i])
        out.append((ct, st & 0xFFFFFF, off, size, al))
    return out


def thin_slice(data, want_subtypes=None):
    if want_subtypes is None:
        want_subtypes = (TARGET_SUBTYPE, CPU_SUBTYPE_V7) if TARGET_SUBTYPE == CPU_SUBTYPE_V7S else (TARGET_SUBTYPE,)
    sl = fat_slices(data)
    if sl is not None:
        for want in want_subtypes:
            for ct, st, off, size, al in sl:
                if ct == CPU_TYPE_ARM and st == want:
                    return data[off:off + size]
        raise LinkError("no slice for cpu subtype %d in fat file" % want_subtypes[0])
    return data


# --------------------------------------------------------------------------- parsing

class Section:
    pass


class Sym:
    __slots__ = ("name", "type", "sect", "desc", "value", "obj", "idx")


class ObjFile:
    def __init__(self, path, data):
        self.path = path
        data = thin_slice(data)
        self.data = data
        magic, cpu, sub, ftype, ncmds, szcmds, flags = struct.unpack("<IiiIIII", data[:28])
        if magic != 0xFEEDFACE or cpu != CPU_TYPE_ARM:
            raise LinkError("%s: not an ARM 32-bit Mach-O" % path)
        if sub not in (0, TARGET_SUBTYPE):
            raise LinkError("%s: object is for cpu subtype %d, linking subtype %d" % (path, sub, TARGET_SUBTYPE))
        if ftype != 1:
            raise LinkError("%s: not a relocatable object" % path)
        self.sections = []
        symoff = nsyms = stroff = strsize = 0
        indoff = nind = 0
        off = 28
        for _ in range(ncmds):
            cmd, size = struct.unpack("<II", data[off:off + 8])
            if cmd == LC_SEGMENT:
                nsects = struct.unpack("<I", data[off + 48:off + 52])[0]
                for i in range(nsects):
                    so = off + 56 + 68 * i
                    sn, sg = data[so:so + 16], data[so + 16:so + 32]
                    addr, ssize, soff, salign, reloff, nreloc, sflags, r1, r2 = struct.unpack(
                        "<IIIIIIIII", data[so + 32:so + 68])
                    s = Section()
                    s.segname, s.sectname = cstr(sg), cstr(sn)
                    s.addr, s.size, s.align, s.flags = addr, ssize, salign, sflags
                    s.reserved1, s.reserved2 = r1, r2
                    s.type = sflags & 0xFF
                    s.obj = self
                    s.index = len(self.sections)  # 0-based
                    if s.type == S_ZEROFILL:
                        s.content = None
                    else:
                        s.content = bytearray(data[soff:soff + ssize])
                    s.relocs = []
                    for r in range(nreloc):
                        w0, w1 = struct.unpack("<II", data[reloff + 8 * r:reloff + 8 * r + 8])
                        s.relocs.append((w0, w1))
                    self.sections.append(s)
            elif cmd == LC_SYMTAB:
                symoff, nsyms, stroff, strsize = struct.unpack("<IIII", data[off + 8:off + 24])
            elif cmd == LC_DYSYMTAB:
                v = struct.unpack("<18I", data[off + 8:off + 80])
                indoff, nind = v[12], v[13]
            off += size
        strtab = data[stroff:stroff + strsize]
        self.syms = []
        for i in range(nsyms):
            strx, ntype, nsect, ndesc, nvalue = struct.unpack("<IBBhI", data[symoff + 12 * i:symoff + 12 * i + 12])
            s = Sym()
            s.name = cstr(strtab[strx:strtab.find(b"\0", strx)]) if strx else ""
            s.type, s.sect, s.desc, s.value, s.obj, s.idx = ntype, nsect, ndesc, nvalue, self, i
            self.syms.append(s)
        self.indirect = list(struct.unpack("<%dI" % nind, data[indoff:indoff + 4 * nind])) if nind else []
        # old-address -> section lookup
        self.by_addr = sorted((s for s in self.sections if s.size), key=lambda s: s.addr)

    def section_for_old_addr(self, a):
        for s in self.by_addr:
            if s.addr <= a < s.addr + s.size:
                return s
        for s in self.by_addr:  # one-past-the-end labels
            if s.addr <= a <= s.addr + s.size:
                return s
        raise LinkError("%s: address 0x%x not inside any section" % (self.path, a))


class Dylib:
    def __init__(self, path, data, sdk):
        data = thin_slice(data)
        magic, cpu, sub, ftype, ncmds, szcmds, flags = struct.unpack("<IiiIIII", data[:28])
        if magic != 0xFEEDFACE or ftype != 6:
            raise LinkError("%s: not an ARM dylib" % path)
        self.path = path
        self.reexports = []
        self.exports = {}
        symoff = nsyms = stroff = strsize = 0
        off = 28
        self.install_name, self.cur, self.compat = None, 0x10000, 0x10000
        for _ in range(ncmds):
            cmd, size = struct.unpack("<II", data[off:off + 8])
            if cmd == LC_ID_DYLIB:
                nameoff, ts, cur, compat = struct.unpack("<IIII", data[off + 8:off + 24])
                self.install_name = cstr(data[off + nameoff:off + size])
                self.cur, self.compat = cur, compat
            elif cmd == LC_REEXPORT_DYLIB:
                nameoff = struct.unpack("<I", data[off + 8:off + 12])[0]
                self.reexports.append(cstr(data[off + nameoff:off + size]))
            elif cmd == LC_SYMTAB:
                symoff, nsyms, stroff, strsize = struct.unpack("<IIII", data[off + 8:off + 24])
            off += size
        strtab = data[stroff:stroff + strsize]
        ex = self.exports
        for strx, ntype, nsect, ndesc, nvalue in struct.iter_unpack("<IBBhI", data[symoff:symoff + 12 * nsyms]):
            if ntype & 0xE0:
                continue
            if (ntype & N_EXT) and (ntype & N_TYPE) in (N_SECT, 0x0A, N_ABS):
                e = strtab.find(b"\0", strx)
                ex[strtab[strx:e].decode("latin-1")] = ndesc
        self.sdk = sdk
        self._loaded_reexports = None

    def reexport_dylibs(self, cache):
        if self._loaded_reexports is None:
            self._loaded_reexports = []
            for inst in self.reexports:
                p = self.sdk + inst
                if p not in cache:
                    if not os.path.exists(p):
                        cache[p] = None
                    else:
                        cache[p] = Dylib(p, read_file(p)[0], self.sdk)
                if cache[p]:
                    self._loaded_reexports.append(cache[p])
        return self._loaded_reexports

    def provides(self, name, cache, seen=None):
        if name in self.exports:
            return True
        for d in self.reexport_dylibs(cache):
            if d.provides(name, cache):
                return True
        return False


# --------------------------------------------------------------------------- output model

class OutSec:
    def __init__(self, seg, name):
        self.seg, self.name = seg, name
        self.parts = []  # (Section, offset)
        self.size = 0
        self.align = 0
        self.flags = 0
        self.reserved1 = 0
        self.reserved2 = 0
        self.data = None
        self.addr = 0
        self.offset = 0

    @property
    def type(self):
        return self.flags & 0xFF


TEXT_ORDER = ["__text", "__symbol_stub4", "__stub_helper", "__cstring", "__const", "__literal4",
              "__literal8", "__objc_classname", "__objc_methname", "__objc_methtype"]
DATA_ORDER = ["__nl_symbol_ptr", "__la_symbol_ptr", "__const", "__cfstring", "__objc_classlist",
              "__objc_catlist", "__objc_protolist", "__objc_imageinfo", "__objc_const",
              "__objc_selrefs", "__objc_protorefs", "__objc_classrefs", "__objc_superrefs",
              "__objc_data", "__data", "__program_vars"]


class Linker:
    def __init__(self, sdk, verbose=False):
        self.sdk = sdk
        self.verbose = verbose
        self.objs = []
        self.dylibs = []          # direct dylibs, order = ordinal
        self.dylib_cache = {}
        self.min_version = 0x00040000
        self.sdk_version = 0x00040300
        self.ident = "a.out"
        self.pie = False

    # ---- inputs
    def add_object(self, path):
        self.objs.append(ObjFile(path, read_file(path)[0]))

    def add_object_bytes(self, name, data):
        self.objs.append(ObjFile(name, data))

    def add_dylib(self, path):
        data, path = read_file(path)
        for d in self.dylibs:
            if d.path == path:
                return
        if path not in self.dylib_cache:
            self.dylib_cache[path] = Dylib(path, data, self.sdk)
        self.dylibs.append(self.dylib_cache[path])

    # ---- main entry
    def link(self, out_path, entry=None):
        if entry is None:
            entry = "_main" if self.pie else "start"
        self.layout_sections()
        self.collect_symbols()
        self.build_output(out_path, entry)

    # ---- section merging
    def layout_sections(self):
        merged = {}
        order = []
        for o in self.objs:
            for s in o.sections:
                if s.segname in ("__LD", "__DWARF") or (s.size == 0 and s.type != S_ZEROFILL and False):
                    s.out = None
                    continue
                key = (s.segname, s.sectname)
                if key not in merged:
                    os_ = OutSec(*key)
                    os_.flags = s.flags
                    merged[key] = os_
                    order.append(os_)
                os_ = merged[key]
                if key == ("__DATA", "__objc_imageinfo") and os_.parts:
                    # ld64 merges image info; keep first
                    s.out, s.out_off = os_, 0
                    os_.parts.append((s, 0))
                    continue
                al = 1 << s.align
                off = align_up(os_.size, al)
                os_.parts.append((s, off))
                s.out, s.out_off = os_, off
                os_.size = off + s.size
                os_.align = max(os_.align, s.align)
        self.merged = merged
        self.order = order

    def build_segments(self):
        """Order sections into TEXT / DATA, create synthesized sections, assign addresses."""
        text, data = [], []
        for os_ in self.order:
            if os_.seg == "__TEXT":
                text.append(os_)
            elif os_.seg == "__DATA":
                data.append(os_)
            else:
                raise LinkError("unsupported segment %s,%s" % (os_.seg, os_.name))

        def rank(lst):
            def k(o):
                return (lst.index(o.name) if o.name in lst else len(lst), self.order.index(o))
            return k

        text.sort(key=rank(TEXT_ORDER))
        zerofill = [o for o in data if o.type == S_ZEROFILL]
        data = [o for o in data if o.type != S_ZEROFILL]
        data.sort(key=rank(DATA_ORDER))
        return text, data, zerofill

    # ---- symbols
    def collect_symbols(self):
        self.globals = {}   # name -> (obj, Sym)
        for o in self.objs:
            for s in o.syms:
                if s.type & 0xE0:
                    continue
                t = s.type & N_TYPE
                if (s.type & N_EXT) and t == N_SECT:
                    if s.name in self.globals and self.globals[s.name][1].obj is not o:
                        prev = self.globals[s.name][1]
                        if (s.desc & N_WEAK_DEF) or (prev.desc & N_WEAK_DEF):
                            continue   # weak definition (e.g. ObjC protocol metadata): first one wins
                        raise LinkError("duplicate symbol %s (%s and %s)" % (s.name, o.path, prev.obj.path))
                    self.globals[s.name] = (o, s)
                elif (s.type & N_EXT) and t == N_UNDF and s.value:
                    raise LinkError("%s: common symbol %s; compile with -fno-common" % (o.path, s.name))

    # ---- everything else
    def build_output(self, out_path, entry):
        text, data, zerofill = self.build_segments()

        # ---- pass 1: find which undefined symbols need stubs / pointers so sizes are known
        imports = {}          # name -> ordinal ; ordered
        weak_imports = set()
        stub_syms = []        # names needing a stub
        nl_entries = []       # (obj, section, index, symname)  from object nl_symbol_ptr sections

        def resolve_import(name, weak=False):
            if name in imports:
                if not weak:
                    weak_imports.discard(name)
                return imports[name]
            # prefer the dylib that defines the symbol itself (what ld64 does), then re-exports
            for direct in (True, False):
                for i, d in enumerate(self.dylibs):
                    if (name in d.exports) if direct else d.provides(name, self.dylib_cache):
                        imports[name] = i + 1
                        if weak:
                            weak_imports.add(name)
                        return i + 1
            raise LinkError("undefined symbol: %s" % name)

        synth = {"__mh_execute_header": None, "___dso_handle": None}

        def is_defined(name):
            return name in self.globals or name in synth

        for o in self.objs:
            for sec in o.sections:
                if sec.out is None:
                    continue
                if sec.type == S_NON_LAZY_SYMBOL_POINTERS:
                    for i in range(sec.size // 4):
                        ind = o.indirect[sec.reserved1 + i]
                        if ind in (INDIRECT_LOCAL, INDIRECT_ABS, INDIRECT_LOCAL | INDIRECT_ABS):
                            continue
                        nm = o.syms[ind].name
                        if not is_defined(nm):
                            resolve_import(nm, bool(o.syms[ind].desc & N_WEAK_REF))
                for (w0, w1) in sec.relocs:
                    if w0 & 0x80000000:
                        continue
                    symnum, pcrel, length, ext, rtype = (w1 & 0xFFFFFF, (w1 >> 24) & 1, (w1 >> 25) & 3, (w1 >> 27) & 1, (w1 >> 28) & 0xF)
                    if not ext:
                        continue
                    sym = o.syms[symnum]
                    if is_defined(sym.name):
                        continue
                    if (sym.type & N_TYPE) == N_SECT:
                        continue
                    resolve_import(sym.name, bool(sym.desc & N_WEAK_REF))
                    if rtype == 5 and sym.name not in stub_syms:  # BR24
                        stub_syms.append(sym.name)

        seg_base = 0x4000 if self.pie else BASE
        seg_page = 0x4000 if self.pie else PAGE
        stub_entsize = 16 if self.pie else 12

        # ---- synthesized sections
        stub_sec = None
        if stub_syms:
            stub_sec = OutSec("__TEXT", "__picsymbolstub4" if self.pie else "__symbol_stub4")
            stub_sec.flags = S_SYMBOL_STUBS | S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS
            stub_sec.size = stub_entsize * len(stub_syms)
            stub_sec.align = 2
            stub_sec.reserved2 = stub_entsize
            idx = [i for i, o in enumerate(text) if o.name == "__text"]
            text.insert(idx[0] + 1 if idx else 0, stub_sec)

        # non-lazy pointer section: object entries first, then one slot per stub
        nl = self.merged.get(("__DATA", "__nl_symbol_ptr"))
        if stub_syms or nl:
            if nl is None:
                nl = OutSec("__DATA", "__nl_symbol_ptr")
                nl.flags = S_NON_LAZY_SYMBOL_POINTERS
                nl.align = 2
                data.insert(0, nl)
            stub_ptr_base = align_up(nl.size, 4)
            nl.size = stub_ptr_base + 4 * len(stub_syms)
            nl.align = max(nl.align, 2)

        # ---- assign addresses
        # header + load commands size
        ndylibs = len(self.dylibs)
        # exact computation instead of guessing:
        dyld_name = b"/usr/lib/dyld\0"
        dylinker_size = align_up(12 + len(dyld_name), 4)
        dylib_cmds = []
        for d in self.dylibs:
            nm = d.install_name.encode() + b"\0"
            dylib_cmds.append((d, 24 + align_up(len(nm), 4)))
        entry_cmd_size = 24 if self.pie else 84
        sizeofcmds = (56 + (56 + 68 * len(text)) + (56 + 68 * (len(data) + len(zerofill))) + 56 +
                      48 + 24 + 80 + dylinker_size + 24 + 16 + entry_cmd_size + 16 + sum(s for _, s in dylib_cmds))
        ncmds = 4 + 8 + len(dylib_cmds) - 0
        header_size = 28 + sizeofcmds

        addr = seg_base
        fileoff = 0
        text_start_off = header_size
        cur = seg_base + header_size
        for o in text:
            cur = align_up(cur, 1 << o.align)
            o.addr = cur
            o.offset = cur - seg_base
            cur += o.size
        text_end = cur
        text_filesize = align_up(text_end - seg_base, seg_page)
        text_vmsize = text_filesize

        data_vmaddr = seg_base + text_vmsize
        cur = data_vmaddr
        data_fileoff = text_filesize
        for o in data:
            cur = align_up(cur, 1 << o.align)
            o.addr = cur
            o.offset = data_fileoff + (cur - data_vmaddr)
            cur += o.size
        data_file_end = cur
        for o in zerofill:
            cur = align_up(cur, 1 << o.align)
            o.addr = cur
            o.offset = 0
            cur += o.size
        data_vmsize = align_up(cur - data_vmaddr, seg_page)
        data_filesize = align_up(data_file_end - data_vmaddr, seg_page) if data else 0
        if data_filesize > data_vmsize:
            data_vmsize = data_filesize

        # ---- build section contents
        for o in text + data:
            o.data = bytearray(o.size)
            for (s, off) in o.parts:
                if s.content is not None and not (o.name == "__objc_imageinfo" and off == 0 and o.parts[0][0] is not s):
                    o.data[off:off + s.size] = s.content
        # (for merged imageinfo the later parts share offset 0 and are skipped above)

        all_secs = text + data + zerofill

        def new_addr_of_old(o, a):
            s = o.section_for_old_addr(a)
            return s.out.addr + s.out_off + (a - s.addr)

        def sym_addr(sym):
            """new address of a defined symbol (N_SECT) in its object."""
            s = sym.obj.sections[sym.sect - 1]
            return s.out.addr + s.out_off + (sym.value - s.addr)

        def global_addr(name):
            if name == "__mh_execute_header" or name == "___dso_handle":
                return seg_base
            o, sym = self.globals[name]
            return sym_addr(sym)

        # stub addresses
        stub_addr = {}
        stub_ptr_addr = {}
        if stub_sec:
            for i, nm in enumerate(stub_syms):
                sb = stub_sec.addr + stub_entsize * i
                stub_addr[nm] = sb
                stub_ptr_addr[nm] = nl.addr + stub_ptr_base + 4 * i
                p = stub_ptr_addr[nm]
                if self.pie:
                    rel = (p - (sb + 12)) & 0xFFFFFFFF
                    code = struct.pack("<IIII", 0xE59FC004, 0xE08FC00C, 0xE59CF000, rel)
                else:
                    code = struct.pack("<III", 0xE59FC000, 0xE59CF000, p)
                stub_sec.data[stub_entsize * i:stub_entsize * (i + 1)] = code

        binds = []     # (addr, name, addend)
        rebases = []   # addr

        for nm in stub_syms:
            binds.append((stub_ptr_addr[nm], nm, 0))

        def data_seg_of(addr):
            for o in data + zerofill:
                if o.addr <= addr < o.addr + max(o.size, 1):
                    return True
            return False

        def in_text(addr):
            return seg_base <= addr < seg_base + text_vmsize

        # ---- non-lazy pointers from objects
        for o in self.objs:
            for sec in o.sections:
                if sec.out is None or sec.type != S_NON_LAZY_SYMBOL_POINTERS:
                    continue
                for i in range(sec.size // 4):
                    ind = o.indirect[sec.reserved1 + i]
                    loc = sec.out.addr + sec.out_off + 4 * i
                    pos = sec.out_off + 4 * i
                    if ind & (INDIRECT_LOCAL | INDIRECT_ABS):
                        continue  # content is fixed by relocations (rare)
                    nm = o.syms[ind].name
                    if is_defined(nm):
                        struct.pack_into("<I", sec.out.data, pos, global_addr(nm))
                        rebases.append(loc)
                    else:
                        binds.append((loc, nm, 0))

        # ---- relocations
        for o in self.objs:
            for sec in o.sections:
                if sec.out is None or not sec.relocs:
                    continue
                buf = sec.out.data
                relocs = sec.relocs
                i = 0
                while i < len(relocs):
                    w0, w1 = relocs[i]
                    i += 1
                    if w0 & 0x80000000:  # scattered
                        r_pcrel = (w0 >> 30) & 1
                        r_len = (w0 >> 28) & 3
                        r_type = (w0 >> 24) & 0xF
                        r_addr = w0 & 0xFFFFFF
                        r_value = w1
                        scattered = True
                    else:
                        r_addr = w0
                        symnum = w1 & 0xFFFFFF
                        r_pcrel = (w1 >> 24) & 1
                        r_len = (w1 >> 25) & 3
                        r_ext = (w1 >> 27) & 1
                        r_type = (w1 >> 28) & 0xF
                        scattered = False
                    pos = sec.out_off + r_addr
                    P_old = sec.addr + r_addr
                    P_new = sec.out.addr + pos
                    if r_len != 2:
                        raise LinkError("%s: unsupported reloc length %d in %s,%s" % (o.path, r_len, sec.segname, sec.sectname))
                    content = struct.unpack_from("<I", buf, pos)[0]

                    if r_type == 2 or r_type == 3:  # SECTDIFF / LOCAL_SECTDIFF
                        assert scattered, "non-scattered SECTDIFF"
                        pw0, pw1 = relocs[i]
                        i += 1
                        A_old, B_old = r_value, pw1
                        A_new = new_addr_of_old(o, A_old)
                        B_new = new_addr_of_old(o, B_old)
                        val = (content + (A_new - A_old) - (B_new - B_old)) & 0xFFFFFFFF
                        struct.pack_into("<I", buf, pos, val)
                    elif r_type == 5:  # BR24
                        imm = content & 0x00FFFFFF
                        if imm & 0x800000:
                            imm -= 0x1000000
                        d = imm * 4
                        if scattered:
                            target_old = P_old + 8 + d
                            target = new_addr_of_old(o, target_old)
                        elif r_ext:
                            sym = o.syms[symnum]
                            A = d + P_old + 8
                            if sym.name in stub_addr and not (is_defined(sym.name)):
                                base = stub_addr[sym.name]
                            elif is_defined(sym.name):
                                base = global_addr(sym.name)
                            elif (sym.type & N_TYPE) == N_SECT:
                                base = sym_addr(sym)
                            else:
                                raise LinkError("unresolved branch target %s" % sym.name)
                            target = base + A
                        else:
                            osec = o.sections[symnum - 1]
                            target_old = P_old + 8 + d
                            target = osec.out.addr + osec.out_off + (target_old - osec.addr)
                        disp = target - (P_new + 8)
                        if disp & 3 or not -(1 << 25) <= disp < (1 << 25):
                            raise LinkError("branch out of range / misaligned at %s+0x%x" % (sec.sectname, r_addr))
                        struct.pack_into("<I", buf, pos, (content & 0xFF000000) | ((disp >> 2) & 0xFFFFFF))
                    elif r_type == 0:  # VANILLA
                        if r_pcrel:
                            raise LinkError("%s: pcrel vanilla reloc unsupported" % o.path)
                        if scattered:
                            val = (content - r_value + new_addr_of_old(o, r_value)) & 0xFFFFFFFF
                            struct.pack_into("<I", buf, pos, val)
                            loc = P_new
                            self._note_abs(loc, rebases, in_text)
                        elif r_ext:
                            sym = o.syms[symnum]
                            nm = sym.name
                            loc = P_new
                            if is_defined(nm):
                                val = (global_addr(nm) + content) & 0xFFFFFFFF
                                struct.pack_into("<I", buf, pos, val)
                                self._note_abs(loc, rebases, in_text)
                            elif (sym.type & N_TYPE) == N_SECT:
                                val = (sym_addr(sym) + content) & 0xFFFFFFFF
                                struct.pack_into("<I", buf, pos, val)
                                self._note_abs(loc, rebases, in_text)
                            else:
                                if in_text(loc):
                                    raise LinkError("%s: text relocation against import %s (use -fPIC / indirection)" % (o.path, nm))
                                struct.pack_into("<I", buf, pos, 0)
                                binds.append((loc, nm, content))
                        else:
                            if symnum == 0xFFFFFF:  # R_ABS
                                continue
                            osec = o.sections[symnum - 1]
                            val = (content - osec.addr + osec.out.addr + osec.out_off) & 0xFFFFFFFF
                            struct.pack_into("<I", buf, pos, val)
                            self._note_abs(P_new, rebases, in_text)
                    else:
                        raise LinkError("%s: unsupported relocation type %d (%s,%s+0x%x)" % (o.path, r_type, sec.segname, sec.sectname, r_addr))

        # ---- entry point
        if entry not in self.globals:
            raise LinkError("entry symbol %s not found" % entry)
        entry_addr = global_addr(entry)

        # ---- LINKEDIT
        seg_index = {"__TEXT": 1, "__DATA": 2}
        data_seg_base = data_vmaddr

        def seg_off(addr):
            if in_text(addr):
                return 1, addr - seg_base
            return 2, addr - data_vmaddr

        # rebase opcodes
        rb = bytearray()
        rebases = sorted(set(rebases))
        rb.append(0x10 | 1)  # SET_TYPE_IMM pointer
        k = 0
        while k < len(rebases):
            a = rebases[k]
            run = 1
            while k + run < len(rebases) and rebases[k + run] == a + 4 * run and seg_off(rebases[k + run])[0] == seg_off(a)[0]:
                run += 1
            sg, off = seg_off(a)
            rb.append(0x20 | sg)
            rb += uleb(off)
            if run < 16:
                rb.append(0x50 | run)
            else:
                rb.append(0x60)
                rb += uleb(run)
            k += run
        rb.append(0)
        while len(rb) % 4:
            rb.append(0)

        # bind opcodes
        bb = bytearray()
        cur_key = None
        for (loc, nm, addend) in sorted(binds, key=lambda b: (b[1], b[2], b[0])):
            ordinal = imports[nm] if nm in imports else resolve_import(nm)
            key = (nm, addend, ordinal)
            if key != cur_key:
                if ordinal <= 15:
                    bb.append(0x10 | ordinal)
                else:
                    bb.append(0x20)
                    bb += uleb(ordinal)
                bb.append(0x40 | (1 if nm in weak_imports else 0))
                bb += nm.encode() + b"\0"
                bb.append(0x50 | 1)
                bb.append(0x60)
                bb += sleb(addend)
                cur_key = key
            sg, off = seg_off(loc)
            bb.append(0x70 | sg)
            bb += uleb(off)
            bb.append(0x90)
        bb.append(0)
        while len(bb) % 4:
            bb.append(0)

        # symbol table
        strtab = bytearray(b"\0")

        def add_str(s):
            off = len(strtab)
            strtab.extend(s.encode() + b"\0")
            return off

        extdefs = [("__mh_execute_header", 0x0F, 1, 0x10, seg_base)]
        for nm in sorted(self.globals):
            o_, sym = self.globals[nm]
            sect_idx = 0
            a = sym_addr(sym)
            # find output section ordinal (1-based over all_secs)
            tgt = o_.sections[sym.sect - 1].out
            sect_idx = all_secs.index(tgt) + 1 if tgt in all_secs else 1
            extdefs.append((nm, 0x0F, sect_idx, 0, a))
        undefs = sorted(imports, key=lambda n: (imports[n], n))
        nl_syms = []
        sym_index_of = {}
        for e in extdefs:
            nl_syms.append((add_str(e[0]), e[1], e[2], e[3], e[4]))
        for nm in undefs:
            sym_index_of[nm] = len(nl_syms)
            desc = (imports[nm] << 8) | (0x40 if nm in weak_imports else 0)
            nl_syms.append((add_str(nm), 0x01, 0, desc, 0))
        nsyms = len(nl_syms)
        symtab = b"".join(struct.pack("<IBBhI", *s) for s in nl_syms)
        while len(strtab) % 4:
            strtab.append(0)

        # indirect symbol table: stubs first, then nl pointer slots
        indirect = []
        stub_sec_reserved1 = 0
        for nm in stub_syms:
            indirect.append(sym_index_of[nm])
        nl_reserved1 = len(indirect)
        # nl pointers: objects' entries (in merged order) then stub ptrs
        if nl:
            for (s, off) in nl.parts:
                if s.type != S_NON_LAZY_SYMBOL_POINTERS:
                    continue
                for i in range(s.size // 4):
                    ind = s.obj.indirect[s.reserved1 + i]
                    if ind & (INDIRECT_LOCAL | INDIRECT_ABS):
                        indirect.append(ind)
                        continue
                    nm = s.obj.syms[ind].name
                    indirect.append(sym_index_of[nm] if nm in sym_index_of else INDIRECT_LOCAL)
            for nm in stub_syms:
                indirect.append(sym_index_of[nm])
            nl.reserved1 = nl_reserved1
        if stub_sec:
            stub_sec.reserved1 = 0
        indirect_bytes = struct.pack("<%dI" % len(indirect), *indirect)

        # ---- layout LINKEDIT
        le_off = data_fileoff + data_filesize
        p = le_off
        rebase_off = p; p += len(rb)
        bind_off = p; p += len(bb)
        p = align_up(p, 4)
        symoff = p; p += len(symtab)
        indoff = p; p += len(indirect_bytes)
        stroff = p; p += len(strtab)
        sig_off = align_up(p, 16)
        sig_size = self._signature_size(sig_off)
        le_end = sig_off + sig_size
        le_vmaddr = data_vmaddr + data_vmsize
        le_vmsize = align_up(le_end - le_off, seg_page)

        # ---- load commands
        def segcmd(name, vmaddr, vmsize, foff, fsize, maxp, initp, secs):
            b = struct.pack("<II16sIIIIIIII", LC_SEGMENT, 56 + 68 * len(secs), name.encode(), vmaddr, vmsize, foff, fsize, maxp, initp, len(secs), 0)
            for o in secs:
                b += struct.pack("<16s16sIIIIIIIII", o.name.encode(), o.seg.encode(), o.addr, o.size, o.offset if o.type != S_ZEROFILL else 0,
                                 o.align, 0, 0, o.flags, o.reserved1, o.reserved2)
            return b

        cmds = []
        cmds.append(segcmd("__PAGEZERO", 0, seg_base, 0, 0, 0, 0, []))
        cmds.append(segcmd("__TEXT", seg_base, text_vmsize, 0, text_filesize, 7, 5, text))
        cmds.append(segcmd("__DATA", data_vmaddr, data_vmsize, data_fileoff, data_filesize, 7, 3, data + zerofill))
        cmds.append(segcmd("__LINKEDIT", le_vmaddr, le_vmsize, le_off, le_end - le_off, 7, 1, []))
        cmds.append(struct.pack("<IIIIIIIIIIII", LC_DYLD_INFO_ONLY, 48, rebase_off, len(rb), bind_off, len(bb), 0, 0, 0, 0, 0, 0))
        cmds.append(struct.pack("<IIIIII", LC_SYMTAB, 24, symoff, nsyms, stroff, len(strtab)))
        ndef = len(extdefs)
        cmds.append(struct.pack("<II18I", LC_DYSYMTAB, 80,
                                0, 0, 0, ndef, ndef, len(undefs), 0, 0, 0, 0, 0, 0, indoff, len(indirect), 0, 0, 0, 0))
        cmds.append(struct.pack("<III", LC_LOAD_DYLINKER, dylinker_size, 12) + dyld_name.ljust(dylinker_size - 12, b"\0"))
        cmds.append(struct.pack("<II", LC_UUID, 24) + uuid.uuid4().bytes)
        cmds.append(struct.pack("<IIII", LC_VERSION_MIN_IPHONEOS, 16, self.min_version, self.sdk_version))
        if self.pie:
            cmds.append(struct.pack("<IIQQ", LC_MAIN, 24, entry_addr - seg_base, 0))
        else:
            regs = [0] * 17
            regs[15] = entry_addr
            cmds.append(struct.pack("<IIII17I", LC_UNIXTHREAD, 84, 1, 17, *regs))
        for d, size in dylib_cmds:
            nm = d.install_name.encode() + b"\0"
            cmds.append(struct.pack("<IIIIII", LC_LOAD_DYLIB, size, 24, 2, d.cur, d.compat) + nm.ljust(size - 24, b"\0"))
        cmds.append(struct.pack("<IIII", LC_CODE_SIGNATURE, 16, sig_off, sig_size))
        lc = b"".join(cmds)
        if len(lc) != sizeofcmds or len(cmds) != ncmds:
            raise LinkError("internal: load command size mismatch %d vs %d (%d/%d)" % (len(lc), sizeofcmds, len(cmds), ncmds))

        mh_flags = 0x200085 if self.pie else 0x85
        header = struct.pack("<IiiIIII", 0xFEEDFACE, CPU_TYPE_ARM, TARGET_SUBTYPE, 2, ncmds, sizeofcmds, mh_flags)

        # ---- write the file
        out = bytearray(le_off)
        out[0:28] = header
        out[28:28 + len(lc)] = lc
        for o in text + data:
            if o.type == S_ZEROFILL:
                continue
            out[o.offset:o.offset + o.size] = o.data
        out += rb + bb
        out += b"\0" * (symoff - len(out))
        out += symtab + indirect_bytes + strtab
        out += b"\0" * (sig_off - len(out))
        out += self._make_signature(bytes(out), sig_off)
        assert len(out) == le_end, (len(out), le_end)
        with open(out_path, "wb") as f:
            f.write(out)
        os.chmod(out_path, 0o755)

    def _note_abs(self, loc, rebases, in_text):
        # absolute pointers need a rebase entry in writable memory; text pointers are
        # position-dependent (non-PIE executable), nothing to record.
        if in_text(loc):
            if self.pie:
                raise LinkError("non-PIC absolute relocation in __TEXT at 0x%x (compile with -fPIC)" % loc)
            return
        rebases.append(loc)

    # ---- code signature (ad-hoc, SHA-1, same layout ldid -S produced in the iOS 4 era)
    def _signature_size(self, sig_off):
        return len(make_signature(b"\0" * sig_off, sig_off, self.ident))

    def _make_signature(self, filebytes, sig_off):
        return make_signature(filebytes, sig_off, self.ident)


def make_signature(filebytes, code_limit, ident, entitlements=None):
    """Build an embedded-signature SuperBlob over filebytes[:code_limit]."""
    ident_b = ident.encode() + b"\0"
    page = 4096
    ncode = (code_limit + page - 1) // page
    hashes = [hashlib.sha1(filebytes[i * page:min((i + 1) * page, code_limit)]).digest() for i in range(ncode)]
    req = struct.pack(">III", 0xFADE0C01, 12, 0)
    special = {2: hashlib.sha1(req).digest()}
    ents_blob = None
    if entitlements:
        ents_blob = struct.pack(">II", 0xFADE7171, 8 + len(entitlements)) + entitlements
        special[5] = hashlib.sha1(ents_blob).digest()
    nspecial = max(special) if special else 0
    cd_header = 44
    ident_off = cd_header
    hash_off = ident_off + len(ident_b) + nspecial * 20
    cd_len = hash_off + ncode * 20
    cd = struct.pack(">IIIIIIIII", 0xFADE0C02, cd_len, 0x20001, 0, hash_off, ident_off, nspecial, ncode, code_limit)
    cd += struct.pack(">BBBBI", 20, 1, 0, 12, 0)
    cd += ident_b
    for slot in range(nspecial, 0, -1):
        cd += special.get(slot, b"\0" * 20)
    cd += b"".join(hashes)
    assert len(cd) == cd_len
    blobs = [(0, cd), (2, req)]
    if ents_blob:
        blobs.append((5, ents_blob))
    count = len(blobs)
    off = 12 + 8 * count
    index = b""
    body = b""
    for typ, b in blobs:
        index += struct.pack(">II", typ, off + len(body))
        body += b
    total = off + len(body)
    return struct.pack(">III", 0xFADE0CC0, total, count) + index + body


# --------------------------------------------------------------------------- standalone signer

def _sign_thin(data, ident, entitlements):
    d = bytearray(data)
    magic, cpu, sub, ftype, ncmds, szcmds, flags = struct.unpack("<IiiIIII", d[:28])
    if magic != 0xFEEDFACE:
        raise LinkError("not a thin 32-bit Mach-O")
    off = 28
    sig_cmd = None
    linkedit = None
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", d[off:off + 8])
        if cmd == LC_CODE_SIGNATURE:
            sig_cmd = off
        if cmd == LC_SEGMENT and cstr(d[off + 8:off + 24]) == "__LINKEDIT":
            linkedit = off
        off += size
    if sig_cmd is None or linkedit is None:
        raise LinkError("no LC_CODE_SIGNATURE slot (link with ios4ld)")
    sig_off, sig_size = struct.unpack("<II", d[sig_cmd + 8:sig_cmd + 16])
    body = bytes(d[:sig_off])
    new = make_signature(body, sig_off, ident, entitlements)
    # the signature is the last thing in LINKEDIT; resize the segment & the command
    vmaddr, vmsize, fileoff, filesize = struct.unpack("<IIII", d[linkedit + 24:linkedit + 40])
    new_filesize = sig_off + len(new) - fileoff
    struct.pack_into("<I", d, linkedit + 36, new_filesize)
    struct.pack_into("<I", d, linkedit + 28, align_up(new_filesize, PAGE))
    struct.pack_into("<II", d, sig_cmd + 8, sig_off, len(new))
    body = bytes(d[:sig_off])
    new = make_signature(body, sig_off, ident, entitlements)
    return body + new


def make_fat(slices):
    """slices: [(cputype, subtype, thin bytes)] -> fat file bytes (each slice 16 KB aligned, like lipo)."""
    align = 14
    n = len(slices)
    off = align_up(8 + 20 * n, 1 << align)
    hdr = struct.pack(">II", 0xCAFEBABE, n)
    body = b""
    for ct, st, blob in slices:
        off = align_up(off, 1 << align)
        hdr += struct.pack(">iiIII", ct, st, off, len(blob), align)
        body += b"\0" * (off - 8 - 20 * n - len(body)) + blob
        off += len(blob)
    return hdr + body


def sign_in_place(path, ident=None, entitlements=None, ents_subtypes=None):
    """Re-sign an already linked executable (thin or fat; replaces existing signatures).
    entitlements go into every slice, or only into slices whose cpu subtype is in ents_subtypes."""
    d = open(path, "rb").read()
    ident = ident or os.path.basename(path)
    sl = fat_slices(d)
    if sl is None:
        sub = struct.unpack("<i", d[8:12])[0] & 0xFFFFFF
        use = entitlements if (ents_subtypes is None or sub in ents_subtypes) else None
        open(path, "wb").write(_sign_thin(d, ident, use))
        return
    out = []
    for ct, st, off, size, al in sl:
        use = entitlements if (ents_subtypes is None or st in ents_subtypes) else None
        out.append((ct, st, _sign_thin(d[off:off + size], ident, use)))
    open(path, "wb").write(make_fat(out))


# --------------------------------------------------------------------------- CLI

def main(argv):
    out = "a.out"
    sdk = os.environ.get("IOS4_SDK", "")
    objs, libs, frameworks, lpaths, fpaths = [], [], [], [], []
    ident = None
    minv = "4.0"
    nostd = False
    pie = False
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "-o":
            i += 1; out = argv[i]
        elif a in ("-syslibroot", "-isysroot"):
            i += 1; sdk = argv[i]
        elif a == "-framework":
            i += 1; frameworks.append(argv[i])
        elif a.startswith("-l"):
            libs.append(a[2:])
        elif a.startswith("-L"):
            lpaths.append(a[2:])
        elif a.startswith("-F"):
            fpaths.append(a[2:])
        elif a == "-ident":
            i += 1; ident = argv[i]
        elif a == "-min":
            i += 1; minv = argv[i]
        elif a == "-arch":
            i += 1; set_arch(argv[i])
        elif a == "-pie":
            pie = True
        elif a == "-nostdlib":
            nostd = True
        elif a.startswith("-"):
            pass
        else:
            objs.append(a)
        i += 1
    if not sdk:
        sys.exit("ios4ld: need -syslibroot SDK")
    lk = Linker(sdk)
    lk.pie = pie
    lk.ident = ident or os.path.basename(out)
    parts = [int(x) for x in minv.split(".")] + [0, 0]
    lk.min_version = (parts[0] << 16) | (parts[1] << 8) | parts[2]
    try:
        if not nostd and not pie:
            crt = "crt1.3.1.o" if (parts[0], parts[1]) >= (3, 1) else "crt1.o"
            data, p = read_file(os.path.join(sdk, "usr/lib", crt))
            lk.add_object_bytes(p, data)
        for o in objs:
            lk.add_object(o)
        if not nostd:
            for l in ("System", "objc", "gcc_s.1"):
                if l not in libs:
                    libs.append(l)
        for l in libs:
            found = None
            for d in lpaths + [sdk + "/usr/lib"]:
                for cand in ("lib%s.dylib" % l, "lib%s.A.dylib" % l, "lib%s.B.dylib" % l):
                    if os.path.exists(os.path.join(d, cand)):
                        found = os.path.join(d, cand)
                        break
                if found:
                    break
            if not found:
                raise LinkError("library not found: -l%s" % l)
            lk.add_dylib(found)
        for f in frameworks:
            found = None
            for d in fpaths + [sdk + "/System/Library/Frameworks"]:
                p = os.path.join(d, f + ".framework", f)
                if os.path.exists(p):
                    found = p
                    break
            if not found:
                raise LinkError("framework not found: %s" % f)
            lk.add_dylib(found)
        lk.link(out)
    except LinkError as e:
        sys.exit("ios4ld: error: %s" % e)


if __name__ == "__main__":
    main(sys.argv[1:])
