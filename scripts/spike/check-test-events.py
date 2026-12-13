#!/usr/bin/env python3
"""Check a Swift Testing ABI v0 event stream (JSONL, one record per line) against what the spike sample should report.

usage: check-test-events.py <events.jsonl> [--passed N] [--failed N] [--failing NAME] [--failing-line N]
           [--captured TEXT] [--main-actor NAME] [--tests N]

Counts are of test functions that ended (a parameterized test counts once); suites and known issues don't count.
Prints a summary and each problem; exits 1 on any problem.
"""
from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Optional


@dataclass(frozen=True)
class Expectation:
    passed: Optional[int] = None
    failed: Optional[int] = None
    failing: Optional[str] = None
    failing_line: Optional[int] = None
    captured: Optional[str] = None
    main_actor: Optional[str] = None
    tests: Optional[int] = None


@dataclass(frozen=True)
class Failure:
    line: int
    text: str


@dataclass(frozen=True)
class Summary:
    names: dict[str, str]            # test ID -> bare function name
    ended: frozenset[str]
    failures: dict[str, list[Failure]]

    @property
    def failed(self) -> set[str]:
        return {t for t in self.ended if self.failures.get(t)}

    @property
    def passed(self) -> set[str]:
        return set(self.ended) - self.failed

    def named(self, ids) -> list[str]:
        return sorted(self.names.get(t, t) for t in ids)


def summarize(path: Path) -> Summary:
    names, ended, failures = {}, set(), {}
    for raw in path.read_text().splitlines():
        if not raw.strip():
            continue
        rec = json.loads(raw)
        p = rec.get("payload", {})
        if rec.get("kind") == "test" and p.get("kind") == "function":
            names[p["id"]] = p["name"].split("(")[0]
        elif rec.get("kind") == "event" and p.get("kind") == "testEnded":
            ended.add(p.get("testID"))
        elif rec.get("kind") == "event" and p.get("kind") == "issueRecorded":
            issue = p.get("issue", {})
            if issue.get("isKnown") or issue.get("isFailure") is False:
                continue
            text = " ".join(m.get("text", "") for m in p.get("messages", []))
            line = (issue.get("sourceLocation") or {}).get("line", 0)
            failures.setdefault(p.get("testID"), []).append(Failure(line, text))
    return Summary(names, frozenset(t for t in ended if t in names), failures)


def check(path: Path, want: Expectation) -> list[str]:
    s = summarize(path)
    problems = []
    if not s.ended:
        problems.append("no test function ended: the stream is empty or has no testEnded events")
    if want.passed is not None and len(s.passed) != want.passed:
        problems.append(f"passed {len(s.passed)} != {want.passed}: {s.named(s.passed)}")
    if want.failed is not None and len(s.failed) != want.failed:
        problems.append(f"failed {len(s.failed)} != {want.failed}: {s.named(s.failed)}")
    if want.tests is not None and len(s.ended) != want.tests:
        problems.append(f"tests run {len(s.ended)} != {want.tests}: {s.named(s.ended)}")
    if want.failing:
        ids = [t for t in s.failed if s.names.get(t) == want.failing]
        fails = [f for t in ids for f in s.failures[t]]
        if not fails:
            problems.append(f"{want.failing} did not fail")
        if fails and want.failing_line is not None and all(f.line != want.failing_line for f in fails):
            problems.append(f"{want.failing} failed at line {[f.line for f in fails]}, not {want.failing_line}")
        if fails and want.captured and all(want.captured not in f.text for f in fails):
            problems.append(f"{want.failing} failure text lacks the captured value {want.captured}: {[f.text for f in fails]}")
    if want.main_actor and want.main_actor not in s.named(s.passed):
        problems.append(f"@MainActor test {want.main_actor} did not pass")
    return problems


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("events")
    ap.add_argument("--passed", type=int)
    ap.add_argument("--failed", type=int)
    ap.add_argument("--failing")
    ap.add_argument("--failing-line", type=int)
    ap.add_argument("--captured")
    ap.add_argument("--main-actor")
    ap.add_argument("--tests", type=int)
    a = ap.parse_args(argv)
    path = Path(a.events)
    want = Expectation(a.passed, a.failed, a.failing, a.failing_line, a.captured, a.main_actor, a.tests)
    s = summarize(path)
    print(f"passed {len(s.passed)} {s.named(s.passed)}; failed {len(s.failed)} {s.named(s.failed)}")
    for t in sorted(s.failed):
        for f in s.failures[t]:
            print(f"  FAIL {s.names[t]} line {f.line}: {f.text}")
    problems = check(path, want)
    for p in problems:
        print(f"PROBLEM: {p}")
    print("OK" if not problems else f"{len(problems)} problem(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
