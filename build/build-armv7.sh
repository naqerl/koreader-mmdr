#!/bin/sh
# Cross-compile mmdr (mermaid-rs-renderer) for Kindle-class armv7 hard-float.
#
# Produces two binaries in $1 (default ./out):
#   mmdr-svg   -- no default features, --features cli   (SVG only, ~4.5 MB)
#   mmdr-full  -- default features                      (adds resvg/PNG, ~5.7 MB)
#
# Requires: build-essential pkg-config curl git, gcc-arm-linux-gnueabihf,
#           libc6-dev-armhf-cross, rustup with the armv7 target added.
# Verified on Debian 12 / Ubuntu 24.04, mmdr v0.3.1, rust stable.
set -e

OUT=${1:-./out}
TARGET=armv7-unknown-linux-gnueabihf
VERSION=${MMDR_VERSION:-v0.3.1}
SRC=${MMDR_SRC:-/tmp/mmdr-src}

mkdir -p "$OUT"
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_ARMV7_UNKNOWN_LINUX_GNUEABIHF_LINKER=arm-linux-gnueabihf-gcc

rustup target add "$TARGET"

if [ ! -d "$SRC" ]; then
	git clone -q --depth 1 --branch "$VERSION" \
		https://github.com/1jehuang/mermaid-rs-renderer.git "$SRC"
fi

cd "$SRC"

s=$(date +%s)
cargo build --release --target "$TARGET" --no-default-features --features cli
echo "SVG_BUILD_SECONDS=$(( $(date +%s) - s ))"
cp "target/$TARGET/release/mmdr" "$OUT/mmdr-svg"

s=$(date +%s)
cargo build --release --target "$TARGET"
echo "FULL_BUILD_SECONDS=$(( $(date +%s) - s ))"
cp "target/$TARGET/release/mmdr" "$OUT/mmdr-full"

arm-linux-gnueabihf-strip "$OUT/mmdr-svg" "$OUT/mmdr-full" 2>/dev/null || \
	strip "$OUT/mmdr-svg" "$OUT/mmdr-full"

file "$OUT/mmdr-svg" "$OUT/mmdr-full"
ls -l "$OUT/mmdr-svg" "$OUT/mmdr-full"
sha256sum "$OUT/mmdr-svg" "$OUT/mmdr-full"
