#!/usr/bin/env bash
set -euo pipefail

PURGE=0
for arg in "$@"; do
  case "$arg" in
    --purge) PURGE=1 ;;
    -h|--help)
      echo "用法: bash scripts/uninstall-all.sh [--purge]"
      echo "  默认卸载后台服务、sudo PAM 模块、Keychain 密码、二进制与资源文件。"
      echo "  加 --purge 同时删除 ~/.config/erhai-face（配置、人脸模板与日志）。"
      exit 0
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG_DIR="${HOME}/.config/erhai-face"
BIN_DST="/usr/local/bin/erhai-face"
BUNDLED_LIB_DIR="/usr/local/lib/erhai-face"
SHARE_DIR="/usr/local/share/erhai-face"

echo "==> 1/5 停止并卸载锁屏守护进程..."
bash "$ROOT_DIR/scripts/uninstall-daemon.sh"

echo "==> 2/5 移除 sudo PAM 模块（立即恢复纯密码 sudo）..."
bash "$ROOT_DIR/scripts/uninstall-sudo.sh"

echo "==> 3/5 清除 Keychain 中保存的解锁密码..."
if [[ -x "$BIN_DST" ]]; then
  "$BIN_DST" clear-password || true
else
  security delete-generic-password -s "com.erhai.face-unlock" -a "$USER" >/dev/null 2>&1 || true
fi

echo "==> 4/5 删除二进制、隔离运行时库与资源文件..."
sudo rm -f "$BIN_DST"
sudo rm -rf "$BUNDLED_LIB_DIR"
sudo rm -rf "$SHARE_DIR"

echo "==> 5/5 清理本地数据目录..."
if [[ "$PURGE" -eq 1 ]]; then
  rm -rf "$CONFIG_DIR"
  echo "✓ 已删除 $CONFIG_DIR"
elif [[ -d "$CONFIG_DIR" ]]; then
  read -r -p "是否同时删除人脸模板、配置与日志 ($CONFIG_DIR)? [y/N] " ans || ans="n"
  if [[ "$ans" =~ ^[Yy]$ ]]; then
    rm -rf "$CONFIG_DIR"
    echo "✓ 已删除 $CONFIG_DIR"
  else
    rm -f "$CONFIG_DIR/verify.sock"
    echo "· 已保留 $CONFIG_DIR（仅清理 verify.sock）"
  fi
fi

echo ""
echo "✓ erhai-face 已彻底卸载。锁屏、sudo 和系统授权弹窗已全部恢复原生密码输入。"
echo "提示：如需顺便清理系统设置授权列表，可手动在「辅助功能」与「摄像头」中移除 erhai-face。"
