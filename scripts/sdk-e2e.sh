#!/bin/bash
# End-to-end check of the on-device SDK download, on the Mac: serve the real Xcode .xip from a
# local Range server, install the iOS SDK with the app's code (SDKFetchE2E, release build),
# and compare the result with the reference slice byte for byte.
#
# usage: scripts/sdk-e2e.sh [xip] [slice-dir]
#   XIP   default: ../../downloads/Xcode_27.2.xip next to the main checkout (read-only)
#   SLICE default: work/dist/slice/iphoneos in the main checkout (read-only)
#   OUT   env: install dir (default: a fresh temp dir, deleted afterwards unless KEEP=1)
#   PROFILE env: device (default: the iPhone's 2 runs at once, 8 MB requests) or mac (4 runs, one request each)
#   CONCURRENCY, WINDOW_MB env: override the profile's settings
# Run it under `heavy` (release build plus ~300 MB of xz decode). Exit 0 only on a zero diff.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="${MAIN_CHECKOUT:-$HOME/.leo/agents/ondevice-swift}"
XIP="${1:-$MAIN/downloads/Xcode_27.2.xip}"
SLICE="${2:-$MAIN/work/dist/slice/iphoneos}"
INDEX="$REPO/scripts/sdk-index/$(python3 -I "$REPO/scripts/sdk-index/pins.py" read iphoneos resourceName).json"
OUT="${OUT:-$(mktemp -d "${TMPDIR:-/tmp}/sdk-e2e.XXXXXX")}"
STATS="$OUT/.server-stats.json"
[ -r "$XIP" ] || { echo "error: no .xip at $XIP" >&2; exit 2; }
[ -d "$SLICE" ] || { echo "error: no slice at $SLICE" >&2; exit 2; }

SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  if [ "${KEEP:-0}" != 1 ]; then rm -rf "$OUT"; fi
}
trap cleanup EXIT

echo "== build SDKFetchE2E (release)"
(cd "$REPO/host/EditRunKit" && swift build -c release --product SDKFetchE2E 2>&1 | tail -1)
TOOL="$(cd "$REPO/host/EditRunKit" && swift build -c release --show-bin-path)/SDKFetchE2E"

echo "== serve $XIP"
FIFO="$OUT/.ready"
mkfifo "$FIFO"
python3 -I "$REPO/scripts/sdk-index/range_server.py" --file "$XIP" --stats "$STATS" > "$FIFO" &
SERVER_PID=$!
read -r READY PORT < "$FIFO"
[ "$READY" = READY ] || { echo "error: range server didn't start" >&2; exit 3; }

echo "== install into $OUT"
START=$(python3 -c 'import time; print(time.time())')
/usr/bin/time -l "$TOOL" --url "http://127.0.0.1:$PORT/Xcode_27.2.xip" --index "$INDEX" --out "$OUT" \
  --profile "${PROFILE:-device}" ${CONCURRENCY:+--concurrency "$CONCURRENCY"} ${WINDOW_MB:+--window-mb "$WINDOW_MB"} \
  2> "$OUT/.time.txt"
END=$(python3 -c 'import time; print(time.time())')
kill -TERM "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""

INSTALLED="$(ls -d "$OUT"/iphoneos-* | head -1)"
echo "== diff $INSTALLED vs $SLICE"
if diff -r --no-dereference -x .slice-files.txt -x .sdk-manifest.json "$INSTALLED" "$SLICE"; then
  DIFF=0; echo "zero diff"
else
  DIFF=1; echo "DIFF FOUND"
fi

python3 -I - "$STATS" "$OUT/.time.txt" "$START" "$END" <<'PY'
import json, re, sys
stats = json.load(open(sys.argv[1]))
time_txt = open(sys.argv[2]).read()
peak = re.search(r"(\d+)\s+peak memory footprint", time_txt)
rss = re.search(r"(\d+)\s+maximum resident set size", time_txt)
env = __import__('os').environ
print(f"profile={env.get('PROFILE', 'device')} concurrency={env.get('CONCURRENCY', '-')} window_mb={env.get('WINDOW_MB', '-')} requests={stats['requests']} statuses={stats['statuses']} with_cookie={stats['with_cookie']}")
print(f"served={stats['bytes_served'] / 1e6:.1f} MB wall={float(sys.argv[4]) - float(sys.argv[3]):.1f} s "
      f"peak_footprint={int(peak.group(1)) / 1e6 if peak else 0:.1f} MB max_rss={int(rss.group(1)) / 1e6 if rss else 0:.1f} MB")
PY
exit "$DIFF"
