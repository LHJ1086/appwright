#!/usr/bin/env bash
# The iPhone cross-build runs these two tools on the macOS host.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT="$ROOT/work/build/host-tablegen"
TC_BIN=$(dirname "$(xcrun -f clang)")
export CMAKE_POLICY_VERSION_MINIMUM=3.5

if [[ "${1:-}" != build ]]; then
  cmake -G Ninja -S "$ROOT/work/src/llvm-project/llvm" -B "$OUT" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_SYSROOT="$(xcrun --sdk macosx --show-sdk-path)" \
    -DCMAKE_C_COMPILER="$TC_BIN/clang" -DCMAKE_CXX_COMPILER="$TC_BIN/clang++" \
    -DLLVM_ENABLE_PROJECTS=clang -DLLVM_TARGETS_TO_BUILD=AArch64 \
    -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBPFM=OFF
fi

if [[ "${1:-}" != configure ]]; then
  ninja -C "$OUT" -j "${JOBS_N:-2}" llvm-tblgen clang-tblgen
fi
