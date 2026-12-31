#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="$ROOT_DIR/vendor/onnxruntime"
ORT_VER="1.32.0"
ORT_ARCHIVE="onnxruntime-osx-arm64-${ORT_VER}.tgz"
ORT_URL="https://github.com/microsoft/onnxruntime/releases/download/v${ORT_VER}/${ORT_ARCHIVE}"
ORT_SHA="8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043"

if [[ -f "$VENDOR_DIR/lib/libonnxruntime.dylib" && -f "$VENDOR_DIR/include/onnxruntime_c_api.h" ]]; then
  echo "✓ 本地预编译 ONNX Runtime 已就绪 ($VENDOR_DIR)"
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

TGZ_PATH="$TMP_DIR/$ORT_ARCHIVE"
echo "正在下载官方预编译 macOS arm64 ONNX Runtime v${ORT_VER}（免安装 Homebrew）..."
curl -fL --retry 3 --connect-timeout 15 -o "$TGZ_PATH" "$ORT_URL"

ACTUAL_SHA="$(shasum -a 256 "$TGZ_PATH" | awk '{print $1}')"
if [[ "$ACTUAL_SHA" != "$ORT_SHA" ]]; then
  echo "✗ ONNX Runtime SHA-256 校验失败！"
  echo "  期望: $ORT_SHA"
  echo "  实际: $ACTUAL_SHA"
  exit 1
fi
echo "✓ SHA-256 校验通过: $ORT_ARCHIVE"

tar -xzf "$TGZ_PATH" -C "$TMP_DIR"
UNPACKED="$TMP_DIR/onnxruntime-osx-arm64-${ORT_VER}"

rm -rf "$VENDOR_DIR"
mkdir -p "$VENDOR_DIR/include" "$VENDOR_DIR/lib"
cp -R "$UNPACKED/include/"* "$VENDOR_DIR/include/"
cp -P "$UNPACKED/lib/libonnxruntime"*.dylib "$VENDOR_DIR/lib/"
cp "$UNPACKED/LICENSE" "$VENDOR_DIR/LICENSE" 2>/dev/null || true

echo "✓ ONNX Runtime v${ORT_VER} 已解压至 $VENDOR_DIR"
