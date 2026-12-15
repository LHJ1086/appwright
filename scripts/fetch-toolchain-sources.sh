#!/usr/bin/env bash
# Fetch only the repositories used by the Appwright toolchain build.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/work/src"
mkdir -p "$SRC"

fetch() {
  local directory=$1 repository=$2 revision=$3 path
  path="$SRC/$directory"
  if [[ ! -d "$path/.git" ]]; then
    git init --quiet "$path"
    git -C "$path" remote add origin "https://github.com/swiftlang/$repository.git"
  fi
  if ! git -C "$path" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$path" fetch --quiet --depth 1 origin "$revision"
  fi
  if [[ "$(git -C "$path" rev-parse --verify HEAD 2>/dev/null || true)" != "$revision" ]]; then
    git -C "$path" checkout --quiet --detach "$revision"
  fi
  printf '%s %s\n' "$directory" "$revision"
}

apply_patch() {
  local directory=$1 patch="$ROOT/patches/$2"
  if ! git -C "$SRC/$directory" apply --reverse --check "$patch" 2>/dev/null; then
    git -C "$SRC/$directory" apply "$patch"
  fi
}

fetch swift swift 83eb12448e4323abbf81b0153dced2faff02d22f
fetch llvm-project llvm-project fb5f84d903a3b4e7aea15cd5666598a46f56c833
fetch cmark swift-cmark 924936d0427cb25a61169739a7660230bffa6ea6
fetch swift-syntax swift-syntax 050f1a346fbbac0ca2cfb15a95274f7bd1cf0ccf
fetch swift-corelibs-libdispatch swift-corelibs-libdispatch 2017c8a7ed86a201604cec55cd648b725afadab5
fetch swift-experimental-string-processing swift-experimental-string-processing 7581e7b803d2ccc58409e45e1bfde40146cb8e41

apply_patch swift swift-0001-compiler-swiftsyntax-static-option.patch
apply_patch llvm-project llvm-0001-lld-macho-remove-platform-killswitch.patch
