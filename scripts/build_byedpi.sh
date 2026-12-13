#!/usr/bin/env bash
# Builds the DPI-bypass core (byedpi/, hufrea/byedpi v0.17.3, MIT) for every Android ABI into
# the app's jniLibs, as libbyedpi.so so Android installs it next to the app's native libraries
# (where it may be executed). Needs the Android NDK.
set -euo pipefail
cd "$(dirname "$0")/../byedpi"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:?Set ANDROID_HOME to the Android SDK}}"
NDK="${ANDROID_NDK_HOME:-$(ls -d "$SDK"/ndk/* | sort -V | tail -1)}"
HOST=$(ls "$NDK/toolchains/llvm/prebuilt" | head -1)
BIN="$NDK/toolchains/llvm/prebuilt/$HOST/bin"
API=24
OUT=../android/app/src/main/jniLibs
EXT=""; [[ "$HOST" == windows* ]] && EXT=".cmd"

CFLAGS="-D_DEFAULT_SOURCE -std=c99 -O2 -Wall -Wno-unused -Wextra -Wno-unused-parameter -pedantic"
SRC="packets.c main.c conev.c proxy.c desync.c mpool.c extend.c"

build() { # abi clang-target
  mkdir -p "$OUT/$1"
  echo "building $1"
  "$BIN/$2$API-clang$EXT" $CFLAGS -o "$OUT/$1/libbyedpi.so" $SRC
}

build arm64-v8a aarch64-linux-android
build armeabi-v7a armv7a-linux-androideabi
build x86_64 x86_64-linux-android
ls -la "$OUT"/*/libbyedpi.so
