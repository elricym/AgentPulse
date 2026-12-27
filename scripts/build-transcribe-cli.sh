#!/usr/bin/env bash
# Builds transcribe.cpp's `transcribe-cli` (Metal on Apple Silicon) at a pinned commit, used by the
# local voice-input engine. The result is cached under .build/, so only the first build needs the
# network and ~1 min of compile time. Prints the binary path on success.
set -euo pipefail

TRANSCRIBE_CPP_TAG="v0.6.0"
TRANSCRIBE_CPP_COMMIT="fcdf11ce393741db1bf7a84c9d3b6d74c6684866"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="$PROJECT_DIR/.build/transcribe-cpp-$TRANSCRIBE_CPP_COMMIT"
SRC_DIR="$WORK_DIR/src"
BIN="$WORK_DIR/bin/transcribe-cli"

if [[ -x "$BIN" ]]; then
  echo "$BIN"
  exit 0
fi

command -v cmake >/dev/null || { echo "cmake not found (brew install cmake)" >&2; exit 1; }

if [[ ! -d "$SRC_DIR/.git" ]]; then
  rm -rf "$SRC_DIR"
  mkdir -p "$WORK_DIR"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$TRANSCRIBE_CPP_TAG" \
    https://github.com/handy-computer/transcribe.cpp.git "$SRC_DIR" >&2
fi

actual="$(git -C "$SRC_DIR" rev-parse HEAD)"
if [[ "$actual" != "$TRANSCRIBE_CPP_COMMIT" ]]; then
  echo "transcribe.cpp $TRANSCRIBE_CPP_TAG resolved to $actual, expected $TRANSCRIBE_CPP_COMMIT" >&2
  exit 1
fi

echo "Building transcribe-cli ($TRANSCRIBE_CPP_TAG)..." >&2
cmake -S "$SRC_DIR" -B "$WORK_DIR/cmake" -DCMAKE_BUILD_TYPE=Release >"$WORK_DIR/cmake.log" 2>&1
cmake --build "$WORK_DIR/cmake" --target transcribe-cli -j "$(sysctl -n hw.ncpu)" >>"$WORK_DIR/cmake.log" 2>&1 || {
  tail -20 "$WORK_DIR/cmake.log" >&2
  exit 1
}

mkdir -p "$(dirname "$BIN")"
cp "$WORK_DIR/cmake/bin/transcribe-cli" "$BIN"
echo "$BIN"
