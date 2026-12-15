#!/usr/bin/env bash
# Guest tests spike e2e on the real in-app pipeline (modelled on sim-guest.sh). The host app builds the bundled
# Samples/tests project with `-tests-e2e tests|app` through BuildService, then exits; this script installs the guest
# with simctl and runs it.
#
#   default    tests build: full run checked by check-test-events.py, a filtered run (exactly one test), then a
#              launch without OSW_TEST_EVENTS that must bring the app up (screenshot); then an app build of the
#              same project, which must carry no Testing symbols or frameworks. Then the main.swift sample
#              (samples/tests-main): its tests run, and without OSW_TEST_EVENTS its top-level entry brings the app up.
#   --timing   5 rounds of (app, tests) builds, each after touching Model.swift, warm module cache; prints the
#              median compile+link per mode and the ratio. Then one tests build after a cold module cache.
#
# Output: work/dist/sim-guests/tests/. Needs the sim app built with scripts/spike/stage-testing.sh sim staged.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
UDID=$(cat "$ROOT/work/sim-udid")
HOST_BUNDLE=studio.blackpaw.appwright
OUT="$ROOT/work/dist/sim-guests/tests"
CHECK="$ROOT/scripts/spike/check-test-events.py"
POLL_SECONDS=1
MAX_POLLS=600
GUEST_SETTLE_SECONDS=4
GUEST_RUN_TIMEOUT_SECONDS=90  # a hung test (e.g. one waiting on a run loop that never turns) fails the run, not the script
FAILING_LINE=$(grep -n '3,3,3\]' "$ROOT/samples/tests/Tests/TipTests.swift" | head -1 | cut -d: -f1)

mkdir -p "$OUT"
data=$(xcrun simctl get_app_container "$UDID" "$HOST_BUNDLE" data)
results="$data/Documents/tests-e2e"

# build <app|tests> [extra host args...] -> prints the result json path once the host app has written it
build() {
  local mode=$1; shift
  rm -f "$results/$mode.json"
  xcrun simctl terminate "$UDID" "$HOST_BUNDLE" >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" "$HOST_BUNDLE" -tests-e2e "$mode" "$@" >/dev/null
  for _ in $(seq $MAX_POLLS); do
    [ -f "$results/$mode.json" ] && { echo "$results/$mode.json"; return 0; }
    sleep $POLL_SECONDS
  done
  echo "build $mode never finished" >&2; return 1
}

field() { python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get(sys.argv[2]); print("" if v is None else v)' "$1" "$2"; }
compile_link_ms() {
  python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); print(int(sum(p["milliseconds"] for p in r["phases"] if p["phase"] in ("frontend","link"))))' "$1"
}
require_success() {
  [ "$(field "$1" status)" = succeeded ] || { echo "build failed:"; cat "$1"; exit 1; }
}

# run_guest <app path> <bundle id> <events name> [filter] -> runs the tests in the guest, prints the events path
run_guest() {
  local app=$1 bid=$2 name=$3 filter=${4:-}
  local gdata events
  gdata=$(xcrun simctl get_app_container "$UDID" "$bid" data)
  events="$gdata/tmp/$name.jsonl"
  rm -f "$events"
  xcrun simctl terminate "$UDID" "$bid" >/dev/null 2>&1 || true
  SIMCTL_CHILD_OSW_TEST_EVENTS="$events" SIMCTL_CHILD_OSW_TEST_FILTER="$filter" \
    timeout "$GUEST_RUN_TIMEOUT_SECONDS" xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$bid" \
    > "$OUT/$name.console.txt" 2>&1 || true
  xcrun simctl terminate "$UDID" "$bid" >/dev/null 2>&1 || true
  cp "$events" "$OUT/$name.jsonl" 2>/dev/null || { echo "no events written ($name); console:"; tail -20 "$OUT/$name.console.txt"; exit 1; }
  echo "$OUT/$name.jsonl"
}

if [ "${1:-}" = --timing-in-process ]; then
  # One host process, as an editing user has: 1 warm-up round, then 5 measured (app, tests) rounds.
  rm -f "$results/rounds.json"
  xcrun simctl terminate "$UDID" "$HOST_BUNDLE" >/dev/null 2>&1 || true
  xcrun simctl launch "$UDID" "$HOST_BUNDLE" -tests-e2e tests -tests-e2e-rounds 6 >/dev/null
  for _ in $(seq $MAX_POLLS); do [ -f "$results/rounds.json" ] && break; sleep $POLL_SECONDS; done
  python3 -I - "$results/rounds.json" <<'EOF' | tee "$OUT/timing-in-process.txt"
import json, statistics, sys
r = json.load(open(sys.argv[1]))
assert len(r) == 6 and all(x["appStatus"] == x["testsStatus"] == "succeeded" for x in r), r
m = r[1:]
a = [x["app"] for x in m]; t = [x["tests"] for x in m]
print(f"in-process warm-up round: app {r[0]['app']} ms, tests {r[0]['tests']} ms")
print(f"app compile+link ms: {a} median {statistics.median(a)}")
print(f"tests compile+link ms: {t} median {statistics.median(t)}")
print(f"ratio tests/app: {statistics.median(t) / statistics.median(a):.2f} (GO bar <= 1.5)")
EOF
  exit 0
fi

if [ "${1:-}" = --timing ]; then
  app_ms=(); tests_ms=()
  for i in 1 2 3 4 5; do
    r=$(build app -tests-e2e-touch); require_success "$r"; app_ms+=("$(compile_link_ms "$r")")
    r=$(build tests -tests-e2e-touch); require_success "$r"; tests_ms+=("$(compile_link_ms "$r")")
    echo "round $i: app ${app_ms[$((i-1))]} ms, tests ${tests_ms[$((i-1))]} ms"
  done
  python3 -I - "${app_ms[*]}" "${tests_ms[*]}" <<'EOF' | tee "$OUT/timing.txt"
import statistics, sys
a = [int(x) for x in sys.argv[1].split()]; t = [int(x) for x in sys.argv[2].split()]
ma, mt = statistics.median(a), statistics.median(t)
print(f"app compile+link ms: {a} median {ma}")
print(f"tests compile+link ms: {t} median {mt}")
print(f"ratio tests/app: {mt / ma:.2f} (GO bar <= 1.5)")
EOF
  rm -rf "$data/Library/Caches/ModuleCache-sim"
  r=$(build tests -tests-e2e-touch); require_success "$r"
  echo "cold module cache, first tests build: $(compile_link_ms "$r") ms" | tee -a "$OUT/timing.txt"
  r=$(build app -tests-e2e-touch); require_success "$r"
  echo "then app build (cache now warm): $(compile_link_ms "$r") ms" | tee -a "$OUT/timing.txt"
  exit 0
fi

# Checks after a successful build record a failure and carry on, so one run reports every regression.
failures=()
expect() { local what=$1; shift; "$@" || failures+=("$what"); }

# 1. tests build -> install -> full run, filtered run, plain launch
r=$(build tests); require_success "$r"; cp "$r" "$OUT/tests-build.json"
# A tests build leaves the project's last (app) build, and its "Built #N" line, alone.
expect "tests build changed LastBuild" test "$(field "$r" lastBuildBefore)" = "$(field "$r" lastBuildAfter)"
app=$(field "$r" appPath); bid=$(field "$r" bundleId)
echo "tests build: $app ($(compile_link_ms "$r") ms compile+link)"
ls "$app/Frameworks" | tee "$OUT/tests-frameworks.txt"
xcrun simctl uninstall "$UDID" "$bid" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$app"
full=$(run_guest "$app" "$bid" full)
expect "full run" python3 -I "$CHECK" "$full" --passed 6 --failed 1 --failing roundingBugOnPurpose \
  --failing-line "$FAILING_LINE" --captured "[4, 3, 3]" --main-actor modelDrivesAView
one=$(run_guest "$app" "$bid" filtered evenSplit)
expect "filtered run (evenSplit only, not evenSplitOfOne)" python3 -I "$CHECK" "$one" --tests 1 --passed 1 --failed 0
xcrun simctl terminate "$UDID" "$bid" >/dev/null 2>&1 || true
xcrun simctl launch "$UDID" "$bid" >/dev/null
sleep $GUEST_SETTLE_SECONDS
expect "guest not running without OSW_TEST_EVENTS" bash -c "xcrun simctl spawn '$UDID' launchctl list | grep -F '$bid'"
xcrun simctl io "$UDID" screenshot "$OUT/tests-build-app-mode.png" >/dev/null
xcrun simctl terminate "$UDID" "$bid" >/dev/null 2>&1 || true
tests_kb=$(du -sk "$app" | cut -f1)

# 2. app build of the same project: no Testing anywhere
r=$(build app); require_success "$r"; cp "$r" "$OUT/app-build.json"
app=$(field "$r" appPath)
exe="$app/$(/usr/libexec/PlistBuddy -c 'Print CFBundleExecutable' "$app/Info.plist")"
leaks=$( (otool -L "$exe"; nm -m "$exe") | grep -ci testing || true)
fws=$( (ls "$app/Frameworks" 2>/dev/null || true) | wc -l | tr -d ' ')
app_kb=$(du -sk "$app" | cut -f1)
echo "app build: Testing references $leaks, Frameworks entries $fws; guest size app ${app_kb} KB, tests ${tests_kb} KB" \
  | tee "$OUT/app-build-check.txt"
expect "app build carries Testing" test "$leaks" = 0 -a "$fws" = 0
xcrun simctl uninstall "$UDID" "$bid" >/dev/null 2>&1 || true

# 3. a main.swift app: the tests build renames its top-level entry, which still runs without OSW_TEST_EVENTS
r=$(build tests -tests-e2e-sample tests-main); require_success "$r"; cp "$r" "$OUT/tests-main-build.json"
app=$(field "$r" appPath); bid=$(field "$r" bundleId)
xcrun simctl uninstall "$UDID" "$bid" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$app"
main_run=$(run_guest "$app" "$bid" main-full)
expect "main.swift full run" python3 -I "$CHECK" "$main_run" --tests 2 --passed 2 --failed 0
xcrun simctl launch "$UDID" "$bid" >/dev/null
sleep $GUEST_SETTLE_SECONDS
expect "main.swift app not running without OSW_TEST_EVENTS" bash -c "xcrun simctl spawn '$UDID' launchctl list | grep -F '$bid'"
xcrun simctl io "$UDID" screenshot "$OUT/tests-main-app-mode.png" >/dev/null
xcrun simctl terminate "$UDID" "$bid" >/dev/null 2>&1 || true
xcrun simctl uninstall "$UDID" "$bid" >/dev/null 2>&1 || true
if [ ${#failures[@]} -gt 0 ]; then printf 'FAIL: %s\n' "${failures[@]}"; exit 1; fi
echo "OK sim-tests-e2e"
