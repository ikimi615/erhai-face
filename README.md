# erhai-face

为 **OnePlus Pad 2 Pro (`onepluspad-2pro-macos`)** 打造的轻量原生人脸识别周边工具，补齐无指纹、无原深感摄像头平板在 macOS 下的日常解锁体验。

> [!WARNING]
> **安全与隐私边界（请先阅读）**
> - 本工具基于**普通前置 2D RGB 摄像头**（无红外 / 无 3D 结构光），内置 **5 点五官拓扑校验** 与 **`MiniFASNetV2-SE` 频域静默活体防伪**（可拦截常见打印照片与屏幕翻拍），但物理防伪等级仍**不等同于 Apple 3D Face ID**。
> - 一加平板 2 Pro 没有 Apple Secure Enclave (SEP)，解锁密码托管在**普通软件保护的 macOS Keychain**（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）；守护进程采用 **`mlock` 锁定页并行预取 + `memset_s` 即用即焚**（内存中无常驻明文密码，默认开启 Hardened Runtime、`RLIMIT_CORE=0` 与 `PT_DENY_ATTACH` 防调试）。
> - **永远保留密码兜底**：无论守护进程是否崩溃、摄像头是否异常、是否暂停，`sudo` PAM 模块一律 fail-open（返回 `PAM_IGNORE`），锁屏与系统弹窗原本的密码输入框始终正常可用。

## 演示视频

https://github.com/user-attachments/assets/c250ffd6-9d6d-4e3a-b42a-3a1a007a3cb2

> 实拍画面源自一加平板 2 Pro（`onepluspad-2pro-macos` v1.1.0，macOS 27.3.1），Apple 账户姓名与设备序列号已打码脱敏。

## 实测环境

- 机型：OnePlus Pad 2 Pro（Snapdragon 8 Elite `sm8750`，无 SEP / Touch ID / ANE）
- 系统：**`onepluspad-2pro-macos` v1.1.0**（macOS 27.3.1，Build `26C91`，SIP 开启）
- 摄像头：`SC820CS` 前置（`1280×960 420v`）
- 识别引擎：**ONNX Runtime**（`YuNet` 人脸检测 `640×640` + 可选 `MiniFASNetV2-SE` 静默活体 `128×128` + `w600k_mbf` ArcFace 512 维特征或全开源 Apache-2.0 `SFace` 128 维特征），另保留 macOS 原生 `Vision` 作为可选回退

## 功能与实测速度

1. **锁屏唤醒自动解锁**：监听 `IORegisterForSystemPower`（`kIOMessageSystemWillPowerOn`）及 `IODisplayWrangler` / `NativeGopDisplay` 提前抢跑唤醒摄像头，比 `NSWorkspace.didWakeNotification` 早 **`~84–137ms`** 启动；利用传感器上电空窗并行预取 Keychain 至 `mlock` 锁定页并在输入后立刻 `memset_s` 擦除，首帧命中总耗时约 **`332–445ms`**（AI 推理仅 **`~18–21ms`**，其余为前置传感器上电出帧的硬件时间）。
2. **终端 `sudo` 人脸认证**：通过 OpenPAM 模块 `/usr/local/lib/pam/pam_erhaiface.so` 接入 `/etc/pam.d/sudo_local`（不碰 `/usr/lib/pam/`，系统更新不丢失），将 `libonnxruntime` 隔离封装于 `root:wheel` 保护的 `/usr/local/lib/erhai-face`，经 Unix Socket Singleflight RPC 复用常驻热备守护进程，实测 **`~321–347ms`**；SSH 会话与非 TTY 环境自动跳过。
3. **系统 GUI 密码弹窗自动刷脸**：通过辅助功能监测系统授权弹窗的 `AXSecureTextField`（严格限定 `/System/` 路径下的 `SecurityAgent` / `LocalAuthenticationRemoteService` / `CoreServicesUIAgent` / `UserNotificationCenter` / `LocalAuthentication.UIAgent`），分块注入与发送回车前逐级复核焦点进程防劫持；同一弹窗仅触发一次，可随时关闭（`guiAuthEnabled=false`）。
4. **Glance 风格动画 HUD**：使用 [`jonnyoo/glance`](https://github.com/jonnyoo/glance)（MIT）动画资源与 SkyLight 锁屏浮层方案，内置 WindowServer 真实坐标校验与自愈机制。
5. **严格释放摄像头**：空闲时摄像头完全关闭；单次识别有严格帧数与超时上限；监听锁屏、息屏（`kIOMessageDeviceWillPowerOff`）和休眠（`kIOMessageSystemWillSleep`）事件，立刻中止抓帧并异步 `stopRunning()`，不拖累待机功耗。
6. **本地隐私保护**：原始照片仅在内存中处理（`erhai-camera` 回退路径写入 `0700` 临时目录后立即删除），磁盘仅保存 `0600` 权限的人脸特征向量（`~/.config/erhai-face/templates.json`）。

## 依赖

- macOS 命令行工具（`swiftc`、`clang`）
- Homebrew [`onnxruntime`](https://formulae.brew.sh/formula/onnxruntime)：

```bash
brew install onnxruntime
```

## 快速安装

```bash
# 0. (可选推荐) 生成本机固定代码签名证书，避免重编译后系统重复提示辅助功能/摄像头/Keychain 授权
make setup-codesign

# 1. 下载 ONNX 模型权重（仓库本身不包含模型文件；若仅需 Apache-2.0 协议模型可用 make download-models-apache）
make download-models

# 2. 编译 erhai-face 与 pam_erhaiface.so
make

# 3. 安装二进制、隔离运行时库、模型、动画资源与 sudo PAM 模块
make install-sudo

# 4. 测试摄像头、静默活体评分与人脸检测（不保存照片）
erhai-face test-camera

# 5. 录入人脸（默认 5 张；后续再次运行会自动追加，无需删除旧模板）
erhai-face enroll --samples 5

# 6. 验证识别效果与距离分值
erhai-face verify --verbose

# 7. 新开一个终端窗口测试 sudo
sudo -k && sudo echo OK
```

### 启用锁屏自动解锁 & 系统授权弹窗

```bash
# 1. 将登录密码存入普通 macOS Keychain（不回显、不落明文文件、不常驻内存）
erhai-face set-password

# 2. 安装并启动后台守护进程
make install-daemon

# 3. 在「系统设置 → 隐私与安全性」中确认授权：
#    - 辅助功能：允许 /usr/local/bin/erhai-face（用于锁屏输入与弹窗识别）
#    - 摄像头：守护进程首次启动时会自动弹出授权请求（或运行 erhai-face request-camera）
```

## 常用配置与调试

```bash
erhai-face status                                # 查看状态、模板数、活体模型、权限与开关
erhai-face pause / resume                        # 临时暂停 / 恢复（立即回退纯密码）
erhai-face enroll --name morning --samples 3     # 不同光线下追加样本（免重启热加载）
erhai-face config --set engine=sface             # 切换为 100% Apache-2.0 许可的 OpenCV SFace 引擎（切换后需重新 enroll）
erhai-face config --set antiSpoofEnabled=true    # 开启/关闭 MiniFASNetV2 静默活体防伪
erhai-face config --set antiSpoofThreshold=0.50  # 调整静默活体阈值（0.05..0.99，越大越严）
erhai-face config --set minMeanBrightness=0.03   # 暗光环境放行早帧自动曝光
erhai-face config --set guiAuthEnabled=false     # 关闭系统 GUI 弹窗自动刷脸
erhai-face config --set onnxThreshold=1.05       # 调整 ONNX MBF 欧氏距离阈值（越小越严）
erhai-face config --set onnxMinCosine=0.45       # 调整 ONNX MBF 余弦相似度下限（越大越严）
erhai-face config --set hudStyle=minimal         # 切换动画样式：original / minimal
erhai-face hud-demo                              # 预览动画效果
tail -f ~/.config/erhai-face/daemon.log          # 查看识别耗时、活体分值、抢跑与坐标日志
```

## 一键卸载（彻底清理）

```bash
# 交互式卸载（停止守护进程、移除 sudo PAM、清除 Keychain 密码、删除二进制与隔离运行时库）
make uninstall

# 或连同本地配置、人脸模板和日志一起彻底删除
bash scripts/uninstall-all.sh --purge
```

卸载后锁屏、`sudo` 和系统授权弹窗会**立即恢复原生密码输入**。如需顺便清理授权列表，可在「系统设置 → 隐私与安全性 → 辅助功能 / 摄像头」中手动移除 `erhai-face`。

## 已知限制与说明

- 未运行 `make setup-codesign` 时默认回退 ad-hoc 签名（`com.erhai.face-unlock` + Hardened Runtime），每次重编译覆盖 `/usr/local/bin/erhai-face` 后 macOS 可能会重新提示一次辅助功能 / 摄像头确认；运行一次 `make setup-codesign` 生成本机固定签名证书即可持久保持授权。
- 无法替代依赖 SEP 硬件的原生 Touch ID 接口（如 Apple Pay、App 内 `LAContext` 生物识别开关、FileVault 开机解密）。
- SSH 会话自动禁用人脸认证，防止远程绕过。

## 致谢与协议

- 本项目代码采用 [MIT License](LICENSE)。
- `Resources/` 下的 Face ID 风格动画资源与锁屏浮层实现参考自 [`jonnyoo/glance`](https://github.com/jonnyoo/glance)（见 [Resources/GLANCE_LICENSE.txt](Resources/GLANCE_LICENSE.txt)，MIT）与 [`Lakr233/SkyLightWindow`](https://github.com/Lakr233/SkyLightWindow)（MIT）。
- 模型权重需通过 `scripts/download-models.sh` 自行从上游获取，**未随仓库分发**：
  - `yunet.onnx`：[OpenCV Zoo (`face_detection_yunet_2023mar.onnx`)](https://github.com/opencv/opencv_zoo)（Apache-2.0）
  - `minifasnet_v2.onnx`：[Facenox (`face-antispoof-onnx` MiniFASNetV2-SE)](https://github.com/facenox/face-antispoof-onnx)（Apache-2.0）
  - `sface.onnx`：[OpenCV Zoo (`face_recognition_sface_2021dec.onnx`)](https://github.com/opencv/opencv_zoo)（Apache-2.0）
  - `w600k_mbf.onnx`：[InsightFace `buffalo_s`](https://github.com/deepghs/insightface)（请遵守上游非商用研究许可条款；如需纯开源商业友好环境可使用 `make download-models-apache` + `engine=sface`）
