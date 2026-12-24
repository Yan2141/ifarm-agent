#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/dist}"
WORK_DIR="$SCRIPT_DIR/build"
APP_DIR="$WORK_DIR/Payload/iFarmAgent.app"

rm -rf "$WORK_DIR"
mkdir -p "$APP_DIR" "$OUT_DIR"

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "[iFarmAgent] iOS SDK: $SDK_PATH"

xcrun --sdk iphoneos clang \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -c "$ROOT_DIR/common/IFarmH264Server.m" \
    -o "$WORK_DIR/IFarmH264Server.o"

xcrun --sdk iphoneos clang++ \
    -arch arm64 \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=14.0 \
    -std=c++17 \
    -fobjc-arc \
    -O2 \
    -I"$ROOT_DIR/common" \
    -I"$SCRIPT_DIR" \
    "$ROOT_DIR/common/IFarmHidTouchCore.mm" \
    "$WORK_DIR/IFarmH264Server.o" \
    "$SCRIPT_DIR/IFarmStandaloneServer.mm" \
    "$SCRIPT_DIR/main.mm" \
    -framework UIKit \
    -framework Foundation \
    -framework CoreGraphics \
    -framework AVFoundation \
    -framework Accelerate \
    -framework VideoToolbox \
    -framework CoreVideo \
    -framework CoreMedia \
    -framework MediaToolbox \
    -framework IOSurface \
    -framework QuartzCore \
    -lc++ \
    -o "$APP_DIR/iFarmAgent"

cp "$SCRIPT_DIR/Info.plist" "$APP_DIR/Info.plist"

if command -v ldid >/dev/null 2>&1; then
    echo "[iFarmAgent] Signing with ldid + TrollStore entitlements..."
    ldid -S"$SCRIPT_DIR/entitlements.plist" "$APP_DIR/iFarmAgent"
else
    echo "[iFarmAgent] WARNING: ldid not found!"
    exit 1
fi

rm -f "$OUT_DIR/iFarmAgent-TrollStore.tipa"
(cd "$WORK_DIR" && zip -qr "$OUT_DIR/iFarmAgent-TrollStore.tipa" Payload)
echo "[OK] Built: $OUT_DIR/iFarmAgent-TrollStore.tipa"
ls -lh "$OUT_DIR/iFarmAgent-TrollStore.tipa"
