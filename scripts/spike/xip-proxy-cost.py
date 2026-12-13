#!/usr/bin/env python3
"""Proxy for testing-xip-cost.py when the .xip itself isn't on disk: price chunks from an installed Xcode.

usage: xip-proxy-cost.py --xcode /Applications/Xcode-27.2.0.app --index scripts/sdk-index/iphoneos-27.2.json
           (--calibrate <chunk id>... | --price <path relative to Xcode.app>...)

Apple's xip cpio is sorted by file basename (byte order, then full path): the index's 3,255
files have zero basename inversions in header order. So the stream can be rebuilt from an
installed Xcode with lstat sizes. The index's exact header offsets anchor it: a file's true
offset is its rebuilt offset minus the delta at the nearest anchor. Chunk bytes are then
rebuilt (odc headers, file data, a zero placeholder for later hardlinks) and compressed with
xz preset 6, which --calibrate checks against the index's real clen. Spike evidence only.
"""
from __future__ import annotations

import argparse
import bisect
import json
import lzma
import os
import posixpath as pp
import stat
import sys

CHUNK = 16 * 1024 * 1024
ODC = 76


def walk(xcode: str) -> list[tuple[str, int, int, int]]:
    out = [("Xcode.app", 0, 0, 1)]
    for dp, dns, fns in os.walk(xcode):
        rel = os.path.relpath(dp, xcode)
        for n in dns + fns:
            p = os.path.join(dp, n)
            st = os.lstat(p)
            name = "Xcode.app/" + (n if rel == "." else f"{rel}/{n}")
            size = (len(os.readlink(p).encode()) if stat.S_ISLNK(st.st_mode)
                    else 0 if stat.S_ISDIR(st.st_mode) else st.st_size)
            out.append((name, size, st.st_ino, st.st_nlink))
    return sorted(out, key=lambda e: (pp.basename(e[0]).encode(), e[0].encode()))


class Stream:
    def __init__(self, xcode: str, index: dict):
        self.xcode, self.ents = xcode, walk(xcode)
        self.offs, self.carrier, off, seen = [], [], 0, set()
        for name, size, ino, nlink in self.ents:
            self.offs.append(off)
            off += ODC + len(f"./{name}".encode()) + 1 + size
            self.carrier.append(nlink < 2 or ino not in seen)
            seen.add(ino)
        self.pos = {e[0]: o for e, o in zip(self.ents, self.offs)}
        pref = index["sdkPrefix"]
        self.anchors = sorted((e["hdr"], self.pos[e.get("src", f"{pref}/{e['path']}")] - e["hdr"])
                              for e in index["entries"] if e["kind"] == "file")
        self.true_hdrs = [a[0] for a in self.anchors]
        self.rebuilt_hdrs = [a[0] + a[1] for a in self.anchors]

    def delta_at_true(self, off: int) -> int:
        return self.anchors[max(0, bisect.bisect_right(self.true_hdrs, off) - 1)][1]

    def delta_at_rebuilt(self, off: int) -> tuple[int, int]:
        """(delta, drift to the next anchor): drift bounds how far the estimate can be off."""
        j = bisect.bisect_right(self.rebuilt_hdrs, off)
        here = self.anchors[max(0, j - 1)][1]
        nxt = self.anchors[j][1] if j < len(self.anchors) else here
        return here, abs(nxt - here)

    def _record(self, j: int) -> bytes:
        name, size, ino, nlink = self.ents[j]
        n = f"./{name}".encode() + b"\0"
        hdr = b"070707%06o%06o%06o%06o%06o%06o%06o%011o%06o%011o" % (
            0, ino % 0o777777, 0o100644, 0, 0, nlink, 0, 0, len(n), size)
        p = os.path.join(self.xcode, name[len("Xcode.app/"):])
        data = b""
        if size and os.path.islink(p):
            data = os.readlink(p).encode()
        elif size and os.path.isfile(p):
            data = open(p, "rb").read() if self.carrier[j] else b"\0" * size
        return hdr + n + data

    def chunk_csize(self, i: int) -> int:
        d = self.delta_at_true(i * CHUNK)
        lo, hi = i * CHUNK + d, (i + 1) * CHUNK + d
        out, j = bytearray(), bisect.bisect_right(self.offs, lo) - 1
        while j < len(self.ents) and self.offs[j] < hi:
            rec, s = self._record(j), self.offs[j]
            out += rec[max(lo - s, 0):min(hi - s, len(rec))]
            j += 1
        return len(lzma.compress(bytes(out), format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64, preset=6))


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--xcode", required=True)
    ap.add_argument("--index", required=True)
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--calibrate", type=int, nargs="+")
    g.add_argument("--price", nargs="+")
    args = ap.parse_args(argv)
    index = json.load(open(args.index))
    s = Stream(args.xcode, index)
    indexed = {c["i"]: c for c in index["chunks"]}
    if args.calibrate:
        for i in args.calibrate:
            c = s.chunk_csize(i)
            print(f"chunk {i}: real clen {indexed[i]['clen']} proxy {c} ratio {c / indexed[i]['clen']:.3f}")
        return 0
    touched: dict[int, list[str]] = {}
    for name in args.price:
        d, drift = s.delta_at_rebuilt(s.pos[name])
        t0 = s.pos[name] - d
        t1 = t0 + ODC + len(f"./{name}".encode()) + 1 + s.ents[s.offs.index(s.pos[name])][1]
        ids = range(t0 // CHUNK, (t1 - 1) // CHUNK + 1)
        margin = min(t0 % CHUNK, CHUNK - t1 % CHUNK) / 1e6
        for i in ids:
            touched.setdefault(i, []).append(pp.basename(name))
        print(f"{name}: chunks {list(ids)} indexed={all(i in indexed for i in ids)} "
              f"margin {margin:.1f} MB drift {drift / 1e6:.2f} MB")
    extra = sorted(i for i in touched if i not in indexed)
    total = 0
    for i in extra:
        c = s.chunk_csize(i)
        total += c
        print(f"extra chunk {i}: proxy csize {c} ({', '.join(sorted(set(touched[i])))})")
    print(json.dumps({"extraChunks": extra, "extraDownloadBytes": total}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
