import Foundation
import AVFoundation
import CoreGraphics
import ImageIO

enum CameraError: Error, LocalizedError {
    case erhaiBinaryMissing
    case captureFailed(String)
    case timeout
    case noCameraAvailable
    case imageLoadFailed
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .erhaiBinaryMissing:
            return "未找到 /opt/erhai/bin/erhai-camera"
        case .captureFailed(let msg):
            return "抓帧失败: \(msg)"
        case .timeout:
            return "摄像头抓帧超时"
        case .noCameraAvailable:
            return "未检测到可用前置摄像头"
        case .imageLoadFailed:
            return "无法解析摄像头图像"
        case .permissionDenied:
            return "摄像头权限被拒绝，请在「系统设置 → 隐私与安全性 → 摄像头」中授权"
        }
    }
}

enum CameraBackend: String {
    case erhai
    case avf
}

final class CameraCapture {
    static let erhaiBinaryPath = "/opt/erhai/bin/erhai-camera"

    static func resolveBackend(preferred: String) -> CameraBackend {
        switch preferred.lowercased() {
        case "erhai":
            return .erhai
        case "avf", "avfoundation":
            return .avf
        default:
            if FileManager.default.isExecutableFile(atPath: erhaiBinaryPath) {
                return .erhai
            }
            return .avf
        }
    }

    static func listDevices() -> [String] {
        var lines: [String] = []
        if FileManager.default.isExecutableFile(atPath: erhaiBinaryPath) {
            lines.append("erhai-camera: 可用 (\(erhaiBinaryPath))")
        } else {
            lines.append("erhai-camera: 未找到")
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        if session.devices.isEmpty {
            lines.append("AVFoundation: 未枚举到视频设备")
        } else {
            for dev in session.devices {
                let pos: String
                switch dev.position {
                case .front: pos = "front"
                case .back: pos = "back"
                default: pos = "unspecified"
                }
                lines.append("AVFoundation: \(dev.localizedName) [id=\(dev.uniqueID), position=\(pos)]")
            }
        }
        return lines
    }

    static func captureFrame(backend: CameraBackend, warmupFrames: Int, timeout: Double) throws -> (CGImage, Int) {
        switch backend {
        case .erhai:
            return try captureViaErhai(warmupFrames: max(1, min(15, warmupFrames)), timeout: timeout)
        case .avf:
            return try captureViaAVFoundation(timeout: timeout)
        }
    }

    private static func captureViaErhai(warmupFrames: Int, timeout: Double) throws -> (CGImage, Int) {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: erhaiBinaryPath) else {
            throw CameraError.erhaiBinaryMissing
        }

        let tmpDir = fm.temporaryDirectory.appendingPathComponent("erhai-face-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [
            .posixPermissions: NSNumber(value: Int16(0o700))
        ])
        defer {
            try? fm.removeItem(at: tmpDir)
        }

        let outURL = tmpDir.appendingPathComponent("frame.png")
        let t0 = Date()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: erhaiBinaryPath)
        proc.arguments = ["--front", outURL.path, "--frames", "\(warmupFrames)"]

        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        do {
            try proc.run()
        } catch {
            throw CameraError.captureFailed(error.localizedDescription)
        }

        let waitResult = doneSem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            proc.terminate()
            throw CameraError.timeout
        }

        guard proc.terminationStatus == 0 else {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw CameraError.captureFailed(errStr.isEmpty ? "exit \(proc.terminationStatus)" : errStr)
        }

        guard let pngData = try? Data(contentsOf: outURL),
              let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(
                source,
                0,
                [kCGImageSourceShouldCacheImmediately as String: true] as CFDictionary
              ) else {
            throw CameraError.imageLoadFailed
        }

        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        return (image, ms)
    }

    private static func captureViaAVFoundation(timeout: Double) throws -> (CGImage, Int) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .denied || status == .restricted {
            throw CameraError.permissionDenied
        }
        if status == .notDetermined {
            let sem = DispatchSemaphore(value: 0)
            var granted = false
            AVCaptureDevice.requestAccess(for: .video) { ok in
                granted = ok
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 15)
            if !granted {
                throw CameraError.permissionDenied
            }
        }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        let device = discovery.devices.first(where: { $0.localizedName.localizedCaseInsensitiveContains("front") || $0.position == .front })
            ?? discovery.devices.first

        guard let cam = device else {
            throw CameraError.noCameraAvailable
        }

        let t0 = Date()
        let session = AVCaptureSession()
        session.beginConfiguration()
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        let input = try AVCaptureDeviceInput(device: cam)
        guard session.canAddInput(input) else {
            throw CameraError.captureFailed("无法添加摄像头输入")
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]

        let delegate = SingleFrameDelegate(skipFrames: 4)
        let queue = DispatchQueue(label: "com.erhai.face.avf")
        output.setSampleBufferDelegate(delegate, queue: queue)

        guard session.canAddOutput(output) else {
            throw CameraError.captureFailed("无法添加视频输出")
        }
        session.addOutput(output)
        session.commitConfiguration()

        session.startRunning()
        defer { session.stopRunning() }

        let result = delegate.semaphore.wait(timeout: .now() + timeout)
        if result == .timedOut {
            throw CameraError.timeout
        }
        guard let image = delegate.capturedImage else {
            throw CameraError.imageLoadFailed
        }
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        return (image, ms)
    }
}

private final class SingleFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let semaphore = DispatchSemaphore(value: 0)
    private let skipFrames: Int
    private var seen = 0
    private var finished = false
    var capturedImage: CGImage?

    init(skipFrames: Int) {
        self.skipFrames = skipFrames
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !finished else { return }
        seen += 1
        if seen <= skipFrames { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: bitmapInfo
        ), let img = ctx.makeImage() else {
            return
        }

        // Copy image buffer before unlocking pixel buffer
        if let copyCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) {
            copyCtx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
            capturedImage = copyCtx.makeImage()
        } else {
            capturedImage = img
        }
        finished = true
        semaphore.signal()
    }
}

/// Pre-built AVFoundation stream that stays stopped while idle (camera OFF, zero drain),
/// starts rapidly on wake/sudo, delivers native zero-copy 420v CVPixelBuffers in RAM
/// (no subprocess, no PNG, no BGRA conversion, no full-frame copy), retries ~33ms apart,
/// and tears down `stopRunning()` asynchronously so unlock/sudo returns ~357ms sooner.
final class WarmAVFCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "com.erhai.face.warmavf", qos: .userInteractive)
    private let sessionQueue = DispatchQueue(label: "com.erhai.face.avf-session", qos: .userInteractive)
    private let streamGate = DispatchSemaphore(value: 1)
    private let stateLock = NSLock()
    private var session: AVCaptureSession?
    private var pixelBufferHandler: ((CVPixelBuffer, Int) -> Bool)?
    private var streamStart = Date()
    private var frameIndex = 0
    private var maxFramesLimit = 10
    private var doneSem: DispatchSemaphore?
    private var prepared = false
    private var stopGeneration: UInt64 = 0

    var isAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    static var authorizationStatusString: String {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "authorized"
        case .notDetermined: return "notDetermined"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }

    func requestCameraAccessIfNeeded(completion: @escaping (Bool, String) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            let ready = prepareIfAuthorized()
            completion(ready, "authorized")
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                let ready = granted ? (self?.prepareIfAuthorized() ?? false) : false
                completion(ready, Self.authorizationStatusString)
            }
        case .denied:
            completion(false, "denied")
        case .restricted:
            completion(false, "restricted")
        @unknown default:
            completion(false, "unknown")
        }
    }

    func prepareIfAuthorized() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if prepared && session != nil { return true }
        guard isAuthorized else { return false }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        guard let cam = discovery.devices.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains("front") || $0.position == .front
        }) ?? discovery.devices.first else {
            return false
        }

        let s = AVCaptureSession()
        s.beginConfiguration()
        guard let input = try? AVCaptureDeviceInput(device: cam), s.canAddInput(input) else {
            s.commitConfiguration()
            return false
        }
        s.addInput(input)

        let out = AVCaptureVideoDataOutput()
        out.alwaysDiscardsLateVideoFrames = true
        // Native YCbCr 420v matches the camera sensor format (zero AVF BGRA conversion).
        out.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        out.setSampleBufferDelegate(self, queue: queue)
        guard s.canAddOutput(out) else {
            s.commitConfiguration()
            return false
        }
        s.addOutput(out)
        s.commitConfiguration()
        session = s
        prepared = true
        return true
    }

    /// Streams raw zero-copy CVPixelBuffers until `handler` returns `true`, `maxFrames` is reached, or `timeout` elapses.
    /// Serialized by `streamGate` so concurrent callers cannot clobber `doneSem` / `pixelBufferHandler`.
    /// Returns immediately on completion while `stopRunning()` runs asynchronously on `sessionQueue` (~357ms saved).
    func runPixelBufferStream(maxFrames: Int, timeout: Double, handler: @escaping (CVPixelBuffer, Int) -> Bool) -> Bool {
        guard prepareIfAuthorized() else { return false }
        let gateStart = Date()
        guard streamGate.wait(timeout: .now() + max(0.2, timeout)) == .success else {
            return false
        }
        defer { streamGate.signal() }

        let remainingTimeout = max(0.2, timeout - Date().timeIntervalSince(gateStart))
        stateLock.lock()
        guard let s = session else {
            stateLock.unlock()
            return false
        }
        let sem = DispatchSemaphore(value: 0)
        doneSem = sem
        pixelBufferHandler = handler
        frameIndex = 0
        maxFramesLimit = max(1, maxFrames)
        streamStart = Date()
        stopGeneration &+= 1
        let startGen = stopGeneration
        stateLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let stillWanted = (self.stopGeneration == startGen) && (self.pixelBufferHandler != nil)
            self.stateLock.unlock()
            if stillWanted && !s.isRunning {
                s.startRunning()
            }
        }

        _ = sem.wait(timeout: .now() + remainingTimeout)

        stateLock.lock()
        let gotAny = frameIndex > 0
        pixelBufferHandler = nil
        doneSem = nil
        stopGeneration &+= 1
        let stopGen = stopGeneration
        stateLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let shouldStop = (self.stopGeneration == stopGen) && (self.pixelBufferHandler == nil)
            self.stateLock.unlock()
            if shouldStop && s.isRunning {
                s.stopRunning()
            }
        }

        return gotAny
    }

    private func finishStream() {
        stateLock.lock()
        let sem = doneSem
        pixelBufferHandler = nil
        doneSem = nil
        stateLock.unlock()
        sem?.signal()
    }

    /// Immediately abort any in-flight capture stream and stop the camera asynchronously.
    /// Called on system sleep / display power-off / screen lock so standby power stays minimal.
    func cancel() {
        stateLock.lock()
        let sem = doneSem
        let s = session
        pixelBufferHandler = nil
        doneSem = nil
        stopGeneration &+= 1
        let stopGen = stopGeneration
        stateLock.unlock()

        sem?.signal()
        guard let s = s else { return }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let shouldStop = (self.stopGeneration == stopGen) && (self.pixelBufferHandler == nil)
            self.stateLock.unlock()
            if shouldStop && s.isRunning {
                s.stopRunning()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        stateLock.lock()
        guard let handler = pixelBufferHandler else {
            stateLock.unlock()
            return
        }
        frameIndex += 1
        let idx = frameIndex
        let limit = maxFramesLimit
        let elapsedMs = Int(Date().timeIntervalSince(streamStart) * 1000)
        stateLock.unlock()

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let matched = handler(pixelBuffer, elapsedMs)
        if matched || idx >= limit {
            finishStream()
        }
    }
}
