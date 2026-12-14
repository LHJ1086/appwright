#!/usr/bin/env bash
# Download, configure and install the self-hosted runner for blackpaw-studio/appwright-sdk-index.
#
# usage: RUNNER_REG_TOKEN=<registration token> setup-runner.sh [--dry-run]
#   RUNNER_REG_TOKEN  one-hour registration token (never an argument: argv shows in `ps`). Not needed for --dry-run.
#   RUNNER_DIR        install dir (default ~/sdk-index-runner, on the data volume)
#   RUNNER_REPO       default blackpaw-studio/appwright-sdk-index
#   RUNNER_VERSION    default: the pinned version below
# --dry-run prints each step and changes nothing (no download, config or launchd service).
set -euo pipefail

RUNNER_VERSION="${RUNNER_VERSION:-2.339.0}"
RUNNER_REPO="${RUNNER_REPO:-blackpaw-studio/appwright-sdk-index}"
RUNNER_DIR="${RUNNER_DIR:-$HOME/sdk-index-runner}"
LABELS="sdk-index"   # the defaults add self-hosted, macOS and ARM64
MIN_FREE_GB=50
DRY=""
case "${1:-}" in
  "") ;;
  --dry-run) DRY=1 ;;
  *) echo "usage: RUNNER_REG_TOKEN=... setup-runner.sh [--dry-run]" >&2; exit 2 ;;
esac

step() { echo "+ $*"; }
run() { step "$@"; [ -n "$DRY" ] || "$@"; }

[ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] || { echo "error: this script is for macOS on Apple silicon" >&2; exit 1; }
if [ -z "$DRY" ]; then
  [ -n "${RUNNER_REG_TOKEN:-}" ] || { echo "error: set RUNNER_REG_TOKEN" >&2; exit 1; }
  free_gb=$(df -g "$HOME" | awk 'NR==2 {print $4}')
  [ "$free_gb" -ge "$MIN_FREE_GB" ] || { echo "error: only ${free_gb} GB free; need $MIN_FREE_GB" >&2; exit 1; }
  [ ! -e "$RUNNER_DIR/.runner" ] || { echo "error: $RUNNER_DIR already has a registered runner (remove it first; see docs/sdk-index-runner.md)" >&2; exit 1; }
fi
[ -x "$HOME/.local/bin/heavy" ] || echo "warning: $HOME/.local/bin/heavy not found; the workflow needs it" >&2

ARCHIVE="actions-runner-osx-arm64-${RUNNER_VERSION}.tar.gz"
URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${ARCHIVE}"
SHA_URL="https://api.github.com/repos/actions/runner/releases/tags/v${RUNNER_VERSION}"

run mkdir -p "$RUNNER_DIR"
if [ -n "$DRY" ]; then
  step "curl -fsSL -o $RUNNER_DIR/$ARCHIVE $URL"
  step "verify the archive's SHA-256 against the digest on the release ($SHA_URL)"
  step "tar xzf $RUNNER_DIR/$ARCHIVE -C $RUNNER_DIR && rm $RUNNER_DIR/$ARCHIVE"
  step "(cd $RUNNER_DIR && ./config.sh --unattended --url https://github.com/$RUNNER_REPO --token \$RUNNER_REG_TOKEN --name <host>-sdk-index --labels $LABELS --work _work --replace)"
  step "(cd $RUNNER_DIR && ./svc.sh install && ./svc.sh start && ./svc.sh status)"
  exit 0
fi

cd "$RUNNER_DIR"
curl -fsSL -o "$ARCHIVE" "$URL"
want="$(curl -fsSL "$SHA_URL" | python3 -I -c '
import json,sys
name=sys.argv[1]
for a in json.load(sys.stdin)["assets"]:
    if a["name"]==name: print(a.get("digest","").removeprefix("sha256:"))
' "$ARCHIVE")"
[ -n "$want" ] || { echo "error: the release lists no SHA-256 for $ARCHIVE" >&2; rm -f "$ARCHIVE"; exit 1; }
got="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
[ "$got" = "$want" ] || { echo "error: checksum mismatch for $ARCHIVE" >&2; rm -f "$ARCHIVE"; exit 1; }
tar xzf "$ARCHIVE" && rm "$ARCHIVE"

# config.sh takes the token only as an argument (no env or stdin option), so it is visible to `ps` for this
# one-hour, single-use token's few seconds of life. The script itself never takes it from argv.
./config.sh --unattended --url "https://github.com/$RUNNER_REPO" --token "$RUNNER_REG_TOKEN" \
  --name "$(hostname -s)-sdk-index" --labels "$LABELS" --work _work --replace
unset RUNNER_REG_TOKEN
./svc.sh install
./svc.sh start
./svc.sh status
