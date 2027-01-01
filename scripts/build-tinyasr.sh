#!/usr/bin/env bash
# Build the pinned TinyASR static library (Apache-2.0, https://github.com/dkaraush/tinyasr) and stage it with its
# header and Silero VAD model (MIT) into libs/hex/host/vendor/tinyasr/. macOS and Linux; needs cargo (Rust 1.85+).
#
# Usage: scripts/build-tinyasr.sh [--force] [--arch arm64|aarch64|x86_64]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

TINYASR_GIT_URL="${TINYASR_GIT_URL:-https://github.com/dkaraush/tinyasr.git}"
TINYASR_COMMIT="c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
VAD_GZ_SHA256="4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13"

FORCE=0
ARCH="$(uname -m)"
while [ $# -gt 0 ]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --arch) ARCH="${2:?--arch requires arm64, aarch64, or x86_64}"; shift 2 ;;
    *) echo "usage: scripts/build-tinyasr.sh [--force] [--arch arm64|aarch64|x86_64]" >&2; exit 2 ;;
  esac
done
OS="$(uname -s)"
case "$OS:$ARCH" in
  Darwin:arm64|Darwin:aarch64) TARGET=aarch64-apple-darwin ;;
  Darwin:x86_64)               TARGET=x86_64-apple-darwin ;;
  Linux:x86_64|Linux:amd64)    TARGET=x86_64-unknown-linux-gnu ;;
  Linux:aarch64|Linux:arm64)   TARGET=aarch64-unknown-linux-gnu ;;
  Darwin:*|Linux:*)
    echo "build-tinyasr.sh: unsupported arch '$ARCH' for $OS" >&2; exit 2 ;;
  *)
    echo "build-tinyasr.sh: TinyASR is macOS/Linux-only for now; nothing to do."; exit 0 ;;
esac

DEST="$ROOT/libs/hex/host/vendor/tinyasr"
STAMP="$TINYASR_COMMIT $TARGET"
if [ "$FORCE" = 0 ] && [ -f "$DEST/lib/libtinyasr.a" ] && [ "$(cat "$DEST/.stamp" 2>/dev/null || true)" = "$STAMP" ]; then
  echo "build-tinyasr.sh: up to date ($STAMP)"
  exit 0
fi
export PATH="$HOME/.cargo/bin:$PATH"
command -v cargo >/dev/null 2>&1 || { echo "build-tinyasr.sh: cargo not found; install Rust from https://rustup.rs" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/tinyasr-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# The repository carries over 1 GB of model packs: fetch only the pinned commit, and only the files we need.
git init -q "$WORK/src"
cd "$WORK/src"
git remote add origin "$TINYASR_GIT_URL"
git config remote.origin.promisor true
git config remote.origin.partialclonefilter blob:none
git sparse-checkout set --no-cone /Cargo.toml /LICENSE /src/ /include/ /models/silero_vad.onnx.gz
git fetch -q --depth 1 --filter=blob:none origin "$TINYASR_COMMIT"
git checkout -q --detach FETCH_HEAD
[ "$(git rev-parse HEAD)" = "$TINYASR_COMMIT" ] || { echo "build-tinyasr.sh: commit mismatch" >&2; exit 1; }
if command -v sha256sum >/dev/null 2>&1; then
  echo "$VAD_GZ_SHA256  models/silero_vad.onnx.gz" | sha256sum -c - >/dev/null
else
  echo "$VAD_GZ_SHA256  models/silero_vad.onnx.gz" | shasum -a 256 -c - >/dev/null
fi

if [ "$OS" = Darwin ]; then
  MACOSX_DEPLOYMENT_TARGET=15.0 cargo build -q --release --features c-api --target "$TARGET" --target-dir "$WORK/target"
else
  # Drop unwind/gimli bloat so libtinyasr.a stays well under Blood's 16 MB verdict-cache limit.
  CARGO_PROFILE_RELEASE_LTO=fat CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_PANIC=abort \
    cargo build -q --release --features c-api --target "$TARGET" --target-dir "$WORK/target"
fi

mkdir -p "$DEST/lib" "$DEST/include"
rm -f "$DEST/.stamp"
if [ "$OS" = Linux ]; then
  # Partially link and GC unused stdlib sections, keeping only the C API symbols so the archive
  # stays under Blood's 16 MB verdict-cache limit and cannot collide with other Rust static libs.
  RAW_LIB="$WORK/target/$TARGET/release/libtinyasr.a"
  UFLAGS=()
  while IFS= read -r sym; do
    [ -n "$sym" ] && UFLAGS+=(-u "$sym")
  done < <(nm -g --defined-only "$RAW_LIB" 2>/dev/null | awk '$2=="T" && ($3 ~ /^tinyasr_/ || $3 ~ /^tinylid_/) {print $3}' | sort -u)
  ld -r --gc-sections "${UFLAGS[@]}" --start-group "$RAW_LIB" --end-group -o "$WORK/tinyasr.o"
  objcopy --wildcard --keep-global-symbol='tinyasr_*' --keep-global-symbol='tinylid_*' "$WORK/tinyasr.o"
  strip --strip-unneeded "$WORK/tinyasr.o"
  rm -f "$DEST/lib/libtinyasr.a"
  ar rcs "$DEST/lib/libtinyasr.a" "$WORK/tinyasr.o"
else
  cp "$WORK/target/$TARGET/release/libtinyasr.a" "$DEST/lib/libtinyasr.a"
  # Drop debug info: above 16 MB, Blood stops caching test verdicts for every package that links this archive.
  strip -S "$DEST/lib/libtinyasr.a" 2>/dev/null
fi
cp include/tinyasr.h LICENSE "$DEST/include/"
gunzip -c models/silero_vad.onnx.gz > "$DEST/include/silero_vad.onnx"
printf '%s\n' "$STAMP" > "$DEST/.stamp"
echo "build-tinyasr.sh: installed TinyASR ($STAMP) into $DEST"
