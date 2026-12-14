"""Tests for build_sdk_index against a synthetic .xip.

Run: python3 -I -m unittest discover scripts/sdk-index
"""
import contextlib
import hashlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_sdk_index as B  # noqa: E402
import xip_format as X  # noqa: E402
import xip_synth as S  # noqa: E402

URL = "https://example.test/Xcode_99.0.xip"


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


class BuildIndexTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.xip = S.sample_xip()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.slice = Path(tmp.name) / "slice"
        S.write_sample_slice(self.slice, B.add_arm64_to_tbd_targets)

    def build(self):
        return B.build_index(X.BytesReader(self.xip.data), URL, self.slice)

    def files(self, index):
        return {e["path"]: e for e in index["entries"] if e["kind"] == "file"}

    def test_entry_offsets_and_hashes_match_synthetic_xip(self):
        index = self.build()
        cpio, starts = self.xip.cpio, [c[3] for c in self.xip.chunks]
        for path, e in self.files(index).items():
            status, h = X.parse_header(cpio, e["hdr"])
            self.assertEqual(status, "ok", path)
            self.assertEqual(h.path, e.get("src", f"{S.ROOT}/{path}"), path)
            self.assertEqual(h.filesize, e["size"], path)
            self.assertEqual(max(i for i, s in enumerate(starts) if s <= e["hdr"]), e["chunk"], path)
            self.assertEqual(e["sha256"], sha((self.slice / path).read_bytes()), path)
        self.assertEqual(index["xip"], {"url": URL, "size": len(self.xip.data),
                                        "contentOffset": self.xip.content_off,
                                        "contentLength": self.xip.content_len})
        self.assertEqual((index["sdkName"], index["sdkVersion"], index["xcodeBuild"]),
                         ("iphoneos", "99.0", "99A123"))

    def test_entries_resolve_archive_symlinks_and_hardlinks(self):
        files = self.files(self.build())
        self.assertEqual(files["usr/lib/swiftlink/shims/a.h"]["src"], f"{S.ROOT}/usr/lib/swift/shims/a.h")
        self.assertEqual(files["usr/lib/zalias.bin"]["src"], f"{S.ROOT}/usr/lib/data.bin")
        self.assertEqual(files["usr/lib/zalias.bin"]["size"], 500)
        self.assertEqual(files["usr/lib/zalias.bin"]["hdr"], files["usr/lib/data.bin"]["hdr"])

    def test_slice_dirs_and_symlinks_become_entries(self):
        entries = {e["path"]: e for e in self.build()["entries"]}
        self.assertEqual(entries["usr/lib/current"], {"path": "usr/lib/current", "kind": "symlink",
                                                      "target": "swift"})
        self.assertEqual(entries["usr/lib/swiftlink/shims"]["kind"], "dir")
        self.assertNotIn("hdr", entries["usr/lib/swiftlink/shims"])

    def test_spanning_entry_pulls_every_chunk_it_touches(self):
        index = self.build()
        big = self.files(index)["System/Library/Frameworks/Big.framework/Headers/Big.h"]
        starts = [c[3] for c in self.xip.chunks]
        _, h = X.parse_header(self.xip.cpio, big["hdr"])
        last = max(i for i, s in enumerate(starts) if s < big["hdr"] + h.data_off + big["size"])
        self.assertGreater(last, big["chunk"])
        ids = {c["i"] for c in index["chunks"]}
        self.assertTrue(set(range(big["chunk"], last + 1)) <= ids)

    def test_chunks_carry_offsets_and_raw_flag(self):
        index = self.build()
        for c in index["chunks"]:
            off, clen, ulen, uoff = self.xip.chunks[c["i"]]
            self.assertEqual((c["off"], c["clen"], c["ulen"], c["uoff"], c["raw"]),
                             (off, clen, ulen, uoff, clen == ulen))
        self.assertIn(3, {c["i"] for c in index["chunks"]}, "the raw chunk should be needed by the sample")
        self.assertEqual(index["totals"]["downloadBytes"], sum(c["clen"] for c in index["chunks"]))

    def test_tbd_hash_is_the_hash_after_the_transform(self):
        tbd = self.files(self.build())["System/Library/Frameworks/Big.framework/Big.tbd"]
        self.assertEqual(tbd["transform"], "tbd-arm64")
        self.assertEqual(tbd["sha256"], sha(B.add_arm64_to_tbd_targets(S.TBD_IN).encode()))
        self.assertNotEqual(tbd["sha256"], sha(S.TBD_IN.encode()))

    def test_a_slice_path_missing_from_the_xip_fails(self):
        (self.slice / "usr/lib/Missing.h").write_bytes(b"x")
        with self.assertRaisesRegex(B.IndexError_, "usr/lib/Missing.h"):
            self.build()

    def test_a_slice_file_that_differs_from_the_archive_fails(self):
        (self.slice / "SDKSettings.json").write_bytes(b"{}")
        with self.assertRaisesRegex(B.IndexError_, "SDKSettings.json"):
            self.build()

    def test_canonical_bytes_are_sorted_and_compact(self):
        data = B.canonical_bytes(self.build())
        self.assertNotIn(b"\n", data)
        self.assertNotIn(b", ", data)
        doc = json.loads(data)
        self.assertEqual(B.canonical_bytes(doc), data)
        self.assertEqual(doc["format"], 1)
        self.assertEqual([e["hdr"] for e in doc["entries"] if "hdr" in e],
                         sorted(e["hdr"] for e in doc["entries"] if "hdr" in e))


class FromIndexTests(unittest.TestCase):
    """--from-index: the entry set comes from a previous index, not a slice dir."""

    @classmethod
    def setUpClass(cls):
        cls.entries = S.sample_entries()
        cls.xip = S.sample_xip()
        with tempfile.TemporaryDirectory() as tmp:
            slice_dir = Path(tmp) / "slice"
            S.write_sample_slice(slice_dir, B.add_arm64_to_tbd_targets)
            cls.prev = B.build_index(X.BytesReader(cls.xip.data), URL, slice_dir)
        cls.prev_bytes = B.canonical_bytes(cls.prev)

    def rebuild(self, entries=None, url=URL):
        xip = self.xip if entries is None else S.build_xip(entries, chunk_bytes=900)
        scan = B.scan_xip(X.BytesReader(xip.data))
        plan, expected = B.plan_from_index(self.prev)
        return B.build_component(scan, X.BytesReader(xip.data), url, plan, expected)

    def test_the_same_archive_reproduces_the_index_byte_for_byte(self):
        index, report = self.rebuild()
        self.assertEqual(B.canonical_bytes(index), self.prev_bytes)
        self.assertEqual((report.missing, report.changed), ((), ()))

    def test_a_file_dropped_from_the_archive_is_reported_missing_and_left_out(self):
        gone = f"./{S.ROOT}/usr/lib/swift/Foo.swiftmodule"
        index, report = self.rebuild([e for e in self.entries if e[0] != gone])
        self.assertEqual(report.missing, ("usr/lib/swift/Foo.swiftmodule",))
        self.assertEqual(report.changed, ())
        paths = {e["path"] for e in index["entries"]}
        self.assertNotIn("usr/lib/swift/Foo.swiftmodule", paths)
        self.assertIn("usr/lib/swift", paths)  # its dir stays
        self.assertEqual(index["totals"]["files"], self.prev["totals"]["files"] - 1)

    def test_a_file_with_new_content_is_reported_changed_with_its_new_hash(self):
        target = f"./{S.ROOT}/System/Library/Frameworks/Big.framework/Headers/Big.h"
        new = S.blob("big.h v2", 3100)
        index, report = self.rebuild([(n, m, new if n == target else d, *r) for n, m, d, *r in self.entries])
        rel = "System/Library/Frameworks/Big.framework/Headers/Big.h"
        self.assertEqual(report.changed, (rel,))
        self.assertEqual(report.missing, ())
        row = next(e for e in index["entries"] if e["path"] == rel)
        self.assertEqual((row["sha256"], row["size"]), (sha(new), len(new)))

    def test_cli_writes_the_index_and_a_paths_only_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "x.xip").write_bytes(self.xip.data)
            (tmp / "prev.json").write_bytes(self.prev_bytes)
            argv = ["--xip", str(tmp / "x.xip"), "--url", URL, "--from-index", str(tmp / "prev.json"),
                    "--out", str(tmp / "out.json"), "--report", str(tmp / "report.json")]
            with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(B.main(argv), 0)
            self.assertEqual((tmp / "out.json").read_bytes(), self.prev_bytes)
            self.assertEqual(json.loads((tmp / "report.json").read_text()), {"missing": [], "changed": []})
            self.assertEqual(out.getvalue().strip(), sha(self.prev_bytes))

    def test_cli_needs_exactly_one_of_slice_dir_and_from_index(self):
        base = ["--xip", "x", "--url", URL, "--out", "o"]
        for extra in ([], ["--slice-dir", "s", "--from-index", "i"]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                B.main(base + extra)


if __name__ == "__main__":
    unittest.main()
