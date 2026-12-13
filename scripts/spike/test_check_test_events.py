"""Tests for check-test-events.py.

Run: python3 -I -m unittest discover -s scripts/spike
"""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("check_test_events", HERE / "check-test-events.py")
C = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(C)

LOC = {"fileID": "Tips/TipTests.swift", "_filePath": "/src/Tests/TipTests.swift", "line": 30, "column": 9}


def test(name: str, kind: str = "function") -> dict:
    return {"version": 0, "kind": "test", "payload": {"kind": kind, "name": f"{name}()", "id": f"Tips.S/{name}()",
                                                        "sourceLocation": LOC}}


def event(kind: str, name: str = None, **extra) -> dict:
    payload = {"kind": kind, "instant": {"absolute": 0, "since1970": 0}, "messages": []}
    if name:
        payload["testID"] = f"Tips.S/{name}()"
    payload.update(extra)
    return {"version": 0, "kind": "event", "payload": payload}


def failing(name: str, text: str, line: int = 30) -> dict:
    return event("issueRecorded", name, issue={"isKnown": False, "sourceLocation": dict(LOC, line=line)},
                 messages=[{"symbol": "fail", "text": text}])


def run_of(passing: list[str], failures: dict[str, str]) -> list[dict]:
    names = passing + list(failures)
    out = [test(n) for n in names] + [event("runStarted")]
    for n in names:
        out.append(event("testStarted", n))
        if n in failures:
            out.append(failing(n, failures[n]))
        out.append(event("testEnded", n))
    return out + [event("runEnded")]


FULL = run_of(["evenSplit", "splitSumsToTotal", "requireFirst", "modelDrivesAView"],
              {"roundingBugOnPurpose": "Expectation failed: (split(10, 3) → [4, 3, 3]) == ([3, 3, 3] → [3, 3, 3])"})
EXPECT = C.Expectation(passed=4, failed=1, failing="roundingBugOnPurpose", failing_line=30,
                       captured="[4, 3, 3]", main_actor="modelDrivesAView")


class CheckTests(unittest.TestCase):
    def write(self, records) -> Path:
        tmp = tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False)
        self.addCleanup(Path(tmp.name).unlink)
        tmp.write("".join(json.dumps(r) + "\n" for r in records))
        tmp.close()
        return Path(tmp.name)

    def test_an_empty_stream_fails(self):
        self.assertTrue(C.check(self.write([]), EXPECT))

    def test_the_expected_run_passes(self):
        self.assertEqual(C.check(self.write(FULL), EXPECT), [])

    def test_wrong_counts_fail(self):
        problems = C.check(self.write(FULL), C.Expectation(passed=5, failed=0))
        self.assertTrue(any("passed" in p for p in problems))
        self.assertTrue(any("failed" in p for p in problems))

    def test_failure_text_must_carry_the_captured_value(self):
        bad = run_of(["a"], {"roundingBugOnPurpose": "Expectation failed: split(10, 3) == [3, 3, 3]"})
        problems = C.check(self.write(bad), C.Expectation(failing="roundingBugOnPurpose", captured="[4, 3, 3]"))
        self.assertTrue(any("[4, 3, 3]" in p for p in problems))

    def test_failure_line_must_match(self):
        problems = C.check(self.write(FULL), C.Expectation(failing="roundingBugOnPurpose", failing_line=31))
        self.assertTrue(any("line" in p for p in problems))

    def test_the_main_actor_test_must_pass(self):
        bad = run_of(["evenSplit"], {"modelDrivesAView": "Expectation failed"})
        self.assertTrue(C.check(self.write(bad), C.Expectation(main_actor="modelDrivesAView")))

    def test_a_filtered_run_reports_exactly_one_test(self):
        self.assertEqual(C.check(self.write(run_of(["evenSplit"], {})), C.Expectation(tests=1)), [])
        self.assertTrue(C.check(self.write(FULL), C.Expectation(tests=1)))

    def test_suites_and_known_issues_do_not_count(self):
        records = FULL + [test("S", kind="suite"),
                          event("issueRecorded", "evenSplit", issue={"isKnown": True, "sourceLocation": LOC},
                                messages=[{"symbol": "fail", "text": "known"}])]
        self.assertEqual(C.check(self.write(records), EXPECT), [])


if __name__ == "__main__":
    unittest.main()
