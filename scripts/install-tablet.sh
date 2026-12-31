#!/usr/bin/env bash
set -euo pipefail

APACHE_ONLY=0
SKIP_CODESIGN=0
RE_ENROLL=0

for arg in "$@"; do
  case "$arg" in
    --apache-only) APACHE_ONLY=1 ;;
    --skip-codesign) SKIP_CODESIGN=1 ;;
    --re-enroll) RE_ENROLL=1 ;;
    -h|--help)
      echo "用法: bash scripts/install-tablet.sh [--apache-only] [--skip-codesign] [--re-enroll]"
      echo "  一键在一加平板 2 Pro (macOS) 上完成依赖检查、本机签名证书、模型下载、编译、PAM/守护进程安装与权限引导。"
      echo "  --apache-only    仅下载并使用 100% Apache-2.0 协议模型 (YuNet + MiniFASNetV2 + SFace)"
      echo "  --skip-codesign  跳过生成本机固定签名证书（回退 ad-hoc + Hardened Runtime）"
      echo "  --re-enroll      即使已有模板也重新追加录入一轮人脸"
      exit 0
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "✗ 当前系统不是 macOS ($(uname -s))。请在一加平板 2 Pro 的 macOS「终端.app」中运行此脚本。"
  exit 1
fi

if [[ "$(uname -m)" != "arm64" ]]; then
  echo "✗ 当前架构不是 arm64 ($(uname -m))，此项目仅支持 Apple Silicon / ARM64 macOS 环境。"
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/7] 检查编译工具链与 onnxruntime 依赖..."
if ! command -v swiftc >/dev/null 2>&1 || ! command -v clang >/dev/null 2>&1; then
  echo "✗ 未检测到 swiftc / clang，请先运行: xcode-select --install"
  exit 1
fi

if [[ -f "$ROOT_DIR/vendor/onnxruntime/lib/libonnxruntime.dylib" ]]; then
  echo "✓ 检测到本地预编译 ONNX Runtime ($ROOT_DIR/vendor/onnxruntime)"
elif [[ -f "/opt/homebrew/opt/onnxruntime/lib/libonnxruntime.dylib" ]]; then
  echo "✓ 检测到 Homebrew ONNX Runtime (/opt/homebrew/opt/onnxruntime)"
else
  echo "· 未安装 Homebrew onnxruntime，自动拉取微软官方预编译 macOS arm64 ONNX Runtime..."
  bash "$ROOT_DIR/scripts/download-onnxruntime.sh"
fi
echo "✓ 工具链与 onnxruntime 已就绪"

echo ""
echo "==> [2/7] 配置本机固定代码签名证书..."
if [[ "$SKIP_CODESIGN" -eq 0 ]]; then
  bash "$ROOT_DIR/scripts/setup-codesign.sh" || echo "· 固定证书未生效，将自动回退 ad-hoc + Hardened Runtime 签名"
else
  echo "· 已按参数跳过固定证书生成"
fi

echo ""
echo "==> [3/7] 下载并校验 ONNX 人脸检测、静默活体与识别模型..."
if [[ "$APACHE_ONLY" -eq 1 ]]; then
  bash "$ROOT_DIR/scripts/download-models.sh" --apache-only
else
  bash "$ROOT_DIR/scripts/download-models.sh"
fi

echo ""
echo "==> [4/7] 编译 erhai-face 与 pam_erhaiface.so..."
make clean
make

echo ""
echo "==> [5/7] 安装二进制、root:wheel 隔离运行时库与 sudo PAM 模块..."
bash "$ROOT_DIR/scripts/install-sudo.sh"

if [[ "$APACHE_ONLY" -eq 1 ]]; then
  /usr/local/bin/erhai-face config --set engine=sface >/dev/null
  echo "✓ 已自动切换识别引擎为 Apache-2.0 SFace"
fi

echo ""
echo "==> [6/7] 安装并启动锁屏与弹窗自动刷脸守护进程..."
bash "$ROOT_DIR/scripts/install-daemon.sh"
sleep 0.6
/usr/local/bin/erhai-face request-camera || true
/usr/local/bin/erhai-face check-accessibility --prompt || true

echo ""
echo "==> [7/7] 检查人脸模板与解锁密码配置..."
TPL_FILE="${HOME}/.config/erhai-face/templates.json"
if [[ "$RE_ENROLL" -eq 1 || ! -s "$TPL_FILE" ]]; then
  read -r -p "现在开始录入 5 张人脸样本吗？(请先在系统弹窗中允许摄像头权限) [Y/n] " ans || ans="y"
  if [[ ! "$ans" =~ ^[Nn]$ ]]; then
    /usr/local/bin/erhai-face enroll --samples 5
  fi
else
  echo "✓ 检测到已有人脸模板 ($TPL_FILE)，如需追加样本可运行: erhai-face enroll"
fi

if ! security find-generic-password -s "com.erhai.face-unlock" -a "$USER" >/dev/null 2>&1; then
  read -r -p "是否现在将登录密码存入 Keychain 以启用锁屏自动解锁与系统弹窗刷脸？[Y/n] " pwd_ans || pwd_ans="y"
  if [[ ! "$pwd_ans" =~ ^[Nn]$ ]]; then
    /usr/local/bin/erhai-face set-password
  fi
else
  echo "✓ Keychain 中已存在解锁密码"
fi

echo ""
echo "=================================================="
/usr/local/bin/erhai-face status
echo "=================================================="
echo "✓ 安装完成！请在「系统设置 → 隐私与安全性」确认已勾选「摄像头」与「辅助功能」中的 erhai-face。"
echo "  测试终端刷脸: 新开终端执行  sudo -k && sudo echo OK"
echo "  预览解锁动效: 执行          erhai-face hud-demo"
