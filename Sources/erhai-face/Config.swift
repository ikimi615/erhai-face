import Foundation

struct AppConfig: Codable {
    /// Camera backend: "auto", "erhai", or "avf"
    var backend: String = "auto"
    /// Maximum Euclidean distance between L2-normalized Vision embeddings for a match (lower = stricter).
    /// Note: typical same-person Vision feature-print distance on eye-aligned face crops is ~0.35-0.65;
    /// calibrate with `erhai-face verify --verbose` on your tablet lighting!
    var threshold: Double = 0.62
    /// Minimum cosine similarity for Vision embeddings (derived from L2 distance for unit vectors: 1 - d^2/2)
    var minCosineSimilarity: Double = 0.80
    /// Verification timeout in seconds
    var timeoutSeconds: Double = 5.0
    /// Number of warmup frames passed to erhai-camera (--frames) so auto-exposure settles
    var warmupFrames: Int = 1
    /// Minimum face bounding-box width ratio relative to image width
    var minFaceWidthRatio: Double = 0.12
    /// Maximum retry frames during one verify session
    var maxVerifyAttempts: Int = 4
    /// Seconds to ignore auto-unlock right after locking (prevents instant self-unlock)
    var lockCooldownSeconds: Double = 1.0
    /// Maximum failed face attempts on a single wake before waiting for next wake
    var maxWakeAttempts: Int = 3
    /// Send a gentle wake key (Shift) before typing password on lock screen
    var wakeLockFieldBeforeTyping: Bool = true
    /// Optional brightness range check (0..1)
    var minMeanBrightness: Double = 0.08
    /// Check facial landmark topology (both Vision eye landmarks and ONNX 5-point geometry)
    var requireEyeLandmarks: Bool = true
    /// Enable verbose logging in unlock daemon
    var daemonDebug: Bool = false
    /// HUD animation style: "original" (Glance 160x160 rounded square) or "minimal" (compact capsule)
    var hudStyle: String = "original"
    /// HUD scale multiplier (0.5 ... 2.0)
    var hudScale: Double = 1.0
    /// HUD anchor position: "top" (under front camera) or "center" (screen center)
    var hudPosition: String = "top"
    /// Horizontal offset in points (positive = right, negative = left)
    var hudOffsetX: Double = 0
    /// Vertical offset in points (when "top": distance down from top edge; when "center": positive = up)
    var hudOffsetY: Double = 3
    /// Force Vision to run on CPU instead of Adreno 830 GPU (avoids 3s+ lock-screen GPU contention stalls)
    var forceCPU: Bool = true
    /// Recognition engine: "onnx" (YuNet + MobileFaceNet w600k_mbf), "sface" (YuNet + OpenCV SFace Apache-2.0), "vision-rev1", or "vision-rev2"
    var engine: String = "onnx"
    /// Intra-op CPU threads for ONNX Runtime (default 6 balances speed & responsiveness on 8-core Snapdragon)
    var onnxThreads: Int = 6
    /// Maximum Euclidean distance for ONNX MobileFaceNet L2-normalized embeddings (1 - cos = d^2/2)
    var onnxThreshold: Double = 1.05
    /// Minimum cosine similarity for ONNX MobileFaceNet embeddings (typical same-person: 0.55..0.85, diff: <0.25)
    var onnxMinCosine: Double = 0.45
    /// Maximum Euclidean distance for OpenCV Zoo SFace L2-normalized 128-d embeddings (official default: 1.128)
    var sfaceThreshold: Double = 1.128
    /// Minimum cosine similarity for OpenCV Zoo SFace 128-d embeddings (official default: 0.363)
    var sfaceMinCosine: Double = 0.363
    /// Run MiniFASNetV2 silent anti-spoofing check when minifasnet_v2.onnx is installed
    var antiSpoofEnabled: Bool = true
    /// Minimum real-face probability [0.05..0.99] from MiniFASNetV2 (default 0.50 = logit_diff >= 0)
    var antiSpoofThreshold: Double = 0.50
    /// Auto-trigger face auth on trusted macOS GUI password dialogs (SecurityAgent / LocalAuthenticationRemoteService / CoreServicesUIAgent)
    var guiAuthEnabled: Bool = true
    /// Deliver GUI dialog keystrokes via CGEvent.postToPid instead of global HID tap (opt-in; some XPC sheets require HID tap)
    var guiAuthTargetedPost: Bool = false

    static let `default` = AppConfig()

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.default
        backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? d.backend
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? d.threshold
        minCosineSimilarity = try c.decodeIfPresent(Double.self, forKey: .minCosineSimilarity) ?? d.minCosineSimilarity
        timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
        warmupFrames = try c.decodeIfPresent(Int.self, forKey: .warmupFrames) ?? d.warmupFrames
        minFaceWidthRatio = try c.decodeIfPresent(Double.self, forKey: .minFaceWidthRatio) ?? d.minFaceWidthRatio
        maxVerifyAttempts = try c.decodeIfPresent(Int.self, forKey: .maxVerifyAttempts) ?? d.maxVerifyAttempts
        lockCooldownSeconds = try c.decodeIfPresent(Double.self, forKey: .lockCooldownSeconds) ?? d.lockCooldownSeconds
        maxWakeAttempts = try c.decodeIfPresent(Int.self, forKey: .maxWakeAttempts) ?? d.maxWakeAttempts
        wakeLockFieldBeforeTyping = try c.decodeIfPresent(Bool.self, forKey: .wakeLockFieldBeforeTyping) ?? d.wakeLockFieldBeforeTyping
        minMeanBrightness = try c.decodeIfPresent(Double.self, forKey: .minMeanBrightness) ?? d.minMeanBrightness
        requireEyeLandmarks = try c.decodeIfPresent(Bool.self, forKey: .requireEyeLandmarks) ?? d.requireEyeLandmarks
        daemonDebug = try c.decodeIfPresent(Bool.self, forKey: .daemonDebug) ?? d.daemonDebug
        hudStyle = try c.decodeIfPresent(String.self, forKey: .hudStyle) ?? d.hudStyle
        hudScale = try c.decodeIfPresent(Double.self, forKey: .hudScale) ?? d.hudScale
        hudPosition = try c.decodeIfPresent(String.self, forKey: .hudPosition) ?? d.hudPosition
        hudOffsetX = try c.decodeIfPresent(Double.self, forKey: .hudOffsetX) ?? d.hudOffsetX
        hudOffsetY = try c.decodeIfPresent(Double.self, forKey: .hudOffsetY) ?? d.hudOffsetY
        forceCPU = try c.decodeIfPresent(Bool.self, forKey: .forceCPU) ?? d.forceCPU
        engine = try c.decodeIfPresent(String.self, forKey: .engine) ?? d.engine
        onnxThreads = try c.decodeIfPresent(Int.self, forKey: .onnxThreads) ?? d.onnxThreads
        onnxThreshold = try c.decodeIfPresent(Double.self, forKey: .onnxThreshold) ?? d.onnxThreshold
        onnxMinCosine = try c.decodeIfPresent(Double.self, forKey: .onnxMinCosine) ?? d.onnxMinCosine
        sfaceThreshold = try c.decodeIfPresent(Double.self, forKey: .sfaceThreshold) ?? d.sfaceThreshold
        sfaceMinCosine = try c.decodeIfPresent(Double.self, forKey: .sfaceMinCosine) ?? d.sfaceMinCosine
        antiSpoofEnabled = try c.decodeIfPresent(Bool.self, forKey: .antiSpoofEnabled) ?? d.antiSpoofEnabled
        antiSpoofThreshold = try c.decodeIfPresent(Double.self, forKey: .antiSpoofThreshold) ?? d.antiSpoofThreshold
        guiAuthEnabled = try c.decodeIfPresent(Bool.self, forKey: .guiAuthEnabled) ?? d.guiAuthEnabled
        guiAuthTargetedPost = try c.decodeIfPresent(Bool.self, forKey: .guiAuthTargetedPost) ?? d.guiAuthTargetedPost
    }
}

struct FaceTemplate: Codable, Identifiable {
    var id: String
    var label: String
    var createdAt: String
    var embeddingDim: Int
    /// Base64-encoded little-endian Float32 L2-normalized embedding
    var embeddingBase64: String
    /// Engine revision used to generate this embedding
    var revision: Int
    /// Source model identifier ("mbf-w600k", "sface-2021dec", "vision-featureprint", etc.)
    var model: String

    func floatVector() -> [Float]? {
        guard let data = Data(base64Encoded: embeddingBase64) else { return nil }
        guard data.count == embeddingDim * MemoryLayout<Float>.size else { return nil }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }

    static func encodeVector(_ vector: [Float]) -> String {
        var copy = vector
        return Data(bytes: &copy, count: copy.count * MemoryLayout<Float>.size).base64EncodedString()
    }
}

struct TemplateStore: Codable {
    var version: Int = 1
    var templates: [FaceTemplate] = []
}

final class Paths {
    let configDir: URL
    var configFile: URL { configDir.appendingPathComponent("config.json") }
    var templatesFile: URL { configDir.appendingPathComponent("templates.json") }
    var pausedFile: URL { configDir.appendingPathComponent("paused") }
    var daemonLogFile: URL { configDir.appendingPathComponent("daemon.log") }

    init(configDirOverride: String? = nil) {
        if let override = configDirOverride, !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            self.configDir = URL(fileURLWithPath: expanded, isDirectory: true)
        } else if let env = ProcessInfo.processInfo.environment["ERHAI_FACE_DIR"], !env.isEmpty {
            let expanded = (env as NSString).expandingTildeInPath
            self.configDir = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            self.configDir = home.appendingPathComponent(".config/erhai-face", isDirectory: true)
        }
    }

    func ensureConfigDir() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configDir.path) {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true, attributes: [
                .posixPermissions: NSNumber(value: Int16(0o700))
            ])
        }
    }

    func loadConfig() -> AppConfig {
        guard let data = try? Data(contentsOf: configFile),
              let cfg = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return .default
        }
        return cfg
    }

    func saveConfig(_ config: AppConfig) throws {
        try ensureConfigDir()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(config)
        try writeSecure(data, to: configFile)
    }

    func loadStore() -> TemplateStore {
        guard let data = try? Data(contentsOf: templatesFile),
              let store = try? JSONDecoder().decode(TemplateStore.self, from: data) else {
            return TemplateStore()
        }
        return store
    }

    func saveStore(_ store: TemplateStore) throws {
        try ensureConfigDir()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(store)
        try writeSecure(data, to: templatesFile)
    }

    func isPaused() -> Bool {
        FileManager.default.fileExists(atPath: pausedFile.path)
    }

    func setPaused(_ paused: Bool) throws {
        try ensureConfigDir()
        let fm = FileManager.default
        if paused {
            let stamp = ISO8601DateFormatter().string(from: Date())
            try writeSecure(Data((stamp + "\n").utf8), to: pausedFile)
        } else if fm.fileExists(atPath: pausedFile.path) {
            try fm.removeItem(at: pausedFile)
        }
    }

    private func writeSecure(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let tmp = url.appendingPathExtension("tmp.\(UUID().uuidString.prefix(8))")
        try data.write(to: tmp, options: .atomic)
        try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: tmp.path)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: url)
        }
        try? fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
    }
}
