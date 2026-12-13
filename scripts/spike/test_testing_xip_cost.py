"""Tests for testing-xip-cost.py against a synthetic .xip.

Run: python3 -I -m unittest discover -s scripts/spike
"""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "sdk-index"))
import build_sdk_index as B  # noqa: E402
import xip_format as X  # noqa: E402
import xip_synth as S  # noqa: E402

_spec = importlib.util.spec_from_file_location("testing_xip_cost", HERE / "testing-xip-cost.py")
C = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(C)

URL = "https://example.test/Xcode_99.0.xip"
DEV = f"{S.APP}/Contents/Developer/Platforms/iPhoneOS.platform/Developer"
TESTING_BIN = f"{DEV}/Library/Frameworks/Testing.framework/Testing"
TESTING_PLIST = f"{DEV}/Library/Frameworks/Testing.framework/Info.plist"
INTEROP = f"{DEV}/usr/lib/lib_TestingInterop.dylib"
XCTEST_BIN = f"{DEV}/Library/Frameworks/XCTest.framework/XCTest"


def entries_with_testing() -> list[tuple]:
    """The sample SDK, plus a tiny Testing file sharing an indexed chunk and big ones that don't."""
    base = S.sample_entries()
    trailer = base.pop()
    settings = next(i for i, e in enumerate(base) if e[0].endswith("/SDKSettings.json"))
    base.insert(settings + 1, (f"./{TESTING_PLIST}", S.REG, b"<plist/>"))
    base += [(f"./{TESTING_BIN}", S.REG, S.blob("testing", 2500)),
             (f"./{DEV}/Library/Frameworks/Testing.framework/Modules/Testing.swiftmodule/"
              "arm64-apple-ios.swiftinterface", S.REG, S.blob("iface", 300)),
             (f"./{DEV}/Library/Frameworks/Testing.framework/Modules/Testing.swiftmodule/"
              "arm64e-apple-ios.swiftinterface", S.REG, S.blob("iface-e", 300)),
             (f"./{XCTEST_BIN}", S.REG, S.blob("xctest", 2000)),
             (f"./{INTEROP}", S.REG, S.blob("interop", 400)),
             trailer]
    return base


class PriceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.xip = S.build_xip(entries_with_testing(), chunk_bytes=900, raw_chunks=())
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        slice_dir = Path(tmp.name) / "slice"
        S.write_sample_slice(slice_dir, B.add_arm64_to_tbd_targets)
        cls.index = B.build_index(X.BytesReader(cls.xip.data), URL, slice_dir)

    def price(self, index=None):
        return C.price(X.BytesReader(self.xip.data), index or self.index)

    def chunks_of(self, name: str, size: int) -> set[int]:
        hdr = self.xip.headers[name]
        end = hdr + 76 + len(f"./{name}") + 1 + size
        starts = [c[3] for c in self.xip.chunks]
        first = max(i for i, s in enumerate(starts) if s <= hdr)
        last = max(i for i, s in enumerate(starts) if s <= end - 1)
        return set(range(first, last + 1))

    def test_baseline_is_the_index_download(self):
        self.assertEqual(self.price()["baselineDownloadBytes"], self.index["totals"]["downloadBytes"])

    def test_a_stale_index_is_rejected(self):
        stale = dict(self.index, totals=dict(self.index["totals"], downloadBytes=1))
        with self.assertRaises(C.CostError):
            self.price(stale)

    def test_testing_set_counts_only_its_patterns(self):
        t = self.price()["sets"]["testing"]
        self.assertEqual(sorted(t["paths"]), sorted([
            "Library/Frameworks/Testing.framework/Info.plist",
            "Library/Frameworks/Testing.framework/Modules/Testing.swiftmodule/arm64-apple-ios.swiftinterface",
            "Library/Frameworks/Testing.framework/Testing",
            "usr/lib/lib_TestingInterop.dylib"]))
        self.assertEqual(t["files"], 4)
        self.assertEqual(t["installedBytes"], 8 + 2500 + 300 + 400)

    def test_extra_download_skips_chunks_the_index_already_fetches(self):
        t = self.price()["sets"]["testing"]
        indexed = {c["i"] for c in self.index["chunks"]}
        self.assertTrue(self.chunks_of(TESTING_PLIST, 8) <= indexed)
        touched = set().union(*(self.chunks_of(n, s) for n, s in [
            (TESTING_PLIST, 8), (TESTING_BIN, 2500), (INTEROP, 400),
            (f"{DEV}/Library/Frameworks/Testing.framework/Modules/Testing.swiftmodule/"
             "arm64-apple-ios.swiftinterface", 300)]))
        extra = touched - indexed
        self.assertTrue(extra)
        self.assertEqual(t["extraChunks"], sorted(extra))
        self.assertEqual(t["extraDownloadBytes"], sum(self.xip.chunks[i][1] for i in extra))

    def test_xctest_set_is_priced_separately(self):
        x = self.price()["sets"]["xctest"]
        self.assertEqual(x["paths"], ["Library/Frameworks/XCTest.framework/XCTest"])
        self.assertEqual(x["installedBytes"], 2000)

    def test_glob_star_stays_in_one_component_and_double_star_crosses(self):
        self.assertTrue(C.glob_match("a/*.x", "a/b.x"))
        self.assertFalse(C.glob_match("a/*.x", "a/b/c.x"))
        self.assertTrue(C.glob_match("a/**", "a/b/c.x"))
        self.assertFalse(C.glob_match("a/**", "ab/c"))


if __name__ == "__main__":
    unittest.main()
