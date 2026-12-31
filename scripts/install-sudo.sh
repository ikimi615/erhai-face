#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN_SRC="$ROOT_DIR/build/erhai-face"
PAM_SRC="$ROOT_DIR/build/pam_erhaiface.so"
ENTITLEMENTS="$ROOT_DIR/Entitlements.plist"
BIN_DST="/usr/local/bin/erhai-face"
PAM_DIR="/usr/local/lib/pam"
PAM_DST="$PAM_DIR/pam_erhaiface.so"
BUNDLED_LIB_DIR="/usr/local/lib/erhai-face"
VENDOR_ORT_LIB="$ROOT_DIR/vendor/onnxruntime/lib"
BREW_ORT_LIB="/opt/homebrew/opt/onnxruntime/lib"
SUDO_LOCAL="/etc/pam.d/sudo_local"
PAM_LINE="auth       sufficient     /usr/local/lib/pam/pam_erhaiface.so"

CERT_NAME="Erhai Face Local Signer"
DETECTED_CERT="$(security find-identity -v -p codesigning 2>/dev/null | grep -F "$CERT_NAME" | head -n1 | awk '{print $2}' || true)"
CODESIGN_ID="${CODESIGN_ID:-${DETECTED_CERT:--}}"

resolve_real_file() {
  local target="$1"
  while [[ -L "$target" ]]; do
    local dir
    dir="$(cd -P "$(dirname "$target")" && pwd)"
    target="$(readlink "$target")"
    [[ "$target" != /* ]] && target="$dir/$target"
  done
  printf "%s/%s\n" "$(cd -P "$(dirname "$target")" && pwd)" "$(basename "$target")"
}

if [[ ! -f "$BIN_SRC" || ! -f "$PAM_SRC" ]]; then
  echo "未找到编译产物，请先运行 make"
  exit 1
fi

echo "正在安装 erhai-face 到 $BIN_DST (root:wheel 0755)..."
sudo install -d -m 0755 -o root -g wheel /usr/local/bin "$PAM_DIR" "$BUNDLED_LIB_DIR" /usr/local/share/erhai-face
sudo install -m 0755 -o root -g wheel "$BIN_SRC" "$BIN_DST"
sudo install -m 0644 -o root -g wheel "$PAM_SRC" "$PAM_DST"

ORT_SRC_LIB=""
if [[ -f "$VENDOR_ORT_LIB/libonnxruntime.dylib" ]]; then
  ORT_SRC_LIB="$VENDOR_ORT_LIB"
elif [[ -f "$BREW_ORT_LIB/libonnxruntime.dylib" ]]; then
  ORT_SRC_LIB="$BREW_ORT_LIB"
fi

# Bundle libonnxruntime into root:wheel-protected /usr/local/lib/erhai-face and strip user-writable rpaths
if [[ -n "$ORT_SRC_LIB" ]]; then
  echo "正在将 libonnxruntime 隔离封装到 $BUNDLED_LIB_DIR (root:wheel 0644)..."
  if [[ -e "$ORT_SRC_LIB/libonnxruntime.1.dylib" ]]; then
    ORT_REAL="$(resolve_real_file "$ORT_SRC_LIB/libonnxruntime.1.dylib")"
  else
    ORT_REAL="$(resolve_real_file "$ORT_SRC_LIB/libonnxruntime.dylib")"
  fi
  ORT_REAL_BASE="$(basename "$ORT_REAL")"
  sudo install -m 0644 -o root -g wheel "$ORT_REAL" "$BUNDLED_LIB_DIR/$ORT_REAL_BASE"

  # Determine the linked install name recorded inside erhai-face
  LINKED_ORT="$(otool -L "$BIN_DST" | awk '/libonnxruntime/ {print $1; exit}')"
  LINKED_BASE="$(basename "${LINKED_ORT:-libonnxruntime.1.dylib}")"

  sudo install_name_tool -id "@rpath/$LINKED_BASE" "$BUNDLED_LIB_DIR/$ORT_REAL_BASE" 2>/dev/null || true
  if [[ "$LINKED_BASE" != "$ORT_REAL_BASE" ]]; then
    sudo ln -sfn "$ORT_REAL_BASE" "$BUNDLED_LIB_DIR/$LINKED_BASE"
  fi
  if [[ "$ORT_REAL_BASE" != "libonnxruntime.dylib" && "$LINKED_BASE" != "libonnxruntime.dylib" ]]; then
    sudo ln -sfn "$ORT_REAL_BASE" "$BUNDLED_LIB_DIR/libonnxruntime.dylib"
  fi
  sudo codesign --force --sign "$CODESIGN_ID" "$BUNDLED_LIB_DIR/$ORT_REAL_BASE"

  # Rewrite any direct path reference to @rpath and remove untrusted user-writable rpaths
  if [[ -n "$LINKED_ORT" && "$LINKED_ORT" != "@rpath/"* ]]; then
    sudo install_name_tool -change "$LINKED_ORT" "@rpath/$LINKED_BASE" "$BIN_DST"
  fi
  sudo install_name_tool -delete_rpath "$ORT_SRC_LIB" "$BIN_DST" 2>/dev/null || true
  sudo install_name_tool -delete_rpath "$VENDOR_ORT_LIB" "$BIN_DST" 2>/dev/null || true
  sudo install_name_tool -delete_rpath "$BREW_ORT_LIB" "$BIN_DST" 2>/dev/null || true
  sudo install_name_tool -add_rpath "$BUNDLED_LIB_DIR" "$BIN_DST" 2>/dev/null || true
fi

# Re-sign installed binary with Hardened Runtime + Camera/Library entitlements after rpath hardening
sudo codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$CODESIGN_ID" --identifier com.erhai.face-unlock "$BIN_DST"

if [[ -d "$ROOT_DIR/Resources" ]]; then
  echo "正在安装 Glance 动画资源到 /usr/local/share/erhai-face/..."
  sudo install -m 0644 -o root -g wheel "$ROOT_DIR/Resources/"* /usr/local/share/erhai-face/
fi
if compgen -G "$ROOT_DIR/Models/*.onnx" >/dev/null; then
  echo "正在安装 ONNX 人脸与活体模型到 /usr/local/share/erhai-face/models/..."
  sudo install -d -m 0755 -o root -g wheel /usr/local/share/erhai-face/models
  sudo install -m 0644 -o root -g wheel "$ROOT_DIR/Models/"*.onnx /usr/local/share/erhai-face/models/
else
  echo "提示：未检测到 Models/*.onnx，跳过 ONNX 模型安装（可先运行 make download-models 获得极速推理与静默活体防伪）。"
fi

if [[ ! -f "$SUDO_LOCAL" ]]; then
  echo "正在创建 $SUDO_LOCAL..."
  printf "# sudo_local: local config file which survives system update and is included for sudo\n%s\n" "$PAM_LINE" | sudo tee "$SUDO_LOCAL" >/dev/null
  sudo chmod 0644 "$SUDO_LOCAL"
  sudo chown root:wheel "$SUDO_LOCAL"
elif ! grep -q "pam_erhaiface.so" "$SUDO_LOCAL"; then
  echo "正在向 $SUDO_LOCAL 顶部添加 pam_erhaiface.so..."
  TMP_FILE="$(mktemp)"
  {
    printf "%s\n" "$PAM_LINE"
    cat "$SUDO_LOCAL"
  } > "$TMP_FILE"
  sudo install -m 0644 -o root -g wheel "$TMP_FILE" "$SUDO_LOCAL"
  rm -f "$TMP_FILE"
else
  echo "$SUDO_LOCAL 中已包含 pam_erhaiface.so，跳过修改。"
fi

echo "✓ sudo 人脸认证模块与受保护运行时安装完成！（签名身份: ${CODESIGN_ID}）"
echo "提示："
echo "  1. 先运行 erhai-face enroll 录入人脸"
echo "  2. 新开一个终端窗口测试: sudo -k && sudo echo OK"
echo "  3. 如需临时关闭: erhai-face pause；彻底卸载: make uninstall-sudo"
