import Foundation

struct CLIArgs {
    let command: String
    var flags: Set<String> = []
    var options: [String: String] = [:]
    var positionals: [String] = []

    static func parse(_ argv: [String]) -> CLIArgs {
        let args = Array(argv.dropFirst())
        guard let cmd = args.first else {
            return CLIArgs(command: "help")
        }
        var parsed = CLIArgs(command: cmd)
        var i = 1
        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix("--") {
                let key = String(arg.dropFirst(2))
                if let eq = key.firstIndex(of: "=") {
                    parsed.options[String(key[..<eq])] = String(key[key.index(after: eq)...])
                } else if i + 1 < args.count && !args[i + 1].hasPrefix("--") &&
                          ["name", "samples", "backend", "timeout", "threshold", "min-cosine",
                           "config-dir", "id", "set", "warmup"].contains(key) {
                    parsed.options[key] = args[i + 1]
                    i += 1
                } else {
                    parsed.flags.insert(key)
                }
            } else {
                parsed.positionals.append(arg)
            }
            i += 1
        }
        return parsed
    }

    func intOption(_ key: String, default def: Int) -> Int {
        guard let s = options[key], let v = Int(s) else { return def }
        return v
    }

    func doubleOption(_ key: String, default def: Double) -> Double {
        guard let s = options[key], let v = Double(s) else { return def }
        return v
    }
}

func printUsage() {
    print("""
    erhai-face — 一加平板 2 Pro (macOS) 本地人脸识别工具

    用法:
      erhai-face status                                  查看人脸库、配置、活体模型、PAM、Keychain 与权限状态
      erhai-face devices                                 查看可用摄像头后端
      erhai-face test-camera [--backend auto|erhai|avf]  测试抓帧耗时、活体评分和人脸检测（不保存照片）
      erhai-face enroll [--name NAME] [--samples N]      录入人脸模板（默认 5 张）
      erhai-face verify [--timeout S] [--threshold D] [--min-cosine C] [--verbose] [--json] [--quiet]
                                                         验证人脸（匹配返回 exit 0，否则 exit 1）
      erhai-face delete [--id ID | --all]                删除人脸模板
      erhai-face config [--set KEY=VALUE]                查看或修改配置
      erhai-face pause | resume                          暂停 / 恢复人脸认证（sudo 与锁屏均生效）
      erhai-face set-password                            将登录密码写入普通 Keychain（仅用于锁屏/弹窗自动解锁）
      erhai-face clear-password                          清除 Keychain 中保存的密码
      erhai-face check-accessibility [--prompt]          检查/请求「辅助功能」权限
      erhai-face request-camera                          让后台守护进程请求「摄像头」权限（启用 AVFoundation 加速）
      erhai-face unlock-daemon                           运行锁屏监听与自动解锁守护进程
      erhai-face unlock-now                              手动触发一次锁屏识别解锁测试
      erhai-face hud-demo                                预览 Face ID 识别动画弹窗

    通用选项:
      --config-dir PATH   指定配置目录（默认 ~/.config/erhai-face）
      --backend NAME      指定摄像头后端：auto | erhai | avf
      --warmup N          erhai-camera 预热帧数（默认 1）
    """)
}

func readHiddenSecret(prompt: String) -> LockedSecret? {
    guard let cstr = getpass(prompt) else { return nil }
    let len = strlen(cstr)
    defer { erhai_secure_zero(cstr, len) }
    guard len > 0 else { return nil }
    return LockedSecret(cString: cstr)
}

func tryDaemonRPCVerify(socketPath: String, timeoutSeconds: Double) -> Int32? {
    let fm = FileManager.default
    guard fm.fileExists(atPath: socketPath) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = socketPath.utf8CString
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
        bytes.withUnsafeBytes { src in ptr.copyMemory(from: src) }
    }
    let len = socklen_t(MemoryLayout<sockaddr_un>.size)
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, len)
        }
    }
    guard rc == 0 else { return nil }

    var tv = timeval(tv_sec: max(2, Int(timeoutSeconds) + 1), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let cmd = "VERIFY\n"
    _ = cmd.withCString { send(fd, $0, strlen($0), 0) }

    var buf = [UInt8](repeating: 0, count: 128)
    let n = recv(fd, &buf, buf.count, 0)
    guard n > 0, let resp = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
        return nil
    }
    if resp.hasPrefix("OK") { return 0 }
    if resp.hasPrefix("FAIL") { return 1 }
    return nil
}

func applyThresholdOverrides(_ base: AppConfig, thresholdOpt: String?, minCosineOpt: String?) -> AppConfig {
    var eff = base
    if let t = thresholdOpt, let v = Double(t) {
        if eff.engine == "onnx" && FaceEngine.isOnnxAvailable {
            eff.onnxThreshold = v
        } else if eff.engine == "sface" && FaceEngine.isSfaceAvailable {
            eff.sfaceThreshold = v
        } else {
            eff.threshold = v
        }
    }
    if let c = minCosineOpt, let v = Double(c) {
        if eff.engine == "onnx" && FaceEngine.isOnnxAvailable {
            eff.onnxMinCosine = v
        } else if eff.engine == "sface" && FaceEngine.isSfaceAvailable {
            eff.sfaceMinCosine = v
        } else {
            eff.minCosineSimilarity = v
        }
    }
    return eff
}

func run() -> Int32 {
    let args = CLIArgs.parse(CommandLine.arguments)
    let paths = Paths(configDirOverride: args.options["config-dir"])
    let cfg = paths.loadConfig()

    switch args.command {
    case "help", "-h", "--help":
        printUsage()
        return 0

    case "devices":
        for line in CameraCapture.listDevices() {
            print(line)
        }
        return 0

    case "status":
        let store = paths.loadStore()
        let backend = CameraCapture.resolveBackend(preferred: args.options["backend"] ?? cfg.backend)
        let pamLineExists = ((try? String(contentsOfFile: "/etc/pam.d/sudo_local", encoding: .utf8)) ?? "")
            .contains("pam_erhaiface.so")
        let pamSoExists = FileManager.default.fileExists(atPath: "/usr/local/lib/pam/pam_erhaiface.so")
        let bundledOrtExists = FileManager.default.fileExists(atPath: "/usr/local/lib/erhai-face")
        let plistPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.erhai.face-unlock.plist").path
        let daemonInstalled = FileManager.default.fileExists(atPath: plistPath)
        let axTrusted = UnlockDaemon.isAccessibilityTrusted(prompt: false)
        let fasReady = FaceEngine.isAntiSpoofAvailable

        print("配置目录:        \(paths.configDir.path)")
        print("当前状态:        \(paths.isPaused() ? "已暂停 (paused)" : "启用中")")
        print("摄像头后端:      \(backend.rawValue) (配置: \(cfg.backend))")
        print("识别引擎:        \(cfg.engine) (MBF: \(FaceEngine.isOnnxAvailable ? "已就绪" : "未安装"), SFace: \(FaceEngine.isSfaceAvailable ? "已就绪" : "未安装"), threads=\(cfg.onnxThreads))")
        print(String(format: "静默活体防伪:    %@ (MiniFASNetV2: %@, threshold >= %.2f)",
                     cfg.antiSpoofEnabled ? "已启用" : "已关闭",
                     fasReady ? "已就绪" : "未安装",
                     cfg.antiSpoofThreshold))
        print("已录入模板数:    \(store.templates.count)")
        for t in store.templates {
            print("  - [\(t.id)] \(t.label)  (\(t.createdAt), model=\(t.model), rev=\(t.revision), dim=\(t.embeddingDim))")
        }
        print(String(format: "Vision 阈值:     distance <= %.3f, cosine >= %.3f", cfg.threshold, cfg.minCosineSimilarity))
        print(String(format: "ONNX MBF 阈值:   distance <= %.3f, cosine >= %.3f", cfg.onnxThreshold, cfg.onnxMinCosine))
        print(String(format: "ONNX SFace 阈值: distance <= %.3f, cosine >= %.3f", cfg.sfaceThreshold, cfg.sfaceMinCosine))
        print("受保护运行时库:  \(bundledOrtExists ? "已隔离 (/usr/local/lib/erhai-face, root:wheel)" : "开发路径")")
        print("sudo PAM 模块:   \(pamSoExists && pamLineExists ? "已安装并启用" : (pamSoExists ? "模块已安装，sudo_local 未启用" : "未安装"))")
        print("GUI 密码弹窗:    \(cfg.guiAuthEnabled ? "已启用 (SecurityAgent / 系统授权)" : "已关闭")")
        print("Keychain 密码:   \(PasswordKeychain.exists() ? "已保存（按需 mlock 即用即焚，无常驻明文）" : "未保存（仅影响锁屏/弹窗自动解锁）")")
        print("辅助功能权限:    \(axTrusted ? "已授权" : "未授权（仅锁屏/弹窗自动解锁需要）")")
        print("锁屏守护进程:    \(daemonInstalled ? "已安装 (\(plistPath))" : "未安装")")
        return 0

    case "test-camera":
        let backend = CameraCapture.resolveBackend(preferred: args.options["backend"] ?? cfg.backend)
        let warmup = args.intOption("warmup", default: cfg.warmupFrames)
        let timeout = args.doubleOption("timeout", default: cfg.timeoutSeconds)
        print("使用后端 \(backend.rawValue) 抓取前置摄像头单帧（不保存照片）...")
        do {
            let t0 = Date()
            let (img, capMs) = try CameraCapture.captureFrame(backend: backend, warmupFrames: warmup, timeout: timeout)
            print("抓帧成功: \(img.width)x\(img.height), 耗时 \(capMs) ms")
            let res = FaceEngine.extract(from: img, config: cfg, requireQuality: false)
            let totalMs = Int(Date().timeIntervalSince(t0) * 1000)
            switch res {
            case .success(let f):
                let qStr = f.captureQuality.map { String(format: "%.2f", $0) } ?? "n/a"
                let yawStr = f.yawDegrees.map { String(format: "%.1f°", $0) } ?? "n/a"
                let liveStr = f.livenessScore.map { String(format: "%.2f", $0) } ?? "n/a"
                print(String(format: "检测到人脸 ✓  model=%@ dim=%d rev=%d width=%.1f%% brightness=%.2f liveness=%@ quality=%@ yaw=%@ eyes=%@ total=%dms",
                             f.model, f.embedding.count, f.revision, f.faceWidthRatio * 100, f.meanBrightness,
                             liveStr, qStr, yawStr, f.hasEyes ? "yes" : "no", totalMs))
                return 0
            case .noFace:
                print("未检测到人脸（total=\(totalMs)ms）")
                return 1
            case .tooSmall(let r):
                print(String(format: "人脸过小 (%.1f%% < %.1f%%)，请靠近一些", r * 100, cfg.minFaceWidthRatio * 100))
                return 1
            case .tooDark(let b):
                print(String(format: "画面偏暗 (%.2f < %.2f)，请改善光线", b, cfg.minMeanBrightness))
                return 1
            case .eyesMissing:
                print("未检测到合规五官关键点拓扑，请正对摄像头")
                return 1
            case .spoofDetected(let score):
                print(String(format: "静默活体未通过：疑似照片或屏幕翻拍 (liveness=%.2f < %.2f)", score, cfg.antiSpoofThreshold))
                return 1
            case .failed(let msg):
                print("提取失败: \(msg)")
                return 1
            }
        } catch {
            fputs("错误: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "enroll":
        let label = args.options["name"] ?? NSUserName()
        let targetSamples = max(1, min(15, args.intOption("samples", default: 5)))
        let backend = CameraCapture.resolveBackend(preferred: args.options["backend"] ?? cfg.backend)
        let warmup = args.intOption("warmup", default: cfg.warmupFrames)
        let timeout = args.doubleOption("timeout", default: cfg.timeoutSeconds)

        var store = paths.loadStore()
        var added: [FaceTemplate] = []
        var extractedVecs: [[Float]] = []
        let hints = [
            "请正对前置摄像头",
            "请稍微向左转一点",
            "请稍微向右转一点",
            "请稍微抬头或靠近一点",
            "请恢复自然正视"
        ]

        print("开始为「\(label)」录入 \(targetSamples) 张人脸样本（后端: \(backend.rawValue), 引擎: \(cfg.engine)）")
        let embInfo: String
        if cfg.engine == "onnx" && FaceEngine.isOnnxAvailable {
            embInfo = "512 维 ArcFace ONNX 特征向量"
        } else if cfg.engine == "sface" && FaceEngine.isSfaceAvailable {
            embInfo = "128 维 SFace (Apache-2.0) ONNX 特征向量"
        } else {
            embInfo = "Vision 特征向量"
        }
        print("说明：原始照片仅在内存中处理，抓完立即删除，只保存 \(embInfo)。")

        var tries = 0
        let maxTries = targetSamples * 6
        let iso = ISO8601DateFormatter()

        while added.count < targetSamples && tries < maxTries {
            tries += 1
            let hint = hints[added.count % hints.count]
            print("[\(added.count + 1)/\(targetSamples)] \(hint)...")
            Thread.sleep(forTimeInterval: added.isEmpty ? 0.6 : 0.8)

            do {
                let (img, capMs) = try CameraCapture.captureFrame(backend: backend, warmupFrames: warmup, timeout: timeout)
                let res = FaceEngine.extract(from: img, config: cfg, requireQuality: false)
                switch res {
                case .success(let f):
                    let tpl = FaceTemplate(
                        id: String(UUID().uuidString.prefix(8)).lowercased(),
                        label: "\(label)-\(added.count + 1)",
                        createdAt: iso.string(from: Date()),
                        embeddingDim: f.embedding.count,
                        embeddingBase64: FaceTemplate.encodeVector(f.embedding),
                        revision: f.revision,
                        model: f.model
                    )
                    added.append(tpl)
                    extractedVecs.append(f.embedding)
                    let qStr = f.captureQuality.map { String(format: "%.2f", $0) } ?? "n/a"
                    let liveStr = f.livenessScore.map { String(format: ", 活体 %.2f", $0) } ?? ""
                    print(String(format: "  ✓ 录入成功 [id=%@] (抓帧 %dms, 质量 %@, 亮度 %.2f, 人脸占比 %.1f%%%@)",
                                 tpl.id, capMs, qStr, f.meanBrightness, f.faceWidthRatio * 100, liveStr))
                case .noFace:
                    print("  · 未检测到人脸，重试...")
                case .tooSmall(let r):
                    print(String(format: "  · 人脸太小 (%.1f%%)，请靠近一些", r * 100))
                case .tooDark(let b):
                    print(String(format: "  · 光线过暗 (%.2f)，请调整光线", b))
                case .eyesMissing:
                    print("  · 未识别到合规五官关键点，请正对镜头")
                case .spoofDetected(let s):
                    print(String(format: "  · 活体检测未通过 (%.2f < %.2f)，请真人正对镜头并避开强反光", s, cfg.antiSpoofThreshold))
                case .failed(let msg):
                    print("  · 跳过: \(msg)")
                }
            } catch {
                fputs("  · 抓帧错误: \(error.localizedDescription)\n", stderr)
            }
        }

        guard !added.isEmpty else {
            fputs("录入失败：未捕获到有效人脸样本\n", stderr)
            return 1
        }

        // Report intra-user pairwise distance stats so user can tune threshold accurately
        if extractedVecs.count >= 2 {
            var dists: [Double] = []
            for i in 0..<extractedVecs.count {
                for j in (i + 1)..<extractedVecs.count {
                    dists.append(FaceEngine.euclideanDistance(extractedVecs[i], extractedVecs[j]))
                }
            }
            if let minD = dists.min(), let maxD = dists.max() {
                let avgD = dists.reduce(0, +) / Double(dists.count)
                let (activeThr, _) = FaceEngine.activeThresholds(for: cfg)
                print(String(format: "样本间距离统计: min=%.4f avg=%.4f max=%.4f (当前阈值=%.3f)", minD, avgD, maxD, activeThr))
                if maxD > activeThr {
                    let thrKey: String
                    if cfg.engine == "onnx" && FaceEngine.isOnnxAvailable {
                        thrKey = "onnxThreshold"
                    } else if cfg.engine == "sface" && FaceEngine.isSfaceAvailable {
                        thrKey = "sfaceThreshold"
                    } else {
                        thrKey = "threshold"
                    }
                    print("提示: 样本最大距离高于当前阈值，如果验证偏严可适当调大: erhai-face config --set \(thrKey)=\(String(format: "%.2f", min(1.40, maxD + 0.15)))")
                }
            }
        }

        store.templates.append(contentsOf: added)
        do {
            try paths.saveStore(store)
            if !FileManager.default.fileExists(atPath: paths.configFile.path) {
                try paths.saveConfig(cfg)
            }
            print("已保存 \(added.count) 条样本到 \(paths.templatesFile.path)（当前总计 \(store.templates.count) 条）")
            return 0
        } catch {
            fputs("保存模板失败: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "verify":
        let quiet = args.flags.contains("quiet")
        let verbose = args.flags.contains("verbose")
        let jsonOut = args.flags.contains("json")

        if paths.isPaused() {
            if !quiet && !jsonOut { print("erhai-face 已暂停") }
            if jsonOut { print("{\"matched\":false,\"reason\":\"paused\"}") }
            return 2
        }

        let store = paths.loadStore()
        guard !store.templates.isEmpty else {
            if !quiet && !jsonOut { fputs("尚未录入任何人脸模板，请先运行 `erhai-face enroll`\n", stderr) }
            if jsonOut { print("{\"matched\":false,\"reason\":\"no_templates\"}") }
            return 2
        }

        // Turbo path: delegate to warm unlock-daemon RPC when no custom CLI overrides are requested
        if !args.flags.contains("no-rpc") && !verbose && !jsonOut &&
           args.options["threshold"] == nil && args.options["min-cosine"] == nil &&
           args.options["backend"] == nil && args.options["warmup"] == nil {
            let sock = paths.configDir.appendingPathComponent(UnlockDaemon.socketFilename).path
            let rpcTimeout = args.doubleOption("timeout", default: cfg.timeoutSeconds)
            if let rc = tryDaemonRPCVerify(socketPath: sock, timeoutSeconds: rpcTimeout) {
                if !quiet {
                    print(rc == 0 ? "✓ 人脸验证通过" : "✗ 人脸验证未通过")
                }
                return rc
            }
        }

        let effCfg = applyThresholdOverrides(
            cfg,
            thresholdOpt: args.options["threshold"],
            minCosineOpt: args.options["min-cosine"]
        )
        let backend = CameraCapture.resolveBackend(preferred: args.options["backend"] ?? effCfg.backend)
        let warmup = args.intOption("warmup", default: effCfg.warmupFrames)
        let timeout = args.doubleOption("timeout", default: effCfg.timeoutSeconds)
        let deadline = Date().addingTimeInterval(timeout)

        let defaultPair = FaceEngine.activeThresholds(for: effCfg)
        var lastThr = defaultPair.threshold
        var lastMinCos = defaultPair.minCosine
        var lastDist = Double.infinity
        var lastCos = -1.0
        var lastReason = "timeout"

        let maxAttempts = max(1, effCfg.maxVerifyAttempts)
        FaceHUDController.postRemote(state: .scanning, label: "正在识别面容")
        for attempt in 1...maxAttempts {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.2 { break }

            do {
                let (img, capMs) = try CameraCapture.captureFrame(
                    backend: backend,
                    warmupFrames: warmup,
                    timeout: max(1.0, remaining)
                )
                let res = FaceEngine.extract(from: img, config: effCfg, requireQuality: false)
                switch res {
                case .success(let f):
                    let m = FaceEngine.match(
                        embedding: f.embedding,
                        revision: f.revision,
                        model: f.model,
                        against: store.templates,
                        config: effCfg
                    )
                    lastThr = m.threshold
                    lastMinCos = m.minCosine
                    lastDist = m.bestDistance
                    lastCos = m.bestCosine
                    lastReason = m.matched ? "matched" : "mismatch"
                    if verbose && !jsonOut {
                        let liveStr = f.livenessScore.map { String(format: " live=%.2f", $0) } ?? ""
                        print(String(format: "[#%d] cap=%dms%@ dist=%.4f (<=%.3f) cos=%.4f (>=%.3f) best=%@ -> %@",
                                     attempt, capMs, liveStr, m.bestDistance, m.threshold, m.bestCosine, m.minCosine,
                                     m.bestTemplate?.label ?? "none", m.matched ? "MATCH" : "NO"))
                    }
                    if m.matched {
                        FaceHUDController.postRemote(state: .success, label: "验证通过")
                        if jsonOut {
                            print(String(format: "{\"matched\":true,\"label\":\"%@\",\"distance\":%.4f,\"cosine\":%.4f,\"attempt\":%d}",
                                         m.bestTemplate?.label ?? "", m.bestDistance, m.bestCosine, attempt))
                        } else if !quiet {
                            print(String(format: "✓ 人脸验证通过 [%@] (distance=%.4f, cosine=%.4f)",
                                         m.bestTemplate?.label ?? "", m.bestDistance, m.bestCosine))
                        }
                        return 0
                    }
                case .noFace:
                    lastReason = "no_face"
                    if verbose && !jsonOut { print("[#\(attempt)] cap=\(capMs)ms 未检测到人脸") }
                case .tooSmall:
                    lastReason = "face_too_small"
                    if verbose && !jsonOut { print("[#\(attempt)] 人脸过小") }
                case .tooDark:
                    lastReason = "too_dark"
                    if verbose && !jsonOut { print("[#\(attempt)] 画面偏暗") }
                case .eyesMissing:
                    lastReason = "eyes_missing"
                    if verbose && !jsonOut { print("[#\(attempt)] 未检测到合规五官关键点") }
                case .spoofDetected(let s):
                    lastReason = "spoof_detected"
                    if verbose && !jsonOut {
                        print(String(format: "[#%d] 静默活体拦截: liveness=%.2f < %.2f", attempt, s, effCfg.antiSpoofThreshold))
                    }
                case .failed(let msg):
                    lastReason = msg
                    if verbose && !jsonOut { print("[#\(attempt)] \(msg)") }
                }
            } catch {
                lastReason = error.localizedDescription
                if verbose && !jsonOut { fputs("[#\(attempt)] 摄像头错误: \(error.localizedDescription)\n", stderr) }
            }

            if attempt < maxAttempts && deadline.timeIntervalSinceNow > 0.4 {
                Thread.sleep(forTimeInterval: 0.25)
            }
        }

        FaceHUDController.postRemote(state: .failed, label: "未识别")
        if jsonOut {
            let dStr = lastDist.isFinite ? String(format: "%.4f", lastDist) : "null"
            print(String(format: "{\"matched\":false,\"reason\":\"%@\",\"distance\":%@,\"cosine\":%.4f}",
                         lastReason.replacingOccurrences(of: "\"", with: "'"), dStr, lastCos))
        } else if !quiet {
            if lastDist.isFinite {
                print(String(format: "✗ 人脸验证未通过 (最佳 distance=%.4f [阈值 <= %.3f], cosine=%.4f [阈值 >= %.3f])",
                             lastDist, lastThr, lastCos, lastMinCos))
            } else {
                print("✗ 人脸验证未通过 (\(lastReason))")
            }
        }
        return 1

    case "delete":
        var store = paths.loadStore()
        if args.flags.contains("all") {
            let count = store.templates.count
            store.templates.removeAll()
            do {
                try paths.saveStore(store)
                print("已清空全部 \(count) 条人脸模板")
                return 0
            } catch {
                fputs("保存失败: \(error.localizedDescription)\n", stderr)
                return 1
            }
        } else if let targetId = args.options["id"] {
            let before = store.templates.count
            store.templates.removeAll { $0.id == targetId || $0.label == targetId }
            if store.templates.count == before {
                fputs("未找到匹配 ID/标签的模板: \(targetId)\n", stderr)
                return 1
            }
            do {
                try paths.saveStore(store)
                print("已删除模板 \(targetId)，剩余 \(store.templates.count) 条")
                return 0
            } catch {
                fputs("保存失败: \(error.localizedDescription)\n", stderr)
                return 1
            }
        } else {
            fputs("请指定 `--id <ID>` 或 `--all`\n", stderr)
            return 1
        }

    case "config":
        var updated = cfg
        if let kv = args.options["set"] {
            guard let eq = kv.firstIndex(of: "=") else {
                fputs("格式错误，请使用 `--set KEY=VALUE`\n", stderr)
                return 1
            }
            let key = String(kv[..<eq])
            let val = String(kv[kv.index(after: eq)...])
            switch key {
            case "backend":
                guard ["auto", "erhai", "avf"].contains(val) else {
                    fputs("backend 只能是 auto / erhai / avf\n", stderr); return 1
                }
                updated.backend = val
            case "threshold":
                guard let v = Double(val), v > 0.05, v < 2.0 else {
                    fputs("threshold 需在 (0.05, 2.0) 之间\n", stderr); return 1
                }
                updated.threshold = v
            case "minCosineSimilarity":
                guard let v = Double(val), v >= -1.0, v <= 1.0 else {
                    fputs("minCosineSimilarity 需在 [-1, 1] 之间\n", stderr); return 1
                }
                updated.minCosineSimilarity = v
            case "timeoutSeconds":
                guard let v = Double(val), v >= 1.0, v <= 30.0 else {
                    fputs("timeoutSeconds 需在 [1, 30] 之间\n", stderr); return 1
                }
                updated.timeoutSeconds = v
            case "warmupFrames":
                guard let v = Int(val), v >= 1, v <= 15 else {
                    fputs("warmupFrames 需在 [1, 15] 之间\n", stderr); return 1
                }
                updated.warmupFrames = v
            case "maxVerifyAttempts":
                guard let v = Int(val), v >= 1, v <= 10 else {
                    fputs("maxVerifyAttempts 需在 [1, 10] 之间\n", stderr); return 1
                }
                updated.maxVerifyAttempts = v
            case "lockCooldownSeconds":
                guard let v = Double(val), v >= 0.0, v <= 60.0 else {
                    fputs("lockCooldownSeconds 需在 [0, 60] 之间\n", stderr); return 1
                }
                updated.lockCooldownSeconds = v
            case "maxWakeAttempts":
                guard let v = Int(val), v >= 1, v <= 10 else {
                    fputs("maxWakeAttempts 需在 [1, 10] 之间\n", stderr); return 1
                }
                updated.maxWakeAttempts = v
            case "minFaceWidthRatio":
                guard let v = Double(val), v >= 0.05, v <= 0.8 else {
                    fputs("minFaceWidthRatio 需在 [0.05, 0.8] 之间\n", stderr); return 1
                }
                updated.minFaceWidthRatio = v
            case "minMeanBrightness":
                guard let v = Double(val), v >= 0.0, v <= 0.9 else {
                    fputs("minMeanBrightness 需在 [0, 0.9] 之间\n", stderr); return 1
                }
                updated.minMeanBrightness = v
            case "requireEyeLandmarks":
                updated.requireEyeLandmarks = (val == "true" || val == "1")
            case "wakeLockFieldBeforeTyping":
                updated.wakeLockFieldBeforeTyping = (val == "true" || val == "1")
            case "daemonDebug":
                updated.daemonDebug = (val == "true" || val == "1")
            case "guiAuthEnabled":
                updated.guiAuthEnabled = (val == "true" || val == "1")
            case "guiAuthTargetedPost":
                updated.guiAuthTargetedPost = (val == "true" || val == "1")
            case "hudStyle":
                guard ["original", "minimal"].contains(val) else {
                    fputs("hudStyle 只能是 original / minimal\n", stderr); return 1
                }
                updated.hudStyle = val
            case "hudScale":
                guard let v = Double(val), v >= 0.5, v <= 2.0 else {
                    fputs("hudScale 需在 [0.5, 2.0] 之间\n", stderr); return 1
                }
                updated.hudScale = v
            case "hudPosition":
                guard ["top", "center"].contains(val) else {
                    fputs("hudPosition 只能是 top / center\n", stderr); return 1
                }
                updated.hudPosition = val
            case "hudOffsetX":
                guard let v = Double(val), v >= -1000, v <= 1000 else {
                    fputs("hudOffsetX 需在 [-1000, 1000] 之间\n", stderr); return 1
                }
                updated.hudOffsetX = v
            case "hudOffsetY":
                guard let v = Double(val), v >= -1000, v <= 1000 else {
                    fputs("hudOffsetY 需在 [-1000, 1000] 之间\n", stderr); return 1
                }
                updated.hudOffsetY = v
            case "forceCPU":
                updated.forceCPU = (val == "true" || val == "1")
            case "engine":
                guard ["onnx", "sface", "vision-rev1", "vision-rev2"].contains(val) else {
                    fputs("engine 只能是 onnx / sface / vision-rev1 / vision-rev2\n", stderr); return 1
                }
                updated.engine = val
            case "onnxThreads":
                guard let v = Int(val), v >= 1, v <= 8 else {
                    fputs("onnxThreads 需在 [1, 8] 之间\n", stderr); return 1
                }
                updated.onnxThreads = v
            case "onnxThreshold":
                guard let v = Double(val), v > 0.1, v < 2.0 else {
                    fputs("onnxThreshold 需在 (0.1, 2.0) 之间\n", stderr); return 1
                }
                updated.onnxThreshold = v
            case "onnxMinCosine":
                guard let v = Double(val), v >= -1.0, v <= 1.0 else {
                    fputs("onnxMinCosine 需在 [-1, 1] 之间\n", stderr); return 1
                }
                updated.onnxMinCosine = v
            case "sfaceThreshold":
                guard let v = Double(val), v > 0.1, v < 2.0 else {
                    fputs("sfaceThreshold 需在 (0.1, 2.0) 之间\n", stderr); return 1
                }
                updated.sfaceThreshold = v
            case "sfaceMinCosine":
                guard let v = Double(val), v >= -1.0, v <= 1.0 else {
                    fputs("sfaceMinCosine 需在 [-1, 1] 之间\n", stderr); return 1
                }
                updated.sfaceMinCosine = v
            case "antiSpoofEnabled":
                updated.antiSpoofEnabled = (val == "true" || val == "1")
            case "antiSpoofThreshold":
                guard let v = Double(val), v >= 0.05, v <= 0.99 else {
                    fputs("antiSpoofThreshold 需在 [0.05, 0.99] 之间\n", stderr); return 1
                }
                updated.antiSpoofThreshold = v
            default:
                fputs("未知配置项: \(key)\n", stderr)
                return 1
            }
            do {
                try paths.saveConfig(updated)
                print("已更新配置 \(key) = \(val)")
            } catch {
                fputs("保存配置失败: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(updated), let s = String(data: data, encoding: .utf8) {
            print(s)
        }
        return 0

    case "pause":
        do {
            try paths.setPaused(true)
            print("已暂停 erhai-face（sudo 与锁屏均回退密码）")
            return 0
        } catch {
            fputs("失败: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "resume":
        do {
            try paths.setPaused(false)
            print("已恢复 erhai-face")
            return 0
        } catch {
            fputs("失败: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "set-password":
        print("说明：密码将保存在普通 macOS Keychain（无 Secure Enclave 依赖），守护进程仅在唤醒刷脸时按需读入 mlock 页并在输入后立即擦除。")
        guard let pwd1 = readHiddenSecret(prompt: "请输入 macOS 登录密码（不回显）: ") else {
            fputs("未输入密码，已取消\n", stderr)
            return 1
        }
        defer { pwd1.wipe() }
        guard let pwd2 = readHiddenSecret(prompt: "请再次输入确认: ") else {
            fputs("未输入确认密码，已取消\n", stderr)
            return 1
        }
        defer { pwd2.wipe() }
        guard pwd1.constantTimeEquals(pwd2) else {
            fputs("两次密码不一致，已取消\n", stderr)
            return 1
        }
        do {
            try PasswordKeychain.save(secret: pwd1)
            DistributedNotificationCenter.default().post(name: NSNotification.Name("com.erhai.face.keychainChanged"), object: nil)
            print("✓ 密码已安全保存到 Keychain (service=\(PasswordKeychain.service), account=\(PasswordKeychain.account))")
            return 0
        } catch {
            fputs("保存失败: \(error.localizedDescription)\n", stderr)
            return 1
        }

    case "clear-password":
        _ = PasswordKeychain.delete()
        DistributedNotificationCenter.default().post(name: NSNotification.Name("com.erhai.face.keychainChanged"), object: nil)
        print("✓ 已清除 Keychain 中保存的密码")
        return 0

    case "check-accessibility":
        let shouldPrompt = args.flags.contains("prompt")
        let trusted = UnlockDaemon.isAccessibilityTrusted(prompt: shouldPrompt)
        print("辅助功能权限: \(trusted ? "已授权 ✓" : "未授权（请在 系统设置 → 隐私与安全性 → 辅助功能 中添加本程序）")")
        return trusted ? 0 : 1

    case "request-camera":
        DistributedNotificationCenter.default().post(
            name: NSNotification.Name("com.erhai.face.requestCamera"),
            object: nil
        )
        print("已通知后台守护进程发起摄像头权限请求，请留意系统弹窗；可在「系统设置 → 隐私与安全性 → 摄像头」中查看 erhai-face")
        return 0

    case "unlock-daemon":
        let daemon = UnlockDaemon(paths: paths)
        daemon.run()
        return 0

    case "unlock-now":
        DistributedNotificationCenter.default().post(
            name: NSNotification.Name("com.erhai.face.unlockNow"),
            object: nil
        )
        print("已发送手动解锁触发信号")
        return 0

    case "hud-demo":
        let showFail = args.flags.contains("fail")
        print("正在预览 Glance 灵动岛动画（\(showFail ? "失败" : "成功")，需要 unlock-daemon 正在运行）...")
        FaceHUDController.postRemote(state: .scanning)
        Thread.sleep(forTimeInterval: 1.3)
        FaceHUDController.postRemote(state: showFail ? .failed : .success)
        Thread.sleep(forTimeInterval: 1.9)
        return 0

    default:
        fputs("未知命令: \(args.command)\n\n", stderr)
        printUsage()
        return 1
    }
}

exit(run())
