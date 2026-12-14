"""Tests for open_pr.py: PR body, the git/gh command plan, the no-diff case and token handling.

Run: python3 -I -m unittest discover -s scripts/sdk-index
"""
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import open_pr as O  # noqa: E402
import pins as P  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
CATALOG = (REPO / "host/EditRunKit/Sources/EditRunKit/SDK/Index/SDKCatalog.swift").read_text()
TOKEN = "ghp_SECRETTOKENVALUE"
DETECT = {"xcodeVersion": "27.3", "xcodeBuild": "27C47", "sdkVersion": "27.3", "ref": "27.3-rc1",
          "url": "https://download.developer.apple.com/Developer_Tools/Xcode_27.3/Xcode_27.3.xip"}


def index(version="27.3", files=3):
    return {"format": 1, "sdkName": "iphoneos", "sdkVersion": version, "xcodeBuild": "27C47",
            "xip": {"url": DETECT["url"], "size": 2_072_504_600, "contentOffset": 1, "contentLength": 2},
            "totals": {"downloadBytes": 308_000_000, "installedBytes": 83_000_000, "files": files},
            "chunks": [{"i": 1}], "entries": [{"kind": "file"}] * files + [{"kind": "dir"}] * 2}


class Fixture(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.sdk = self.dir / "iphoneos-27.3.json"
        self.sdk.write_bytes(json.dumps(index(), sort_keys=True).encode())
        self.testing = self.dir / "iphoneos-27.3-testing.json"
        self.testing.write_bytes(json.dumps(index(files=2), sort_keys=True).encode())
        self.ran = []
        self.main_files = {}

    def inputs(self, missing=(), changed=(), verify="VERIFY RESULT: pass\n", detect=None):
        return O.Inputs(detect=detect or DETECT, sdk_path=self.sdk, testing_path=self.testing,
                        report={"missing": list(missing), "changed": list(changed)}, verify_log=verify)

    def runner(self, argv, env):
        self.ran.append((list(argv), dict(env)))

    def go(self, dry_run=True, env=None, **kw):
        return O.run(self.inputs(**kw), dry_run=dry_run, runner=self.runner, repo_root=REPO,
                     read_main=self.main_files.get, main_catalog=CATALOG, scratch_root=self.dir / "scratch",
                     env=env if env is not None else {}, out=lambda _t: None)


class BodyTests(Fixture):
    def test_the_body_lists_version_build_url_size_totals_and_paths(self):
        body = O.render_body(self.inputs(missing=["usr/lib/gone.h"], changed=["usr/lib/new.h"]), verified=True)
        for want in ("27.3", "27C47", DETECT["url"], "2,072,504,600", "usr/lib/gone.h", "usr/lib/new.h",
                     "308,000,000", "iphoneos-27.3-testing.json"):
            self.assertIn(want, body)
        self.assertIn("Verification passed", body)
        self.assertNotIn("draft", body.lower())

    def test_a_failed_verification_uses_draft_wording_and_a_collapsed_log_tail(self):
        log = "\n".join(f"line {i}" for i in range(500)) + "\nVERIFY RESULT: fail\n"
        body = O.render_body(self.inputs(verify=log), verified=False)
        self.assertIn("draft", body.lower())
        self.assertIn("<details>", body)
        self.assertIn("line 499", body)
        self.assertNotIn("line 10\n", body)  # only the tail
        self.assertLess(len(body), 20_000)

    def test_a_10k_path_list_is_truncated_with_a_count(self):
        paths = [f"usr/lib/file{i}.h" for i in range(10_000)]
        body = O.render_body(self.inputs(missing=paths), verified=True)
        self.assertIn("usr/lib/file0.h", body)
        self.assertNotIn("usr/lib/file9999.h", body)
        self.assertIn("and 9,800 more", body)
        self.assertLess(len(body), 60_000)  # GitHub's limit is 65,536

    def test_paths_cannot_break_out_of_their_code_block_or_inject_markup(self):
        body = O.render_body(self.inputs(missing=["a```\n# injected @someone\x1b[31m"]), verified=True)
        self.assertNotIn("```\n# injected", body)
        self.assertNotIn("\x1b", body)
        self.assertEqual(body.count("```") % 2, 0)

    def test_an_empty_report_says_so(self):
        self.assertIn("No missing or changed files", O.render_body(self.inputs(), verified=True))


class VerifyLogTests(unittest.TestCase):
    def test_only_an_explicit_pass_line_counts(self):
        self.assertTrue(O.verify_passed("x\nVERIFY RESULT: pass\n"))
        self.assertFalse(O.verify_passed("x\nVERIFY RESULT: fail\n"))
        self.assertFalse(O.verify_passed("no result line"))
        self.assertFalse(O.verify_passed("VERIFY RESULT: pass\nVERIFY RESULT: fail\n"))  # the last one wins


class PlanTests(Fixture):
    def commands(self, **kw):
        return [c for c, _ in self.ran] if not kw.get("dry") else None

    def test_dry_run_runs_nothing_and_needs_no_token(self):
        result = self.go(dry_run=True)
        self.assertEqual(self.ran, [])
        self.assertEqual(result.status, "dry-run")
        self.assertTrue(result.commands)

    def test_the_command_plan_is_branch_commit_push_and_pr(self):
        cmds = [c for c in self.go(dry_run=True).commands]
        flat = [" ".join(c) for c in cmds]
        wanted = ["fetch origin main", "worktree add -b sdk-index/27.3-rc1",
                  "pins.py update iphoneos --sdk-version 27.3", "chore: SDK index for Xcode 27.3 (27C47)",
                  "push https://github.com/blackpaw-studio/appwright.git sdk-index/27.3-rc1",
                  "gh pr create --repo blackpaw-studio/appwright --base main --head sdk-index/27.3-rc1"]
        for w in wanted:
            self.assertTrue(any(w in line for line in flat), w)
        pos = [next(i for i, line in enumerate(flat) if w in line) for w in wanted]
        self.assertEqual(pos, sorted(pos), "steps run in order")
        self.assertFalse(any("--draft" in line for line in flat))

    def test_a_failed_verification_opens_a_draft(self):
        flat = [" ".join(c) for c in self.go(verify="VERIFY RESULT: fail\n").commands]
        self.assertTrue(any("gh pr create" in line and "--draft" in line for line in flat))

    def test_the_new_files_and_the_pin_are_what_gets_committed(self):
        flat = [" ".join(c) for c in self.go().commands]
        self.assertTrue(any("cp" in l and "iphoneos-27.3.json" in l for l in flat))
        self.assertTrue(any("cp" in l and "iphoneos-27.3-testing.json" in l for l in flat))
        sha = hashlib.sha256(self.sdk.read_bytes()).hexdigest()
        self.assertTrue(any(f"--sha256 {sha}" in l and "--resource-name iphoneos-27.3" in l for l in flat))

    def test_the_token_is_only_ever_in_the_environment(self):
        result = self.go(dry_run=False, env={"GH_TOKEN": TOKEN, "PATH": "/usr/bin"})
        self.assertEqual(result.status, "opened")
        self.assertTrue(self.ran)
        for argv, _env in self.ran:
            self.assertFalse(any(TOKEN in a for a in argv), argv)
        push_envs = [env for argv, env in self.ran if "push" in argv or "pr" in argv]
        self.assertTrue(all(env.get("GH_TOKEN") == TOKEN for env in push_envs))
        self.assertTrue(all("GH_TOKEN" not in env for argv, env in self.ran if "cp" in argv or "update" in argv))
        self.assertNotIn(TOKEN, " ".join(result.commands and [" ".join(c) for c in result.commands]))

    def test_a_real_run_without_a_token_fails_before_running_anything(self):
        with self.assertRaisesRegex(O.OpenPRError, "GH_TOKEN"):
            self.go(dry_run=False, env={})
        self.assertEqual(self.ran, [])

    def test_mismatched_detect_and_index_versions_are_rejected(self):
        with self.assertRaisesRegex(O.OpenPRError, "sdkVersion"):
            self.go(detect={**DETECT, "sdkVersion": "27.4"})


class ReproducesTests(Fixture):
    def reproducing(self):
        """main already holds these exact files and the pin for them."""
        sdk = self.sdk.read_bytes()
        pin = P.read_pins_text(CATALOG)["iphoneos"]
        catalog = CATALOG.replace(f'sdkVersion: "{pin.sdk_version}"', 'sdkVersion: "27.3"') \
            .replace(pin.index_sha256, hashlib.sha256(sdk).hexdigest()) \
            .replace(f'resourceName: "{pin.resource_name}"', 'resourceName: "iphoneos-27.3"')
        self.main_files = {"scripts/sdk-index/iphoneos-27.3.json": sdk,
                           "scripts/sdk-index/iphoneos-27.3-testing.json": self.testing.read_bytes()}
        return catalog

    def test_nothing_differs_from_main_opens_no_pr_and_says_reproduces(self):
        catalog = self.reproducing()
        out = []
        result = O.run(self.inputs(), dry_run=False, runner=self.runner, repo_root=REPO, read_main=self.main_files.get,
                       main_catalog=catalog, scratch_root=self.dir / "s", env={"GH_TOKEN": TOKEN}, out=out.append)
        self.assertEqual(result.status, "reproduces")
        self.assertEqual(self.ran, [])
        self.assertIn("reproduces", " ".join(out))

    def test_a_different_testing_file_is_a_diff(self):
        catalog = self.reproducing()
        self.main_files["scripts/sdk-index/iphoneos-27.3-testing.json"] = b"old"
        result = O.run(self.inputs(), dry_run=True, runner=self.runner, repo_root=REPO, read_main=self.main_files.get,
                       main_catalog=catalog, scratch_root=self.dir / "s", env={}, out=lambda _t: None)
        self.assertEqual(result.status, "dry-run")

    def test_a_different_pin_is_a_diff_even_with_identical_files(self):
        self.reproducing()
        result = self.go(dry_run=True)  # main_catalog is the real catalog: pinned to 27.2, not 27.3
        self.assertEqual(result.status, "dry-run")


if __name__ == "__main__":
    unittest.main()
