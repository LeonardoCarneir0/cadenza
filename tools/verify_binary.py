#!/usr/bin/env python3
"""Static sanity checks for a binary built by this toolchain (no device needed).

usage: verify_binary.py <Mach-O file> [armv6,armv7,arm64]   (thin or fat; optional list = exactly these slices expected)
Per slice: header, load-command layout, code-signature structure and every page hash (SHA-1 and SHA-256 directories).
arm64 slices additionally: PIE, LC_MAIN, 16 KB segment alignment, SHA-256 directory + DER entitlements present.
"""
import hashlib, os, struct, sys
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import ios4ld

ARCHS = {"armv6": (12, 6), "armv7": (12, 9), "armv7s": (12, 11), "arm64": (0x0100000C, 0)}
LC_SEGMENT_64, LC_MAIN, LC_LOAD_DYLIB = 0x19, 0x80000028, 0xC
HASHES = {1: hashlib.sha1, 2: hashlib.sha256}


def check_cd(cd, d, blobs, label):
    ok = True
    (m, l, ver, fl, hash_off, ident_off, nspecial, ncode, limit) = struct.unpack(">IIIIIIIII", cd[:36])
    hsize, htype, _, pagesize_log = struct.unpack(">BBBB", cd[36:40])
    if htype not in HASHES or HASHES[htype]().digest_size != hsize:
        print("  FAIL: %s: unknown hash type %d / size %d" % (label, htype, hsize)); return False
    h = HASHES[htype]
    page = 1 << pagesize_log
    bad = 0
    for i in range(ncode):
        want = cd[hash_off + hsize * i:hash_off + hsize * (i + 1)]
        if h(d[i * page:min((i + 1) * page, limit)]).digest() != want:
            bad += 1
    print("  %s: version %#x, %s, %d pages, %d bad hashes, ident %r" % (
        label, ver, "sha1" if htype == 1 else "sha256", ncode, bad, ios4ld.cstr(cd[ident_off:])))
    if bad:
        ok = False
    for slot in (2, 5, 7):
        if slot in blobs and slot <= nspecial:
            sh = cd[hash_off - hsize * slot:hash_off - hsize * (slot - 1)]
            if h(blobs[slot]).digest() != sh:
                print("  FAIL: %s: special slot %d hash mismatch" % (label, slot)); ok = False
    return ok, limit


def check_slice(name, d, arch=None):
    ok = True
    magic, cpu, sub, ftype, ncmds, szcmds, flags = struct.unpack("<IiiIIII", d[:28])
    is64 = magic == 0xFEEDFACF
    if magic not in (0xFEEDFACE, 0xFEEDFACF) or ftype != 2:
        print("%s: FAIL: not a Mach-O executable" % name); return False
    off = 32 if is64 else 28
    sig = None
    segs = []
    cmds = set()
    dylibs = []
    for _ in range(ncmds):
        cmd, size = struct.unpack("<II", d[off:off + 8])
        cmds.add(cmd)
        if cmd == ios4ld.LC_CODE_SIGNATURE:
            sig = struct.unpack("<II", d[off + 8:off + 16])
        if cmd == LC_LOAD_DYLIB:
            dylibs.append(ios4ld.cstr(d[off + 24:off + size]))
        if cmd == ios4ld.LC_SEGMENT:
            segs.append((ios4ld.cstr(d[off + 8:off + 24]),) + struct.unpack("<IIII", d[off + 24:off + 40]))
        if cmd == LC_SEGMENT_64:
            segs.append((ios4ld.cstr(d[off + 8:off + 24]),) + struct.unpack("<QQQQ", d[off + 24:off + 56]))
        off += size
    print("%s: magic %08x cpu %#x subtype %d filetype %d flags %#x, %d load commands, %d dylibs" % (
        name, magic, cpu & 0xFFFFFFFF, sub & 0xFFFFFF, ftype, flags, ncmds, len(dylibs)))
    needs_modern = is64 or (cpu == 12 and (sub & 0xFFFFFF) == 11)
    if needs_modern:
        if not flags & 0x200000:
            print("  FAIL: executable is not PIE"); ok = False
        if LC_MAIN not in cmds:
            print("  FAIL: no LC_MAIN"); ok = False
        for s in segs:
            if s[0] != "__PAGEZERO" and (s[1] % 0x4000 or s[3] % 0x4000):
                print("  FAIL: segment %s is not 16 KB aligned" % s[0]); ok = False
    le = [s for s in segs if s[0] == "__LINKEDIT"][0]
    if sig is None:
        print("  FAIL: no code signature"); return False
    sig_off, sig_size = sig
    if sig_off + sig_size != len(d) or le[3] + le[4] != len(d):
        print("  FAIL: signature / __LINKEDIT do not end at end of file (%d %d %d vs %d)" % (sig_off, sig_size, le[3] + le[4], len(d))); ok = False
    sb = d[sig_off:sig_off + sig_size]
    smagic, slen, count = struct.unpack(">III", sb[:12])
    if smagic != 0xFADE0CC0 or slen > len(sb) or sb[slen:].strip(b"\0"):   # real ldid pads the blob to 16 bytes
        print("  FAIL: bad SuperBlob header"); return False
    blobs = {}
    for i in range(count):
        t, o = struct.unpack(">II", sb[12 + 8 * i:20 + 8 * i])
        bm, bl = struct.unpack(">II", sb[o:o + 8])
        blobs[t] = sb[o:o + bl]
    if 0 not in blobs:
        print("  FAIL: no CodeDirectory"); return False
    r = check_cd(blobs[0], d, blobs, "CodeDirectory")
    if r is False or not r[0]:
        ok = False
    else:
        if r[1] != sig_off:
            print("  FAIL: code limit %d != signature offset %d" % (r[1], sig_off)); ok = False
    alts = [blobs[t] for t in sorted(blobs) if 0x1000 <= t < 0x1005]
    for k, cd in enumerate(alts):
        r = check_cd(cd, d, blobs, "alternate CodeDirectory %d" % k)
        if r is False or not r[0]:
            ok = False
    if needs_modern and not alts:
        print("  FAIL: slice has no SHA-256 code directory (iOS 10.3+ / 12+ wants one)"); ok = False
    if 5 in blobs and is64 and 7 not in blobs:
        print("  FAIL: arm64 slice has XML entitlements but no DER entitlements"); ok = False
    print("  entitlements: %s%s" % ("yes" if 5 in blobs else "no", " (+DER)" if 7 in blobs else ""))
    return ok


def main(path, want=None):
    d = open(path, "rb").read()
    sl = ios4ld.fat_slices(d)
    good = True
    have = sorted((ct & 0xFFFFFFFF, st) for ct, st, _, _, _ in sl) if sl else [
        (struct.unpack("<I", d[4:8])[0], struct.unpack("<i", d[8:12])[0] & 0xFFFFFF)]
    if want is not None and have != sorted(ARCHS[a] for a in want):
        print("FAIL: slices present %s, expected %s" % (have, want)); good = False
    if sl is None:
        good = check_slice(os.path.basename(path), d)
    else:
        for ct, st, off, size, al in sl:
            if off % (1 << al):
                print("FAIL: slice misaligned"); good = False
            good &= bool(check_slice("%s [cpu %#x subtype %d]" % (os.path.basename(path), ct & 0xFFFFFFFF, st), d[off:off + size]))
    print("OK" if good else "FAILED")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2].split(",") if len(sys.argv) > 2 else None))
