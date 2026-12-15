#!/usr/bin/env python3
"""Report elapsed time and sampled process-tree RSS for a build command."""
import argparse
import json
import os
import subprocess
import time


def child_rss(root_pid):
    processes = subprocess.check_output(["ps", "-axo", "pid=,ppid=,rss="], text=True)
    children = {}
    for line in processes.splitlines():
        pid, parent, rss = map(int, line.split())
        children.setdefault(parent, []).append((pid, rss))
    pending = [(root_pid, 0)]
    total = 0
    while pending:
        pid, rss = pending.pop()
        total += rss
        pending.extend(children.get(pid, ()))
    return total


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("output")
parser.add_argument("command", nargs=argparse.REMAINDER)
args = parser.parse_args()
start = time.monotonic()
with subprocess.Popen(args.command) as build:
    peak_rss = 0
    samples = 0
    while build.poll() is None:
        peak_rss = max(peak_rss, child_rss(build.pid))
        samples += 1
        try:
            build.wait(timeout=1)
        except subprocess.TimeoutExpired:
            continue
    result = {
        "jobs": os.environ.get("JOBS_N"),
        "elapsed_seconds": round(time.monotonic() - start, 2),
        "peak_descendant_rss_mib": round(peak_rss / 1024, 1),
        "samples": samples,
        "exit_code": build.returncode,
    }
with open(args.output, "w", encoding="utf-8") as output:
    json.dump(result, output, indent=2)
    output.write("\n")
print(json.dumps(result), flush=True)
raise SystemExit(build.returncode)
