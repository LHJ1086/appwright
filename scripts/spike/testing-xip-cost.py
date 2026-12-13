#!/usr/bin/env python3
"""Price adding Swift Testing (and, for the fallback, XCTest) to the on-device SDK download.

usage: testing-xip-cost.py --xip <local Xcode .xip> --index scripts/sdk-index/iphoneos-27.2.json

The files live in iPhoneOS.platform/Developer, outside the iPhoneOS.sdk prefix the index
fetches today. For each set this prints the file count, installed bytes and the extra
download: the summed csize of the pbzx chunks the set touches that the index doesn't
already fetch. It first checks that the archive's chunk table reproduces the index's
own downloadBytes, so the numbers are only printed against the xip the index was built from.
"""
from __future__ import annotations

import argparse
import json
import posixpath
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sdk-index"))
import build_sdk_index as B  # noqa: E402
import xip_format as X  # noqa: E402

# Paths relative to iPhoneOS.platform/Developer. `*` stays inside one component, `**` crosses.
SETS: dict[str, tuple[str, ...]] = {
    "testing": (
        "Library/Frameworks/Testing.framework/Testing",
        "Library/Frameworks/Testing.framework/Info.plist",
        "Library/Frameworks/Testing.framework/Modules/Testing.swiftmodule/arm64-apple-ios.*",
        "Library/Frameworks/Testing.framework/Modules/Testing.swiftcrossimport/**",
        # Testing.swiftcrossimport names an overlay per framework (Foundation, UIKit, CoreGraphics, CoreImage,
        # CoreTransferable); a test that imports UIKit fails with "no such module '_Testing_UIKit'" without it.
        "Library/Frameworks/_Testing_*.framework/**",
        "usr/lib/lib_TestingInterop.dylib",
    ),
    # Only to price the fallback: XCTest re-exports XCTestCore and XCUIAutomation and weak-links
    # XCTAutomationSupport (otool -L); Swift needs libXCTestSwiftSupport and XCTest.swiftmodule.
    "xctest": (
        "Library/Frameworks/XCTest.framework/**",
        "Library/Frameworks/XCUIAutomation.framework/**",
        "Library/PrivateFrameworks/XCTestCore.framework/**",
        "Library/PrivateFrameworks/XCTAutomationSupport.framework/**",
        "usr/lib/libXCTestSwiftSupport.dylib",
        "usr/lib/XCTest.swiftmodule/**",
    ),
}


class CostError(Exception):
    pass


def _glob_regex(pattern: str) -> re.Pattern:
    parts = re.split(r"(\*\*|\*)", pattern)
    body = "".join(".*" if p == "**" else "[^/]*" if p == "*" else re.escape(p) for p in parts)
    return re.compile(body)


def glob_match(pattern: str, path: str) -> bool:
    return _glob_regex(pattern).fullmatch(path) is not None


def check_baseline(table: X.ChunkTable, index: dict) -> int:
    """The index's chunks, re-read from this archive, must sum to its own downloadBytes."""
    total = 0
    for c in index["chunks"]:
        t = table.chunks[c["i"]] if c["i"] < len(table.chunks) else None
        if t is None or (t.offset, t.csize) != (c["off"], c["clen"]):
            raise CostError(f"index chunk {c['i']} does not match this archive")
        total += t.csize
    if total != index["totals"]["downloadBytes"]:
        raise CostError(f"baseline {total} != index downloadBytes {index['totals']['downloadBytes']}")
    return total


def price_set(patterns, dev_root: str, entries, carriers, table, indexed: set[int]) -> dict:
    regs = [_glob_regex(p) for p in patterns]
    paths, installed, touched = [], 0, set()
    for name, e in entries.items():
        if e.kind != X.S_IFREG or not name.startswith(dev_root + "/"):
            continue
        rel = name[len(dev_root) + 1:]
        if not any(r.fullmatch(rel) for r in regs):
            continue
        if e.nlink > 1 and e.link_key in carriers:
            e = carriers[e.link_key]
        paths.append(rel)
        installed += e.size
        touched |= set(range(table.chunk_at(e.header_off), table.chunk_at(max(e.data_end, e.header_off + 1) - 1) + 1))
    extra = sorted(touched - indexed)
    return {"files": len(paths), "paths": sorted(paths), "installedBytes": installed,
            "extraChunks": extra, "extraDownloadBytes": sum(table.chunks[i].csize for i in extra)}


def price(reader: X.RangeReader, index: dict, sets: dict = SETS, workers: int = 1,
          log=lambda _m: None) -> dict:
    content = X.read_xar_files(reader).get("Content")
    if content is None:
        raise CostError("xar TOC has no Content file")
    table = X.walk_chunks(reader, content)
    baseline = check_baseline(table, index)
    entries, carriers = B.scan_archive(reader, table, workers, log)
    dev_root = posixpath.dirname(posixpath.dirname(index["sdkPrefix"]))
    indexed = {c["i"] for c in index["chunks"]}
    return {"baselineDownloadBytes": baseline,
            "sets": {k: price_set(v, dev_root, entries, carriers, table, indexed) for k, v in sets.items()}}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--xip", required=True)
    ap.add_argument("--index", required=True)
    ap.add_argument("--workers", type=int, default=8)
    args = ap.parse_args(argv)
    index = json.loads(Path(args.index).read_text())
    reader = X.LocalFile(args.xip)
    try:
        out = price(reader, index, workers=args.workers, log=lambda m: print(m, file=sys.stderr, flush=True))
    except (CostError, X.FormatError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    finally:
        reader.close()
    print(json.dumps(out, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
