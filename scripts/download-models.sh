#!/usr/bin/env bash
set -euo pipefail

APACHE_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --apache-only) APACHE_ONLY=1 ;;
    -h|--help)
      echo "用法: bash scripts/download-models.sh [--apache-only]"
      echo "  默认下载 YuNet 检测 + MiniFASNetV2 静默活体 + SFace (Apache-2.0) + MobileFaceNet w600k_mbf。"
      echo "  加 --apache-only 仅下载 100% Apache-2.0 许可模型（跳过非商用许可的 w600k_mbf.onnx）。"
      exit 0
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/Models"
mkdir -p "$MODELS_DIR"

# 1. Face Detection: OpenCV Zoo YuNet (Apache-2.0)
YUNET_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx"
YUNET_SHA="8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"

# 2. Silent Anti-Spoofing: Facenox MiniFASNetV2-SE 98.20% (Apache-2.0)
FAS_URL="https://github.com/facenox/face-antispoof-onnx/raw/main/models/best/98.20/best_model.onnx"
FAS_SHA="af2381b88f38769222ed93379e12444e2a50814575de1c46170de570c55a42b6"

# 3. Face Recognition (Apache-2.0 alternative): OpenCV Zoo SFace 128-dim
SFACE_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx"
SFACE_SHA="0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"

# 4. Face Recognition (Default 512-dim): InsightFace buffalo_s MobileFaceNet (non-commercial research license)
MBF_URL="https://huggingface.co/deepghs/insightface/resolve/main/buffalo_s/w600k_mbf.onnx"
MBF_URL_MIRROR="https://hf-mirror.com/deepghs/insightface/resolve/main/buffalo_s/w600k_mbf.onnx"
MBF_SHA="9cc6e4a75f0e2bf0b1aed94578f144d15175f357bdc05e815e5c4a02b319eb4f"

verify_sha() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "✗ SHA-256 校验失败: $file"
    echo "  期望: $expected"
    echo "  实际: $actual"
    exit 1
  fi
  echo "✓ 校验通过: $(basename "$file")"
}

download_file() {
  local dest="$1"
  local url="$2"
  local expected_sha="$3"
  local fallback="${4:-}"

  if [[ -f "$dest" ]]; then
    local existing_sha
    existing_sha="$(shasum -a 256 "$dest" | awk '{print $1}')"
    if [[ "$existing_sha" == "$expected_sha" ]]; then
      echo "✓ 已存在且校验通过: $(basename "$dest")"
      return 0
    fi
  fi

  local tmp="${dest}.tmp"
  rm -f "$tmp"
  echo "正在下载 $(basename "$dest")..."
  if curl -fL --retry 3 --connect-timeout 15 -o "$tmp" "$url"; then
    mv "$tmp" "$dest"
  elif [[ -n "$fallback" ]]; then
    echo "主地址下载失败，尝试镜像: $fallback"
    curl -fL --retry 3 --connect-timeout 15 -o "$tmp" "$fallback"
    mv "$tmp" "$dest"
  else
    rm -f "$tmp"
    exit 1
  fi
  verify_sha "$dest" "$expected_sha"
}

download_file "$MODELS_DIR/yunet.onnx" "$YUNET_URL" "$YUNET_SHA"
download_file "$MODELS_DIR/minifasnet_v2.onnx" "$FAS_URL" "$FAS_SHA"
download_file "$MODELS_DIR/sface.onnx" "$SFACE_URL" "$SFACE_SHA"

if [[ "$APACHE_ONLY" -eq 0 ]]; then
  echo "提示：w600k_mbf.onnx 来自 InsightFace buffalo_s，请遵守上游非商用研究许可（若只需 Apache-2.0 模型可加 --apache-only 并设置 engine=sface）。"
  download_file "$MODELS_DIR/w600k_mbf.onnx" "$MBF_URL" "$MBF_SHA" "$MBF_URL_MIRROR"
else
  echo "· 已启用 --apache-only：跳过非商用许可的 w600k_mbf.onnx（安装后请运行: erhai-face config --set engine=sface）"
fi

echo ""
echo "✓ 模型下载完成，保存在: $MODELS_DIR"
