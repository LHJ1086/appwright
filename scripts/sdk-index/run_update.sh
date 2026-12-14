#!/usr/bin/env bash
# Detect a new Xcode release, build its SDK and Testing indexes from Apple's .xip, verify, and open a PR.
#
# usage: scripts/sdk-index/run_update.sh [--version <xcode>] [--include-rc] [--dry-run] [--base <ref>]
#   --version   force this Xcode release (skips the pin and PR checks; how a 27.2 dry run reproduces)
#   --include-rc  let a release candidate count
#   --dry-run   open_pr prints the body and git/gh commands instead of running them (no GitHub token needed)
#   --base      ref the PR is cut from and compared with, and the verify worktree's source (default origin/main)
# Environment: GH_TOKEN_REF (op:// reference of the PAT; default the job vault's item), NOTIFY_GH_TOKEN and
# NOTIFY_REPO (see notify.sh), KEEP=1 keeps the work dir. Run it under `heavy` (it scans ~2 GB and builds Swift).
#
# Order: detect -> one scan, two builds -> verify -> open_pr. The Apple cookie is minted once by
# with-apple-cookie (the script re-runs itself under it) and covers the build and the verify install.
# Any failure notifies once and exits non-zero; there is no retry loop. Nothing here pushes unless --dry-run is absent.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

if [ -z "${APPLE_DOWNLOAD_COOKIE:-}" ]; then exec "$HERE/with-apple-cookie" "$0" "$@"; fi

VERSION="" INCLUDE_RC="" DRY="" BASE="origin/main"
while [ $# -gt 0 ]; do
  case "$1" in
    --version) VERSION="${2:?--version needs a value}"; shift 2 ;;
    --include-rc) INCLUDE_RC=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --base) BASE="${2:?--base needs a ref}"; shift 2 ;;
    *) echo "usage: run_update.sh [--version X] [--include-rc] [--dry-run] [--base REF]" >&2; exit 2 ;;
  esac
done
GH_TOKEN_REF="${GH_TOKEN_REF:-op://appwright-sdk-index/GitHub Personal Access Token/credential}"
CATALOG="host/EditRunKit/Sources/EditRunKit/SDK/Index/SDKCatalog.swift"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sdk-index-run.XXXXXX")"
VERIFY_WT="$WORK/verify-wt"
cleanup() {
  git -C "$REPO" worktree remove --force "$VERIFY_WT" 2>/dev/null || true
  [ "${KEEP:-0}" = 1 ] || rm -rf "$WORK"
}
trap cleanup EXIT
exec > >(tee -a "$WORK/run.log") 2>&1

fail() {  # fail <what>: notify once, stop
  echo "FAILED: $1" >&2
  "$HERE/notify.sh" "$1" "$WORK/run.log" || true
  exit 1
}
with_gh_token() { GH_TOKEN="$GH_TOKEN_REF" op run -- "$@"; }
pyf() { python3 -I "$HERE/$1" "${@:2}"; }

echo "== detect"
DETECT_ARGS=(); [ -z "$VERSION" ] || DETECT_ARGS+=(--version "$VERSION"); [ -z "$INCLUDE_RC" ] || DETECT_ARGS+=(--include-rc)
if [ -n "$VERSION" ]; then pyf detect.py ${DETECT_ARGS[@]+"${DETECT_ARGS[@]}"} > "$WORK/detect.json" || fail "detect failed"
else with_gh_token python3 -I "$HERE/detect.py" ${DETECT_ARGS[@]+"${DETECT_ARGS[@]}"} > "$WORK/detect.json" || fail "detect failed"; fi
cat "$WORK/detect.json"
if [ "$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$WORK/detect.json")" = 0 ]; then
  echo "no new release"; exit 0
fi
field() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$WORK/detect.json" "$1"; }
URL="$(field url)"; SDK_VERSION="$(field sdkVersion)"

echo "== build indexes from $URL"
PREV="$HERE/$(pyf pins.py read iphoneos resourceName).json"
pyf build_all.py --xip "$URL" --url "$URL" --from-index "$PREV" --out-dir "$WORK/out" --report "$WORK/report.json" \
  > "$WORK/build.json" || fail "building the indexes failed (auth, unreachable .xip or a changed archive format)"
SDK_JSON="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["sdk"])' "$WORK/build.json")"
TESTING_JSON="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["testing"])' "$WORK/build.json")"
SDK_SHA="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["sdkSha256"])' "$WORK/build.json")"
cat "$WORK/report.json"

echo "== verify (installs the SDK from the new index, compiles the samples)"
git -C "$REPO" worktree add --detach "$VERIFY_WT" "$BASE" > /dev/null || fail "could not make the verify worktree at $BASE"
cp "$SDK_JSON" "$TESTING_JSON" "$VERIFY_WT/scripts/sdk-index/"
python3 -I "$VERIFY_WT/scripts/sdk-index/pins.py" update iphoneos --sdk-version "$SDK_VERSION" --sha256 "$SDK_SHA" \
  --resource-name "iphoneos-$SDK_VERSION" --file "$VERIFY_WT/$CATALOG" || fail "could not update the pin in the verify worktree"
XIP_URL="$URL" SLICE=- "$VERIFY_WT/scripts/sdk-e2e.sh" > "$WORK/verify.log" 2>&1 || echo "verify exited non-zero"
tail -n 12 "$WORK/verify.log"
git -C "$REPO" worktree remove --force "$VERIFY_WT" 2>/dev/null || true

echo "== open PR${DRY:+ (dry run)}"
PR_ARGS=(--detect "$WORK/detect.json" --sdk-index "$SDK_JSON" --testing-index "$TESTING_JSON" --report "$WORK/report.json"
         --verify-log "$WORK/verify.log" --base "$BASE")
[ -z "$DRY" ] || PR_ARGS+=(--dry-run)
if [ -n "$DRY" ]; then pyf open_pr.py "${PR_ARGS[@]}" || fail "open_pr failed"
else with_gh_token python3 -I "$HERE/open_pr.py" "${PR_ARGS[@]}" || fail "open_pr failed"; fi
echo "== done"
