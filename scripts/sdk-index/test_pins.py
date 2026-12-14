"""Tests for pins.py: the one reader/writer of the SDK pins in SDKCatalog.swift.

Run: python3 -I -m unittest discover -s scripts/sdk-index
"""
import contextlib
import hashlib
import io
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pins as P  # noqa: E402

HERE = Path(__file__).resolve().parent
REAL = HERE.parents[1] / "host/EditRunKit/Sources/EditRunKit/SDK/Index/SDKCatalog.swift"
HEX_A, HEX_B = "a" * 64, "b" * 64

WITH_TESTING = '''public enum SDKCatalog {
    public static let iphoneos = Pin(sdkName: "iphoneos", sdkVersion: "27.2",
                                     indexSHA256: "%s",
                                     resourceName: "iphoneos-27.2")
    /// Swift Testing for the same SDK.
    public static let testing = Pin(sdkName: "iphoneos", sdkVersion: "27.2",
                                    indexSHA256: "%s",
                                    resourceName: "iphoneos-27.2-testing")
}
''' % (HEX_A, HEX_B)


class PinsTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def copy_of_real(self) -> Path:
        p = self.dir / "SDKCatalog.swift"
        p.write_text(REAL.read_text())
        return p

    def write(self, text: str) -> Path:
        p = self.dir / "SDKCatalog.swift"
        p.write_text(text)
        return p

    def test_read_works_on_the_real_file_and_the_pin_matches_its_committed_index(self):
        pins = P.read_pins(self.copy_of_real())
        pin = pins["iphoneos"]
        self.assertEqual(pin.resource_name, f"iphoneos-{pin.sdk_version}")
        index = (HERE / f"{pin.resource_name}.json").read_bytes()
        self.assertEqual(hashlib.sha256(index).hexdigest(), pin.index_sha256)
        self.assertIn("testing", pins)  # present or absent, never an error

    def test_a_missing_testing_pin_is_absent_not_an_error(self):
        text = self.copy_of_real().read_text()
        if "static let testing" in text:
            self.skipTest("the testing pin exists now; covered by the synthetic file")
        self.assertIsNone(P.read_pins(self.copy_of_real())["testing"])

    def test_a_missing_testing_pin_is_absent_in_a_synthetic_file(self):
        only_sdk = WITH_TESTING.split("    /// Swift Testing")[0] + "}\n"
        pins = P.read_pins(self.write(only_sdk))
        self.assertIsNone(pins["testing"])
        self.assertEqual(pins["iphoneos"].index_sha256, HEX_A)

    def test_update_changes_only_the_three_literals_of_that_pin(self):
        path = self.copy_of_real()
        before = path.read_text()
        old = P.read_pins(path)["iphoneos"]
        P.update_pin(path, "iphoneos", "28.0", HEX_B, "iphoneos-28.0")
        want = (before.replace(f'sdkVersion: "{old.sdk_version}"', 'sdkVersion: "28.0"', 1)
                .replace(f'indexSHA256: "{old.index_sha256}"', f'indexSHA256: "{HEX_B}"', 1)
                .replace(f'resourceName: "{old.resource_name}"', 'resourceName: "iphoneos-28.0"', 1))
        self.assertEqual(path.read_text(), want)
        self.assertNotEqual(path.read_text(), before)
        self.assertEqual(P.read_pins(path)["iphoneos"], P.Pin("iphoneos", "28.0", HEX_B, "iphoneos-28.0"))

    def test_updating_one_pin_leaves_the_other_alone(self):
        path = self.write(WITH_TESTING)
        P.update_pin(path, "testing", "28.0", "c" * 64, "iphoneos-28.0-testing")
        pins = P.read_pins(path)
        self.assertEqual(pins["iphoneos"], P.Pin("iphoneos", "27.2", HEX_A, "iphoneos-27.2"))
        self.assertEqual(pins["testing"], P.Pin("iphoneos", "28.0", "c" * 64, "iphoneos-28.0-testing"))
        self.assertEqual(path.read_text().count('sdkName: "iphoneos"'), 2)

    def test_updating_a_pin_that_is_not_there_fails_instead_of_creating_it(self):
        path = self.copy_of_real()
        text = path.read_text()
        if "static let testing" in text:
            self.skipTest("the testing pin exists now")
        with self.assertRaisesRegex(P.PinError, "testing"):
            P.update_pin(path, "testing", "28.0", HEX_B, "iphoneos-28.0-testing")
        self.assertEqual(path.read_text(), text)

    def test_an_unrecognised_shape_raises_and_leaves_the_file_alone(self):
        shapes = [
            WITH_TESTING.replace('sdkName: "iphoneos", sdkVersion: "27.2",', 'sdkVersion: "27.2", sdkName: "iphoneos",', 1),
            WITH_TESTING.replace('resourceName: "iphoneos-27.2")', 'resourceName: "iphoneos-27.2", extra: 1)', 1),
            WITH_TESTING.replace('"%s"' % HEX_A, '"nothex"', 1),
            WITH_TESTING.replace('"iphoneos-27.2"', 'name', 1),
        ]
        for text in shapes:
            path = self.write(text)
            with self.assertRaises(P.PinError):
                P.read_pins(path)
            with self.assertRaises(P.PinError):
                P.update_pin(path, "iphoneos", "28.0", HEX_B, "iphoneos-28.0")
            self.assertEqual(path.read_text(), text)

    def test_update_rejects_values_that_could_break_the_swift_literal(self):
        path = self.write(WITH_TESTING)
        for args in (('27.2"; evil', HEX_B, "r"), ("28.0", "short", "r"), ("28.0", HEX_B, 'r"x'), ("28.0", HEX_B, "")):
            with self.assertRaises(P.PinError):
                P.update_pin(path, "iphoneos", *args)
        self.assertEqual(path.read_text(), WITH_TESTING)

    def run_cli(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            code = P.main(list(argv))
        return code, out.getvalue()

    def test_cli_read_prints_a_field_and_resources_lists_the_present_pins(self):
        path = self.write(WITH_TESTING)
        self.assertEqual(self.run_cli("read", "iphoneos", "resourceName", "--file", str(path)), (0, "iphoneos-27.2\n"))
        self.assertEqual(self.run_cli("resources", "--file", str(path)), (0, "iphoneos-27.2\niphoneos-27.2-testing\n"))
        only = self.write(WITH_TESTING.split("    /// Swift Testing")[0] + "}\n")
        self.assertEqual(self.run_cli("resources", "--file", str(only)), (0, "iphoneos-27.2\n"))
        self.assertEqual(self.run_cli("read", "testing", "resourceName", "--file", str(only))[0], 1)

    def test_cli_update_rewrites_the_file(self):
        path = self.write(WITH_TESTING)
        code, _ = self.run_cli("update", "iphoneos", "--sdk-version", "28.0", "--sha256", HEX_B,
                               "--resource-name", "iphoneos-28.0", "--file", str(path))
        self.assertEqual(code, 0)
        self.assertEqual(P.read_pins(path)["iphoneos"].sdk_version, "28.0")


if __name__ == "__main__":
    unittest.main()
