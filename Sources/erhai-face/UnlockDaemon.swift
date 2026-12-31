import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

/// Pre-fetches the Keychain secret into an `mlock()`-backed buffer concurrently with
/// the ~307ms camera sensor power-on, and wipes (`memset_s`) immediately upon consumption or abort.
private final class EphemeralSecretPrefetch {
    private let sem = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var secret: LockedSecret?
    private var status: OSStatus = errSecItemNotFound
    private var fetchMs: Int = 0
    private var disposed = false

    init() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let t0 = Date()
            let (sec, st) = PasswordKeychain.loadLockedSecret()
            let dt = Int(Date().timeIntervalSince(t0) * 1000)
            guard let self = self else {
                sec?.wipe()
                return
            }
            self.lock.lock()
            if self.disposed {
                self.lock.unlock()
                sec?.wipe()
            } else {
                self.secret = sec
                self.status = st
                self.fetchMs = dt
                self.lock.unlock()
            }
            self.sem.signal()
        }
    }

    func take(timeout: TimeInterval = 1.5) -> (LockedSecret?, OSStatus, Int) {
        _ = sem.wait(timeout: .now() + timeout)
        lock.lock()
        let sec = secret
        let st = status
        let ms = fetchMs
        secret = nil
        disposed = true
        lock.unlock()
        return (sec, st, ms)
    }

    func discard() {
        lock.lock()
        let sec = secret
        secret = nil
        disposed = true
        lock.unlock()
        sec?.wipe()
    }

    deinit {
        discard()
    }
}

final class UnlockDaemon {
    private let paths: Paths
    private var isLocked = false
    private var lastLockTime: Date = .distantPast
    private var consecutivePasswordFailures = 0
    private let maxPasswordFailures = 2

    // Thread-safe singleflight verification state (shared across wake, GUI auth, and sudo RPC)
    private let verifyLock = NSLock()
    private var verifyInFlight = false
    private var verifyWaiters: [((Bool, String)) -> Void] = []

    private var cachedStore: TemplateStore?
    private var cachedStoreMtime: Date?
    private let storeLock = NSLock()
    private var cachedConfig: AppConfig?
    private var cachedConfigMtime: Date?
    private let configLock = NSLock()
    private let guiAuthQueue = DispatchQueue(label: "com.erhai.face.guiauth", qos: .utility)
    private var guiAuthTimer: DispatchSourceTimer?
    private var lastHandledGUIAuthKey: String?
    private let guiAuthKeyLock = NSLock()
    private static let trustedGUIAuthBundles: Set<String> = [
        "com.apple.SecurityAgent",
        "com.apple.coreservices.uiagent",
        "com.apple.LocalAuthenticationRemoteService",
        "com.apple.LocalAuthentication.UIAgent",
        "com.apple.UserNotificationCenter"
    ]
    private let warmAVF = WarmAVFCapture()
    private var rpcSocketFD: Int32 = -1
    private var powerRootPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var displayNotifiers: [io_object_t] = []
    private var earlyWakeStart: Date?
    private var earlyWakeSource: String = ""
    static let socketFilename = "verify.sock"

    // IOKit power message constants (verified against IOMessage.h)
    private static let msgDeviceWillPowerOff: UInt32 = 0xe0000210
    private static let msgDeviceWillPowerOn: UInt32 = 0xe0000215
    private static let msgDeviceHasPoweredOn: UInt32 = 0xe0000230
    private static let msgCanSystemSleep: UInt32 = 0xe0000270
    private static let msgSystemWillSleep: UInt32 = 0xe0000280
    private static let msgSystemHasPoweredOn: UInt32 = 0xe0000300
    private static let msgSystemWillPowerOn: UInt32 = 0xe0000320

    var socketPath: String {
        paths.configDir.appendingPathComponent(Self.socketFilename).path
    }

    init(paths: Paths) {
        self.paths = paths
    }

    static func isScreenCurrentlyLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool {
            return locked
        }
        if let lockedNum = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return lockedNum.boolValue
        }
        return false
    }

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: - Singleflight Verification Gate

    private func isVerifyCurrentlyInFlight() -> Bool {
        verifyLock.lock()
        defer { verifyLock.unlock() }
        return verifyInFlight
    }

    private func tryBeginExclusiveVerify() -> Bool {
        verifyLock.lock()
        defer { verifyLock.unlock() }
        if verifyInFlight { return false }
        verifyInFlight = true
        return true
    }

    /// Atomically starts a new verification session (returns `true`) or subscribes `waiter`
    /// to receive the result of the session currently in flight (returns `false`).
    private func beginOrJoinVerify(waiter: @escaping ((Bool, String)) -> Void) -> Bool {
        verifyLock.lock()
        defer { verifyLock.unlock() }
        if verifyInFlight {
            verifyWaiters.append(waiter)
            return false
        }
        verifyInFlight = true
        return true
    }

    private func finishVerify(matched: Bool, info: String) {
        verifyLock.lock()
        verifyInFlight = false
        let waiters = verifyWaiters
        verifyWaiters.removeAll()
        verifyLock.unlock()
        for waiter in waiters {
            waiter((matched, info))
        }
    }

    // MARK: - Daemon Main Loop

    func run() {
        let startupCfg = paths.loadConfig()
        // Disable core dumps unconditionally; enable PT_DENY_ATTACH unless daemonDebug is explicitly enabled.
        erhai_harden_process(startupCfg.daemonDebug ? 0 : 1)

        isLocked = Self.isScreenCurrentlyLocked()
        log("unlock-daemon started (pid=\(getpid()), initialLocked=\(isLocked), axTrusted=\(Self.isAccessibilityTrusted(prompt: false)), hardened=\(!startupCfg.daemonDebug))")

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.handleLocked()
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.handleUnlocked()
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        wsnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "screensDidWake")
        }
        wsnc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "didWake")
        }

        // Earliest wake signals (fire before NSWorkspace.didWake / screensDidWake)
        // so the ~307ms SC820CS camera warm-up overlaps with panel power-on.
        startEarlyPowerWakeMonitor()

        // Optional manual trigger notification: `erhai-face unlock-now`
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.unlockNow"), object: nil, queue: .main) { [weak self] _ in
            self?.handleWake(source: "manual")
        }

        // Trigger TCC camera permission prompt owned by the daemon binary (`erhai-face request-camera`)
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.requestCamera"), object: nil, queue: .main) { [weak self] _ in
            self?.triggerCameraPermissionRequest(reason: "manual")
        }

        // Face ID HUD remote trigger (used by `erhai-face verify` / sudo PAM and `erhai-face hud-demo`)
        dnc.addObserver(forName: FaceHUDController.notificationName, object: nil, queue: .main) { note in
            let info = note.userInfo ?? [:]
            guard let stateStr = info["state"] as? String,
                  let state = FaceHUDState(rawValue: stateStr) else { return }
            let label = info["label"] as? String
            let autoHide: TimeInterval?
            switch state {
            case .scanning: autoHide = 7.0
            case .success:  autoHide = 1.65
            case .failed:   autoHide = 1.7
            case .hide:     autoHide = nil
            }
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                self.log("hud-remote(\(state.rawValue)) screen=\(screen.frame)")
            }
            FaceHUDController.shared.show(state: state, label: label, autoHideAfter: autoHide)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                if !FaceHUDController.shared.lastFrameLog.isEmpty {
                    self.log(FaceHUDController.shared.lastFrameLog)
                }
            }
        }

        // Pre-warm Glance animation pill, recognizer models, and AVF session (NO persistent password in RAM)
        FaceHUDController.shared.preload()
        FaceHUDController.shared.setLockSpaceActive(isLocked)
        dnc.addObserver(forName: NSNotification.Name("com.erhai.face.keychainChanged"), object: nil, queue: .main) { [weak self] _ in
            self?.consecutivePasswordFailures = 0
            self?.log("keychain credentials updated (ephemeral on-demand mode active)")
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let cfg = self.paths.loadConfig()
            FaceEngine.warmUp(engine: cfg.engine, forceCPU: cfg.forceCPU, onnxThreads: cfg.onnxThreads)
            if cfg.engine != "onnx" && cfg.engine != "sface" && cfg.forceCPU {
                // Also pre-warm GPU path for instant unlocked `sudo` verification on Vision engine
                FaceEngine.warmUp(engine: cfg.engine, forceCPU: false, onnxThreads: cfg.onnxThreads)
            }
            let avfReady = self.warmAVF.prepareIfAuthorized()
            let camAuth = WarmAVFCapture.authorizationStatusString
            _ = self.loadCachedStore()
            self.log("warm-up done in \(Int(Date().timeIntervalSince(t0) * 1000))ms (engine=\(cfg.engine), onnxReady=\(FaceEngine.isOnnxEngineReady(for: cfg.engine)), fas=\(FaceEngine.isAntiSpoofAvailable), forceCPU=\(cfg.forceCPU), avfReady=\(avfReady), camAuth=\(camAuth))")
            if cfg.backend != "erhai" && camAuth == "notDetermined" {
                self.triggerCameraPermissionRequest(reason: "startup")
            }
        }
        startVerifyRPCServer()
        startGUIAuthMonitor()

        NSApplication.shared.setActivationPolicy(.prohibited)
        RunLoop.main.run()
    }

    private func triggerCameraPermissionRequest(reason: String) {
        let before = WarmAVFCapture.authorizationStatusString
        log("camera permission request(\(reason)): current=\(before)")
        warmAVF.requestCameraAccessIfNeeded { [weak self] ready, after in
            self?.log("camera permission result(\(reason)): status=\(after) avfReady=\(ready)")
        }
    }

    private func handleLocked() {
        isLocked = true
        lastLockTime = Date()
        // Immediately release the camera when locking so idle standby never keeps it active.
        warmAVF.cancel()
        FaceHUDController.shared.setLockSpaceActive(true)
        log("screen locked")
    }

    private func handleUnlocked() {
        isLocked = false
        consecutivePasswordFailures = 0
        // Keep lock space briefly if a success animation is playing out, then undelegate
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            if !(self?.isLocked ?? false) {
                FaceHUDController.shared.setLockSpaceActive(false)
            }
        }
        log("screen unlocked")
    }

    private func startEarlyPowerWakeMonitor() {
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var notifyPort: IONotificationPortRef?
        let rootPort = IORegisterForSystemPower(
            selfPtr,
            &notifyPort,
            { refcon, _, messageType, messageArg in
                guard let refcon = refcon else { return }
                let daemon = Unmanaged<UnlockDaemon>.fromOpaque(refcon).takeUnretainedValue()
                daemon.handleSystemPowerMessage(messageType: messageType, messageArg: messageArg)
            },
            &powerNotifier
        )
        powerRootPort = rootPort
        powerNotifyPort = notifyPort

        if let np = notifyPort {
            let rlSrc = IONotificationPortGetRunLoopSource(np).takeUnretainedValue()
            CFRunLoopAddSource(CFRunLoopGetMain(), rlSrc, .commonModes)

            // Register display-level power interest so display-only wakes (without full system sleep)
            // also pre-start the camera early.
            for clsName in ["IODisplayWrangler", "NativeGopDisplay"] {
                guard let matching = IOServiceMatching(clsName) else { continue }
                var iter: io_iterator_t = 0
                let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter)
                guard kr == KERN_SUCCESS else { continue }
                defer { IOObjectRelease(iter) }
                while true {
                    let svc = IOIteratorNext(iter)
                    if svc == 0 { break }
                    defer { IOObjectRelease(svc) }
                    if clsName == "NativeGopDisplay" {
                        // Only watch the built-in panel that supports display power messages
                        let prop = IORegistryEntryCreateCFProperty(svc, "sm8750-display-power-messages" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                        if (prop as? Bool) != true { continue }
                    }
                    var notifier: io_object_t = 0
                    let cb: IOServiceInterestCallback = { refcon, _, messageType, _ in
                        guard let refcon = refcon else { return }
                        let daemon = Unmanaged<UnlockDaemon>.fromOpaque(refcon).takeUnretainedValue()
                        daemon.handleDisplayPowerMessage(messageType: messageType)
                    }
                    let added = IOServiceAddInterestNotification(np, svc, kIOGeneralInterest, cb, selfPtr, &notifier)
                    if added == KERN_SUCCESS && notifier != 0 {
                        displayNotifiers.append(notifier)
                    }
                }
            }
        }
        log("early power-wake monitor active (rootPort=\(rootPort != 0), displayHooks=\(displayNotifiers.count))")
    }

    private func handleSystemPowerMessage(messageType: UInt32, messageArg: UnsafeMutableRawPointer?) {
        switch messageType {
        case Self.msgCanSystemSleep, Self.msgSystemWillSleep:
            if messageType == Self.msgSystemWillSleep {
                warmAVF.cancel()
            }
            if powerRootPort != 0 {
                IOAllowPowerChange(powerRootPort, Int(bitPattern: messageArg))
            }
        case Self.msgSystemWillPowerOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleEarlyWake(source: "ioWillPowerOn")
            }
        case Self.msgSystemHasPoweredOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleWake(source: "ioHasPoweredOn")
            }
        default:
            break
        }
    }

    private func handleDisplayPowerMessage(messageType: UInt32) {
        switch messageType {
        case Self.msgDeviceWillPowerOff:
            warmAVF.cancel()
        case Self.msgDeviceWillPowerOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleEarlyWake(source: "displayWillOn")
            }
        case Self.msgDeviceHasPoweredOn:
            DispatchQueue.main.async { [weak self] in
                self?.handleWake(source: "displayOn")
            }
        default:
            break
        }
    }

    private func handleEarlyWake(source: String) {
        if isVerifyCurrentlyInFlight() { return }
        guard Self.isScreenCurrentlyLocked() else { return }
        isLocked = true
        earlyWakeStart = Date()
        earlyWakeSource = source
        handleWake(source: source)
    }

    private func handleWake(source: String) {
        let actuallyLocked = Self.isScreenCurrentlyLocked()
        isLocked = actuallyLocked
        guard actuallyLocked else {
            if !source.hasPrefix("display") {
                log("wake(\(source)): screen not locked, skip")
            }
            return
        }
        if isVerifyCurrentlyInFlight() {
            if let early = earlyWakeStart, !earlyWakeSource.isEmpty, source != earlyWakeSource {
                let leadMs = Int(Date().timeIntervalSince(early) * 1000)
                log("wake(\(source)): already in flight (headStart=\(leadMs)ms from \(earlyWakeSource))")
            }
            return
        }
        if paths.isPaused() {
            log("wake(\(source)): paused, skip")
            return
        }
        if consecutivePasswordFailures >= maxPasswordFailures {
            log("wake(\(source)): reached max password failures (\(maxPasswordFailures)), waiting for manual unlock")
            return
        }

        let cfg = loadCachedConfig()
        let sinceLock = Date().timeIntervalSince(lastLockTime)
        if source != "manual" && sinceLock < cfg.lockCooldownSeconds {
            let delay = cfg.lockCooldownSeconds - sinceLock
            log(String(format: "wake(%@): within lock cooldown, delaying %.1fs", source, delay))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.1) { [weak self] in
                self?.attemptUnlock(source: "\(source)-after-cooldown")
            }
            return
        }

        // Start recognition immediately on wake (camera warm-up itself already takes ~307ms)
        attemptUnlock(source: source)
    }

    /// Runs a tiny Unix-domain socket RPC (`~/.config/erhai-face/verify.sock`, mode 0600)
    /// so `sudo` PAM verifies through the already-warm daemon with singleflight request coalescing.
    private func startVerifyRPCServer() {
        try? paths.ensureConfigDir()
        let sockPath = socketPath
        unlink(sockPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("rpc socket create failed: errno=\(errno)")
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = sockPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            bytes.withUnsafeBytes { src in
                ptr.copyMemory(from: src)
            }
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        guard bindRes == 0 else {
            log("rpc bind failed: errno=\(errno)")
            close(fd)
            return
        }
        chmod(sockPath, 0o600)
        guard listen(fd, 8) == 0 else {
            log("rpc listen failed: errno=\(errno)")
            close(fd)
            return
        }
        rpcSocketFD = fd
        log("rpc listening at \(sockPath)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self = self, self.rpcSocketFD >= 0 {
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                    defer { close(client) }
                    guard let self = self else { return }
                    var buf = [UInt8](repeating: 0, count: 64)
                    let n = recv(client, &buf, buf.count, 0)
                    guard n > 0 else { return }
                    let cmd = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard cmd == "VERIFY" else {
                        self.sendRPC(client, "ERR bad_cmd\n")
                        return
                    }
                    let (matched, detail) = self.runRPCVerify()
                    self.sendRPC(client, matched ? "OK \(detail)\n" : "FAIL \(detail)\n")
                }
            }
        }
    }

    private func sendRPC(_ fd: Int32, _ text: String) {
        text.withCString { ptr in
            _ = send(fd, ptr, strlen(ptr), 0)
        }
    }

    /// Unlocked verification path (`sudo`): coalesces concurrent requests onto one active camera stream.
    private func runRPCVerify() -> (Bool, String) {
        guard !paths.isPaused() else { return (false, "paused") }
        let store = loadCachedStore()
        guard !store.templates.isEmpty else { return (false, "no_templates") }
        let cfg = loadCachedConfig()

        let joinSem = DispatchSemaphore(value: 0)
        var joinedResult: (Bool, String) = (false, "coalesced_timeout")
        let isLeader = beginOrJoinVerify { res in
            joinedResult = res
            joinSem.signal()
        }
        if !isLeader {
            let waitLimit = min(6.0, max(2.0, cfg.timeoutSeconds + 0.5))
            if joinSem.wait(timeout: .now() + waitLimit) == .timedOut {
                log("rpc: coalesced waiter timed out")
                return (false, "coalesced_timeout")
            }
            log("rpc: coalesced onto in-flight verification -> matched=\(joinedResult.0)")
            return joinedResult
        }

        var matched = false
        var info = "aborted"
        defer {
            finishVerify(matched: matched, info: info)
        }

        let locked = Self.isScreenCurrentlyLocked()
        let useCPU = locked ? cfg.forceCPU : false
        let tStart = Date()

        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 6.0)
        (matched, info) = performFastMatch(
            source: "rpc",
            store: store,
            cfg: cfg,
            useCPU: useCPU,
            tStart: tStart,
            stopIfUnlocked: false
        )
        FaceHUDController.shared.show(
            state: matched ? .success : .failed,
            label: matched ? "验证通过" : "未识别",
            autoHideAfter: matched ? 1.4 : 1.3
        )
        return (matched, info)
    }

    /// Unified fast verification using warm AVFoundation stream (zero subprocess, zero PNG, 3-33ms retries),
    /// with seamless fallback to erhai-camera if AVF isn't authorized or fails to start.
    private func performFastMatch(
        source: String,
        store: TemplateStore,
        cfg: AppConfig,
        useCPU: Bool,
        tStart: Date,
        stopIfUnlocked: Bool
    ) -> (Bool, String) {
        var matchedResult = false
        var lastInfo = "no_face"
        var attemptNum = 0

        let tryAVF = (cfg.backend != "erhai") && warmAVF.isAuthorized
        if tryAVF {
            let avfOK = warmAVF.runPixelBufferStream(maxFrames: 10, timeout: min(4.0, cfg.timeoutSeconds)) { [weak self] pb, capMs in
                guard let self = self else { return true }
                if stopIfUnlocked && !Self.isScreenCurrentlyLocked() {
                    lastInfo = "already_unlocked"
                    return true
                }
                attemptNum += 1
                let tVis = Date()
                let res = FaceEngine.extract(from: pb, config: cfg, requireQuality: false, forceCPUOverride: useCPU)
                let visMs = Int(Date().timeIntervalSince(tVis) * 1000)
                let totalMs = Int(Date().timeIntervalSince(tStart) * 1000)
                switch res {
                case .success(let face):
                    let m = FaceEngine.match(embedding: face.embedding, revision: face.revision, model: face.model, against: store.templates, config: cfg)
                    let liveStr = face.livenessScore.map { String(format: "%.2f", $0) } ?? "n/a"
                    self.log(String(format: "attempt(%@-avf) #%d: cap=%dms vis=%dms total=%dms eng=%@ cpu=%@ live=%@ dist=%.4f cos=%.4f thr=%.4f match=%@",
                                    source, attemptNum, capMs, visMs, totalMs, face.model, useCPU ? "Y" : "N", liveStr,
                                    m.bestDistance, m.bestCosine, m.threshold, m.matched ? "YES" : "NO"))
                    lastInfo = String(format: "%.4f %.4f", m.bestDistance, m.bestCosine)
                    if m.matched {
                        matchedResult = true
                        return true
                    }
                case .noFace:
                    lastInfo = "no_face"
                    if attemptNum == 1 {
                        self.log("attempt(\(source)-avf) #1: cap=\(capMs)ms vis=\(visMs)ms total=\(totalMs)ms no face")
                    }
                case .tooSmall(let r):
                    lastInfo = String(format: "too_small:%.2f", r)
                case .tooDark(let b):
                    lastInfo = String(format: "too_dark:%.2f", b)
                case .eyesMissing:
                    lastInfo = "eyes_missing"
                case .spoofDetected(let score):
                    lastInfo = String(format: "spoof_detected:%.2f", score)
                    self.log(String(format: "attempt(%@-avf) #%d: cap=%dms vis=%dms spoof blocked (liveness=%.2f < %.2f)",
                                    source, attemptNum, capMs, visMs, score, cfg.antiSpoofThreshold))
                case .failed(let msg):
                    lastInfo = msg
                }
                return false
            }
            if avfOK {
                return (matchedResult, lastInfo)
            }
            log("attempt(\(source)): AVF stream unavailable, falling back to erhai-camera")
        }

        // Fallback: erhai-camera subprocess
        let attempts = max(1, cfg.maxWakeAttempts)
        for i in 1...attempts {
            if stopIfUnlocked && !Self.isScreenCurrentlyLocked() {
                return (false, "already_unlocked")
            }
            guard !paths.isPaused() else { return (false, "paused") }
            do {
                let (img, capMs) = try CameraCapture.captureFrame(
                    backend: .erhai,
                    warmupFrames: cfg.warmupFrames,
                    timeout: cfg.timeoutSeconds
                )
                let tVis = Date()
                let res = FaceEngine.extract(from: img, config: cfg, requireQuality: false, forceCPUOverride: useCPU)
                let visMs = Int(Date().timeIntervalSince(tVis) * 1000)
                let totalMs = Int(Date().timeIntervalSince(tStart) * 1000)
                switch res {
                case .success(let face):
                    let m = FaceEngine.match(embedding: face.embedding, revision: face.revision, model: face.model, against: store.templates, config: cfg)
                    let liveStr = face.livenessScore.map { String(format: "%.2f", $0) } ?? "n/a"
                    log(String(format: "attempt(%@) #%d: cap=%dms vis=%dms total=%dms eng=%@ cpu=%@ live=%@ dist=%.4f cos=%.4f thr=%.4f match=%@",
                                   source, i, capMs, visMs, totalMs, face.model, useCPU ? "Y" : "N", liveStr,
                                   m.bestDistance, m.bestCosine, m.threshold, m.matched ? "YES" : "NO"))
                    lastInfo = String(format: "%.4f %.4f", m.bestDistance, m.bestCosine)
                    if m.matched {
                        return (true, lastInfo)
                    }
                case .noFace:
                    lastInfo = "no_face"
                    log("attempt(\(source)) #\(i): cap=\(capMs)ms vis=\(visMs)ms total=\(totalMs)ms no face")
                case .tooSmall(let r):
                    lastInfo = String(format: "too_small:%.2f", r)
                case .tooDark(let b):
                    lastInfo = String(format: "too_dark:%.2f", b)
                case .eyesMissing:
                    lastInfo = "eyes_missing"
                case .spoofDetected(let score):
                    lastInfo = String(format: "spoof_detected:%.2f", score)
                    log(String(format: "attempt(%@) #%d: spoof blocked (liveness=%.2f < %.2f)",
                                   source, i, score, cfg.antiSpoofThreshold))
                case .failed(let msg):
                    lastInfo = msg
                }
            } catch {
                lastInfo = error.localizedDescription
                log("attempt(\(source)) #\(i): camera error \(error.localizedDescription)")
            }
        }
        return (false, lastInfo)
    }

    private func loadCachedConfig() -> AppConfig {
        let attrs = try? FileManager.default.attributesOfItem(atPath: paths.configFile.path)
        let mtime = attrs?[.modificationDate] as? Date
        configLock.lock()
        defer { configLock.unlock() }
        if let cached = cachedConfig, cachedConfigMtime == mtime {
            return cached
        }
        let loaded = paths.loadConfig()
        cachedConfig = loaded
        cachedConfigMtime = mtime
        return loaded
    }

    // MARK: - GUI SecurityAgent Prompt Autofill

    private func startGUIAuthMonitor() {
        let timer = DispatchSource.makeTimerSource(queue: guiAuthQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: .milliseconds(300), leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.checkForGUIAuthPrompt()
        }
        guiAuthTimer = timer
        timer.resume()
        log("gui-auth monitor active (allowlist=\(Self.trustedGUIAuthBundles.count))")
    }

    private func focusedTrustedAuthField() -> (pid: pid_t, bundleID: String, key: String)? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focused = focusedObj else {
            return nil
        }
        let el = focused as! AXUIElement

        var roleObj: CFTypeRef?
        var subroleObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleObj) == .success,
              let role = roleObj as? String, role == (kAXTextFieldRole as String),
              AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleObj) == .success,
              let subrole = subroleObj as? String, subrole == "AXSecureTextField" else {
            return nil
        }

        var pid: pid_t = 0
        guard AXUIElementGetPid(el, &pid) == .success, pid > 0,
              let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              Self.trustedGUIAuthBundles.contains(bundleID),
              let execPath = app.executableURL?.path,
              execPath.hasPrefix("/System/") else {
            return nil
        }

        var pos = CGPoint.zero
        var size = CGSize.zero
        var posVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posVal) == .success,
           let pv = posVal, CFGetTypeID(pv) == AXValueGetTypeID() {
            AXValueGetValue(pv as! AXValue, .cgPoint, &pos)
        }
        var sizeVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeVal) == .success,
           let sv = sizeVal, CFGetTypeID(sv) == AXValueGetTypeID() {
            AXValueGetValue(sv as! AXValue, .cgSize, &size)
        }
        let key = "\(pid):\(Int(pos.x / 20)):\(Int(pos.y / 20)):\(Int(size.width / 20)):\(Int(size.height / 20))"
        return (pid: pid, bundleID: bundleID, key: key)
    }

    private func checkForGUIAuthPrompt() {
        guard !Self.isScreenCurrentlyLocked() else {
            guiAuthKeyLock.lock()
            lastHandledGUIAuthKey = nil
            guiAuthKeyLock.unlock()
            return
        }
        guard !isVerifyCurrentlyInFlight(),
              !paths.isPaused(),
              Self.isAccessibilityTrusted(prompt: false) else {
            return
        }
        let cfg = loadCachedConfig()
        guard cfg.guiAuthEnabled else { return }

        guard let target = focusedTrustedAuthField() else {
            guiAuthKeyLock.lock()
            lastHandledGUIAuthKey = nil
            guiAuthKeyLock.unlock()
            return
        }

        guiAuthKeyLock.lock()
        let alreadyHandled = (lastHandledGUIAuthKey == target.key)
        if !alreadyHandled {
            lastHandledGUIAuthKey = target.key
        }
        guiAuthKeyLock.unlock()
        guard !alreadyHandled else { return }

        DispatchQueue.main.async { [weak self] in
            self?.attemptGUIAuth(target: target, cfg: cfg)
        }
    }

    private func isTargetAuthFieldStillFocused(_ target: (pid: pid_t, bundleID: String, key: String)) -> Bool {
        guard !Self.isScreenCurrentlyLocked(),
              let nowTarget = focusedTrustedAuthField() else {
            return false
        }
        return nowTarget.pid == target.pid && nowTarget.bundleID == target.bundleID
    }

    private func attemptGUIAuth(target: (pid: pid_t, bundleID: String, key: String), cfg: AppConfig) {
        guard !Self.isScreenCurrentlyLocked(), !paths.isPaused() else { return }
        let store = loadCachedStore()
        guard !store.templates.isEmpty, PasswordKeychain.exists() else { return }
        guard tryBeginExclusiveVerify() else { return }

        let tStart = Date()
        let prefetch = EphemeralSecretPrefetch()
        log("gui-auth: detected \(target.bundleID) (pid=\(target.pid))")
        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 6.0)

        DispatchQueue.global(qos: .userInteractive).async {
            var matched = false
            var info = "aborted"
            defer {
                prefetch.discard()
                self.finishVerify(matched: matched, info: info)
            }
            (matched, info) = self.performFastMatch(
                source: "gui-auth",
                store: store,
                cfg: cfg,
                useCPU: false,
                tStart: tStart,
                stopIfUnlocked: false
            )
            guard self.isTargetAuthFieldStillFocused(target) else {
                FaceHUDController.shared.show(state: .hide)
                self.log("gui-auth: focus left \(target.bundleID), aborted without typing")
                return
            }
            if matched {
                let (secret, status, keyMs) = prefetch.take()
                defer { secret?.wipe() }
                guard let lockedSecret = secret else {
                    FaceHUDController.shared.show(state: .failed, label: "未读取密码", autoHideAfter: 1.3)
                    self.log("[gui-auth:\(target.bundleID)] failed to read Keychain (OSStatus=\(status), keyMs=\(keyMs))")
                    return
                }
                let targetPid: pid_t? = cfg.guiAuthTargetedPost ? target.pid : nil
                let typed = self.injectLockedSecret(
                    lockedSecret,
                    targetPid: targetPid,
                    stillValid: { self.isTargetAuthFieldStillFocused(target) }
                )
                if typed {
                    FaceHUDController.shared.show(state: .success, label: "验证通过", autoHideAfter: 1.4)
                    self.log("[gui-auth:\(target.bundleID)(pid=\(target.pid))] typed credentials via CGEvent (keyMs=\(keyMs), targetedPid=\(targetPid != nil))")
                } else {
                    FaceHUDController.shared.show(state: .hide)
                    self.log("[gui-auth:\(target.bundleID)(pid=\(target.pid))] focus changed mid-injection, aborted before Return")
                }
            } else {
                FaceHUDController.shared.show(state: .failed, label: "未识别", autoHideAfter: 1.3)
            }
        }
    }

    private func loadCachedStore() -> TemplateStore {
        let attrs = try? FileManager.default.attributesOfItem(atPath: paths.templatesFile.path)
        let mtime = attrs?[.modificationDate] as? Date
        storeLock.lock()
        defer { storeLock.unlock() }
        if let cached = cachedStore, cachedStoreMtime == mtime {
            return cached
        }
        let loaded = paths.loadStore()
        cachedStore = loaded
        cachedStoreMtime = mtime
        return loaded
    }

    // MARK: - Lock-Screen Auto Unlock

    private func attemptUnlock(source: String) {
        guard Self.isScreenCurrentlyLocked() else { return }
        guard !paths.isPaused() else { return }

        let store = loadCachedStore()
        guard !store.templates.isEmpty else {
            log("attempt(\(source)): no enrolled face templates")
            return
        }
        guard PasswordKeychain.exists() else {
            log("attempt(\(source)): no password stored in Keychain (run `erhai-face set-password`)")
            return
        }
        guard Self.isAccessibilityTrusted(prompt: false) else {
            log("attempt(\(source)): Accessibility permission not granted")
            return
        }
        guard tryBeginExclusiveVerify() else { return }

        let cfg = loadCachedConfig()
        let wakeStart = Date()
        // Overlap Keychain read with ~307ms camera power-on so password stays out of idle RAM with 0ms penalty
        let prefetch = EphemeralSecretPrefetch()
        log("attempt(\(source)): started (warmup=\(cfg.warmupFrames), backend=\(cfg.backend), avfAuth=\(warmAVF.isAuthorized))")

        DispatchQueue.global(qos: .userInteractive).async {
            var matched = false
            var info = "aborted"
            defer {
                prefetch.discard()
                self.finishVerify(matched: matched, info: info)
                DispatchQueue.main.async {
                    self.earlyWakeStart = nil
                    self.earlyWakeSource = ""
                }
            }
            (matched, info) = self.performFastMatch(
                source: source,
                store: store,
                cfg: cfg,
                useCPU: cfg.forceCPU,
                tStart: wakeStart,
                stopIfUnlocked: true
            )
            if matched {
                FaceHUDController.shared.show(state: .success, label: "已解锁", autoHideAfter: 1.5)
                self.performPasswordEntry(wakeFirst: cfg.wakeLockFieldBeforeTyping, prefetch: prefetch)
            } else if Self.isScreenCurrentlyLocked() {
                FaceHUDController.shared.show(state: .failed, label: "未识别", autoHideAfter: 1.5)
            } else {
                FaceHUDController.shared.show(state: .hide)
            }
        }
        FaceHUDController.shared.show(state: .scanning, label: "正在识别面容", autoHideAfter: 8.0)
    }

    private func performPasswordEntry(wakeFirst: Bool, prefetch: EphemeralSecretPrefetch) {
        guard Self.isScreenCurrentlyLocked() else { return }
        // If an early power-wake matched before the display panel finished lighting up,
        // wait briefly (<=400ms) for the display to wake so loginwindow receives every keystroke.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            let tWait = Date()
            while CGDisplayIsAsleep(CGMainDisplayID()) != 0 && Date().timeIntervalSince(tWait) < 0.4 {
                Thread.sleep(forTimeInterval: 0.01)
            }
            let waitMs = Int(Date().timeIntervalSince(tWait) * 1000)
            if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
                log("display still asleep after \(waitMs)ms, skipping password typing")
                return
            }
            log("waited \(waitMs)ms for display wake before typing")
            guard Self.isScreenCurrentlyLocked() else { return }
        }

        let (secret, status, keyMs) = prefetch.take()
        defer { secret?.wipe() }
        guard let lockedSecret = secret else {
            log("failed to read password from Keychain (OSStatus=\(status), keyMs=\(keyMs))")
            return
        }

        if wakeFirst {
            sendKeyCode(56, targetPid: nil)
            Thread.sleep(forTimeInterval: 0.015)
        }

        let typed = injectLockedSecret(
            lockedSecret,
            targetPid: nil,
            stillValid: { Self.isScreenCurrentlyLocked() }
        )
        guard typed else {
            log("screen unlocked mid-typing, aborted Return keystroke")
            return
        }
        log("typed unlock credentials via CGEvent (prefetchKeyMs=\(keyMs))")

        // Verify unlock succeeded so we don't spam wrong password on future wakes
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self = self else { return }
            if Self.isScreenCurrentlyLocked() {
                self.consecutivePasswordFailures += 1
                self.log("warning: screen still locked after unlock attempt (\(self.consecutivePasswordFailures)/\(self.maxPasswordFailures))")
            } else {
                self.consecutivePasswordFailures = 0
                self.log("unlock confirmed")
            }
        }
    }

    // MARK: - Hardened CGEvent Keystroke Injection

    /// Injects UTF-16 credentials in batched CGEvent chunks (up to 16 UniChars per event, preserving
    /// UTF-16 surrogate pairs) and re-validates `stillValid()` before every chunk and before pressing Return.
    private func injectLockedSecret(
        _ secret: LockedSecret,
        targetPid: pid_t?,
        stillValid: () -> Bool
    ) -> Bool {
        guard stillValid() else { return false }
        let src = CGEventSource(stateID: .hidSystemState)
        let maxChunk = 16

        let chunksDelivered = secret.withUTF16Units { units -> Bool in
            var idx = 0
            while idx < units.count {
                guard stillValid() else { return false }
                var end = min(units.count, idx + maxChunk)
                // Do not split a UTF-16 surrogate pair across two CGEvent chunks
                if end < units.count && units[end - 1] >= 0xD800 && units[end - 1] <= 0xDBFF {
                    end -= 1
                }
                let len = end - idx
                guard len > 0,
                      let base = units.baseAddress?.advanced(by: idx),
                      let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                    return false
                }
                down.keyboardSetUnicodeString(stringLength: len, unicodeString: base)
                up.keyboardSetUnicodeString(stringLength: len, unicodeString: base)
                postKeyboardEvents(down: down, up: up, targetPid: targetPid)
                idx = end
                if idx < units.count {
                    Thread.sleep(forTimeInterval: 0.001)
                }
            }
            return true
        } ?? false

        guard chunksDelivered else { return false }
        Thread.sleep(forTimeInterval: 0.010)
        // Final focus / lock-state check immediately before submitting Return
        guard stillValid() else { return false }
        sendKeyCode(36, targetPid: targetPid)
        return true
    }

    private func sendKeyCode(_ keyCode: CGKeyCode, targetPid: pid_t?) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
            postKeyboardEvents(down: down, up: up, targetPid: targetPid)
        }
    }

    private func postKeyboardEvents(down: CGEvent, up: CGEvent, targetPid: pid_t?) {
        if let pid = targetPid, pid > 0 {
            down.postToPid(pid)
            up.postToPid(pid)
        } else {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    private func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)\n"
        if let data = line.data(using: .utf8) {
            try? paths.ensureConfigDir()
            let logURL = paths.daemonLogFile
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: logURL.path)
            }
        }
        if loadCachedConfig().daemonDebug {
            fputs(line, stderr)
        }
    }
}
