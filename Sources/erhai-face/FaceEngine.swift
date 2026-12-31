import Foundation
import Vision
import CoreML
import CoreGraphics
import CoreImage
import CoreVideo
import Accelerate

struct ExtractedFace {
    let embedding: [Float]
    let revision: Int
    let model: String
    let faceWidthRatio: Double
    let meanBrightness: Double
    let hasEyes: Bool
    let livenessScore: Float?
    let captureQuality: Float?
    let yawDegrees: Double?
    let rollDegrees: Double?
}

enum FaceExtractionResult {
    case success(ExtractedFace)
    case noFace
    case tooSmall(Double)
    case tooDark(Double)
    case eyesMissing
    case spoofDetected(Double)
    case failed(String)
}

struct MatchResult {
    let matched: Bool
    let bestTemplate: FaceTemplate?
    let bestDistance: Double
    let bestCosine: Double
    let threshold: Double
    let minCosine: Double
}

struct OnnxModelSpec {
    let yunetPath: String
    let recognizerPath: String
    let fasPath: String?
    let normMode: Int32
    let modelName: String
    let revision: Int
}

final class FaceEngine {
    static let outputSize = 224
    static let modelName = "vision-featureprint"
    static let onnxModelName = "mbf-w600k"
    static let onnxRevision = 100
    static let sfaceModelName = "sface-2021dec"
    static let sfaceRevision = 200
    // Software CoreImage context crops 224x224 from 420v CVPixelBuffer in ~2ms without touching Metal on lock screen.
    private static let cpuCIContext = CIContext(options: [.useSoftwareRenderer: true])
    private static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    // Cached ONNX Runtime engine (YuNet 640x640 + MobileFaceNet/SFace 112x112 + optional MiniFASNetV2 128x128)
    private static let onnxLock = NSLock()
    private static var onnxEngine: OpaquePointer?
    private static var onnxLoadedKey: String = ""
    private static var onnxLoadedModelName: String = onnxModelName
    private static var onnxLoadedRevision: Int = onnxRevision

    private static func candidateModelDirs() -> [String] {
        let fm = FileManager.default
        let exeDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent()
        return [
            "/usr/local/share/erhai-face/models",
            exeDir.appendingPathComponent("../Models").path,
            fm.currentDirectoryPath + "/Models",
            NSHomeDirectory() + "/.config/erhai-face/models"
        ]
    }

    static func findOnnxModelSpec(engine: String = "onnx") -> OnnxModelSpec? {
        guard engine == "onnx" || engine == "sface" else { return nil }
        let fm = FileManager.default
        let recFilename = (engine == "sface") ? "sface.onnx" : "w600k_mbf.onnx"
        let normMode: Int32 = (engine == "sface") ? Int32(ERHAI_NORM_RAW255) : Int32(ERHAI_NORM_ARCFACE)
        let modelId = (engine == "sface") ? sfaceModelName : onnxModelName
        let rev = (engine == "sface") ? sfaceRevision : onnxRevision

        for dir in candidateModelDirs() {
            let yn = (dir as NSString).appendingPathComponent("yunet.onnx")
            let rec = (dir as NSString).appendingPathComponent(recFilename)
            if fm.fileExists(atPath: yn) && fm.fileExists(atPath: rec) {
                let fasCandidate = (dir as NSString).appendingPathComponent("minifasnet_v2.onnx")
                let fas = fm.fileExists(atPath: fasCandidate) ? fasCandidate : nil
                return OnnxModelSpec(
                    yunetPath: yn,
                    recognizerPath: rec,
                    fasPath: fas,
                    normMode: normMode,
                    modelName: modelId,
                    revision: rev
                )
            }
        }
        return nil
    }

    static var isOnnxAvailable: Bool {
        findOnnxModelSpec(engine: "onnx") != nil
    }

    static var isSfaceAvailable: Bool {
        findOnnxModelSpec(engine: "sface") != nil
    }

    static var isAntiSpoofAvailable: Bool {
        let fm = FileManager.default
        for dir in candidateModelDirs() {
            let p = (dir as NSString).appendingPathComponent("minifasnet_v2.onnx")
            if fm.fileExists(atPath: p) { return true }
        }
        return false
    }

    static func isOnnxEngineReady(for engine: String) -> Bool {
        findOnnxModelSpec(engine: engine) != nil
    }

    static func activeThresholds(for config: AppConfig) -> (threshold: Double, minCosine: Double) {
        if config.engine == "onnx" && isOnnxAvailable {
            return (config.onnxThreshold, config.onnxMinCosine)
        }
        if config.engine == "sface" && isSfaceAvailable {
            return (config.sfaceThreshold, config.sfaceMinCosine)
        }
        return (config.threshold, config.minCosineSimilarity)
    }

    /// Route a Vision request to CPU compute device when available to avoid Adreno GPU stalls on lock screen.
    private static func applyComputePreference(_ req: VNRequest, forceCPU: Bool) {
        guard forceCPU else { return }
        if let devices = try? req.supportedComputeStageDevices[.main],
           let cpu = devices.first(where: {
               if case .cpu = $0 { return true }
               return false
           }) {
            req.setComputeDevice(cpu, for: .main)
        }
    }

    private static func getOnnxEngine(engine: String, threads: Int) -> (OpaquePointer, String, Int)? {
        guard let spec = findOnnxModelSpec(engine: engine) else {
            return nil
        }
        let t = max(1, min(8, threads))
        let key = "\(engine)|\(t)|\(spec.recognizerPath)|\(spec.fasPath ?? "none")"

        onnxLock.lock()
        defer { onnxLock.unlock() }
        if let eng = onnxEngine, onnxLoadedKey == key {
            return (eng, onnxLoadedModelName, onnxLoadedRevision)
        }
        if let old = onnxEngine {
            erhai_ort_destroy(old)
            onnxEngine = nil
            onnxLoadedKey = ""
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let eng = erhai_ort_create(
            spec.yunetPath,
            spec.recognizerPath,
            spec.normMode,
            spec.fasPath,
            Int32(t),
            &errBuf,
            errBuf.count
        ) else {
            return nil
        }
        onnxEngine = eng
        onnxLoadedKey = key
        onnxLoadedModelName = spec.modelName
        onnxLoadedRevision = spec.revision
        return (eng, spec.modelName, spec.revision)
    }

    /// Pre-warm active recognizer so wake-time recognition avoids cold load lag.
    static func warmUp(engine: String = "onnx", forceCPU: Bool = true, onnxThreads: Int = 6) {
        if (engine == "onnx" || engine == "sface"),
           getOnnxEngine(engine: engine, threads: onnxThreads) != nil {
            return
        }
        let size = 64
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: size, height: size,
            bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let img = ctx.makeImage() else { return }
        ctx.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let l = VNDetectFaceLandmarksRequest()
        applyComputePreference(l, forceCPU: forceCPU)
        let fp = VNGenerateImageFeaturePrintRequest()
        if engine == "vision-rev1" { fp.revision = 1 }
        applyComputePreference(fp, forceCPU: forceCPU)
        try? VNImageRequestHandler(cgImage: img, options: [:]).perform([l])
        try? VNImageRequestHandler(cgImage: img, options: [:]).perform([fp])
        // Pre-warm CPU CIContext so first wake crop is instant (~2ms).
        let ci = CIImage(cgImage: img)
        _ = cpuCIContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: size, height: size), format: .RGBA8, colorSpace: rgbColorSpace)
    }

    static func extract(from pixelBuffer: CVPixelBuffer, config: AppConfig, requireQuality: Bool = false, forceCPUOverride: Bool? = nil) -> FaceExtractionResult {
        let imgW = CVPixelBufferGetWidth(pixelBuffer)
        let imgH = CVPixelBufferGetHeight(pixelBuffer)
        guard imgW > 0, imgH > 0 else {
            return .failed("图像尺寸无效")
        }
        let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if (config.engine == "onnx" || config.engine == "sface"),
           (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
           let (eng, modelId, rev) = getOnnxEngine(engine: config.engine, threads: config.onnxThreads) {
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
                return .failed("无法读取 NV12 图像平面")
            }
            let yStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0))
            let uvStride = Int32(CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1))
            let runFas: Int32 = config.antiSpoofEnabled ? 1 : 0
            let minLive = Float(config.antiSpoofThreshold)
            var res = ErhaiOrtResult()
            let rc = erhai_ort_extract_nv12(
                eng, yBase, yStride, uvBase, uvStride,
                Int32(imgW), Int32(imgH), 0.65,
                runFas, minLive, &res
            )
            return wrapOnnxResult(rc: rc, res: &res, modelId: modelId, revision: rev, config: config)
        }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        return extractCore(handler: handler, config: config, requireQuality: requireQuality, forceCPUOverride: forceCPUOverride) { face in
            cropAndAlignFace(pixelBuffer: pixelBuffer, face: face)
        }
    }

    static func extract(from image: CGImage, config: AppConfig, requireQuality: Bool = false, forceCPUOverride: Bool? = nil) -> FaceExtractionResult {
        guard image.width > 0, image.height > 0 else {
            return .failed("图像尺寸无效")
        }
        if (config.engine == "onnx" || config.engine == "sface"),
           let (eng, modelId, rev) = getOnnxEngine(engine: config.engine, threads: config.onnxThreads) {
            let w = image.width, h = image.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            guard let ctx = CGContext(
                data: &rgba, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4, space: rgbColorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return .failed("RGBA 转换失败")
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let runFas: Int32 = config.antiSpoofEnabled ? 1 : 0
            let minLive = Float(config.antiSpoofThreshold)
            var res = ErhaiOrtResult()
            let rc = rgba.withUnsafeBytes { raw in
                erhai_ort_extract_rgba(
                    eng, raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    Int32(w * 4), Int32(w), Int32(h), 0.65,
                    runFas, minLive, &res
                )
            }
            return wrapOnnxResult(rc: rc, res: &res, modelId: modelId, revision: rev, config: config)
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        return extractCore(handler: handler, config: config, requireQuality: requireQuality, forceCPUOverride: forceCPUOverride) { face in
            cropAndAlignFace(image: image, face: face)
        }
    }

    private static func wrapOnnxResult(rc: Int32, res: inout ErhaiOrtResult, modelId: String, revision: Int, config: AppConfig) -> FaceExtractionResult {
        if rc < 0 { return .failed("ONNX 推理失败") }
        if rc == 0 || res.found == 0 { return .noFace }
        let widthRatio = Double(res.w)
        if widthRatio < config.minFaceWidthRatio {
            return .tooSmall(widthRatio)
        }
        let hasEyes = (res.has_eyes != 0)
        if config.requireEyeLandmarks && !hasEyes {
            return .eyesMissing
        }
        let brightness = Double(res.brightness)
        if brightness < config.minMeanBrightness {
            return .tooDark(brightness)
        }
        let liveness: Float? = (res.spoof_checked != 0) ? res.liveness_score : nil
        if config.antiSpoofEnabled, let lv = liveness, Double(lv) < config.antiSpoofThreshold {
            return .spoofDetected(Double(lv))
        }
        let dim = Int(res.embedding_dim)
        guard dim > 0, dim <= Int(ERHAI_MAX_EMB_DIM) else {
            return .failed("ONNX 特征维度无效 (\(dim))")
        }
        let vec = withUnsafeBytes(of: &res.embedding) { raw -> [Float] in
            let buf = raw.bindMemory(to: Float.self)
            return Array(buf.prefix(dim))
        }
        return .success(ExtractedFace(
            embedding: vec,
            revision: revision,
            model: modelId,
            faceWidthRatio: widthRatio,
            meanBrightness: brightness,
            hasEyes: hasEyes,
            livenessScore: liveness,
            captureQuality: res.score,
            yawDegrees: Double(res.yaw_deg),
            rollDegrees: Double(res.roll_deg)
        ))
    }

    private static func extractCore(
        handler: VNImageRequestHandler,
        config: AppConfig,
        requireQuality: Bool,
        forceCPUOverride: Bool?,
        cropper: (VNFaceObservation) -> CGImage?
    ) -> FaceExtractionResult {
        let useCPU = forceCPUOverride ?? config.forceCPU
        let landmarksReq = VNDetectFaceLandmarksRequest()
        applyComputePreference(landmarksReq, forceCPU: useCPU)
        let qualityReq = requireQuality ? VNDetectFaceCaptureQualityRequest() : nil
        if let qReq = qualityReq {
            applyComputePreference(qReq, forceCPU: useCPU)
        }
        do {
            if let qReq = qualityReq {
                try handler.perform([landmarksReq, qReq])
            } else {
                try handler.perform([landmarksReq])
            }
        } catch {
            return .failed("Vision 人脸检测失败: \(error.localizedDescription)")
        }

        guard let faces = landmarksReq.results, !faces.isEmpty else {
            return .noFace
        }

        // Pick largest face
        let face = faces.max(by: {
            ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
        })!

        let bbox = face.boundingBox
        let widthRatio = Double(bbox.width)
        if widthRatio < config.minFaceWidthRatio {
            return .tooSmall(widthRatio)
        }

        let hasEyes = (face.landmarks?.leftEye != nil) && (face.landmarks?.rightEye != nil)
        if config.requireEyeLandmarks && !hasEyes {
            return .eyesMissing
        }

        // Match capture quality score if requested
        var quality: Float? = nil
        if let qFaces = qualityReq?.results, !qFaces.isEmpty {
            quality = qFaces.max(by: {
                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
            })?.faceCaptureQuality
        }

        if requireQuality, let q = quality, q < 0.20 {
            return .failed(String(format: "人脸画面质量偏低 (%.2f)，请调整光线或正对镜头", q))
        }

        guard let aligned = cropper(face) else {
            return .failed("人脸裁剪对齐失败")
        }

        let brightness = meanBrightness(of: aligned)
        if brightness < config.minMeanBrightness {
            return .tooDark(brightness)
        }

        let fpReq = VNGenerateImageFeaturePrintRequest()
        if config.engine == "vision-rev1" {
            fpReq.revision = 1
        } else if config.engine == "vision-rev2" {
            fpReq.revision = 2
        }
        applyComputePreference(fpReq, forceCPU: useCPU)
        let fpHandler = VNImageRequestHandler(cgImage: aligned, options: [:])
        do {
            try fpHandler.perform([fpReq])
        } catch {
            return .failed("Vision 特征提取失败: \(error.localizedDescription)")
        }

        guard let obs = fpReq.results?.first as? VNFeaturePrintObservation else {
            return .failed("未返回特征向量")
        }

        let floatCount = obs.elementCount
        guard obs.elementType == .float, obs.data.count == floatCount * MemoryLayout<Float>.size else {
            return .failed("不支持的特征向量格式 (type=\(obs.elementType.rawValue), bytes=\(obs.data.count))")
        }

        var vec = obs.data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        l2Normalize(&vec)

        let yawDeg = face.yaw.map { $0.doubleValue * 180.0 / .pi }
        let rollDeg = face.roll.map { $0.doubleValue * 180.0 / .pi }

        return .success(ExtractedFace(
            embedding: vec,
            revision: fpReq.revision,
            model: modelName,
            faceWidthRatio: widthRatio,
            meanBrightness: brightness,
            hasEyes: hasEyes,
            livenessScore: nil,
            captureQuality: quality,
            yawDegrees: yawDeg,
            rollDegrees: rollDeg
        ))
    }

    static func match(embedding: [Float], revision: Int, model: String = modelName, against templates: [FaceTemplate], config: AppConfig) -> MatchResult {
        let effThreshold: Double
        let effMinCosine: Double
        if model == onnxModelName {
            effThreshold = config.onnxThreshold
            effMinCosine = config.onnxMinCosine
        } else if model == sfaceModelName {
            effThreshold = config.sfaceThreshold
            effMinCosine = config.sfaceMinCosine
        } else {
            effThreshold = config.threshold
            effMinCosine = config.minCosineSimilarity
        }

        var bestTpl: FaceTemplate? = nil
        var bestDist = Double.infinity
        var bestCos = -1.0

        for tpl in templates {
            guard tpl.model == model,
                  tpl.revision == revision,
                  tpl.embeddingDim == embedding.count,
                  var tvec = tpl.floatVector() else {
                continue
            }
            l2Normalize(&tvec)
            let dist = euclideanDistance(embedding, tvec)
            let cos = cosineSimilarity(embedding, tvec)
            if cos > bestCos {
                bestDist = dist
                bestCos = cos
                bestTpl = tpl
            }
        }

        let matched = (bestTpl != nil) && (bestDist <= effThreshold) && (bestCos >= effMinCosine)
        return MatchResult(
            matched: matched,
            bestTemplate: bestTpl,
            bestDistance: bestDist,
            bestCosine: bestCos,
            threshold: effThreshold,
            minCosine: effMinCosine
        )
    }

    static func l2Normalize(_ v: inout [Float]) {
        var sumSq: Float = 0
        vDSP_svesq(v, 1, &sumSq, vDSP_Length(v.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-6 else { return }
        var scale = 1.0 / norm
        vDSP_vsmul(v, 1, &scale, &v, 1, vDSP_Length(v.count))
    }

    static func euclideanDistance(_ a: [Float], _ b: [Float]) -> Double {
        var distSq: Float = 0
        vDSP_distancesq(a, 1, b, 1, &distSq, vDSP_Length(a.count))
        return sqrt(Double(distSq))
    }

    static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        return Double(dot)
    }

    private static func alignmentParameters(width w: CGFloat, height h: CGFloat, face: VNFaceObservation) -> (centerX: CGFloat, centerY: CGFloat, side: CGFloat, angle: CGFloat) {
        let bbox = face.boundingBox
        let rect = CGRect(
            x: bbox.origin.x * w,
            y: bbox.origin.y * h,
            width: bbox.size.width * w,
            height: bbox.size.height * h
        )
        let centerX = rect.midX
        let centerY = rect.midY
        let side = max(rect.width, rect.height) * 1.25

        var angle: CGFloat = 0
        if let leftPts = face.landmarks?.leftEye?.normalizedPoints, !leftPts.isEmpty,
           let rightPts = face.landmarks?.rightEye?.normalizedPoints, !rightPts.isEmpty {
            let lAvg = averagePoint(leftPts)
            let rAvg = averagePoint(rightPts)
            let lx = rect.origin.x + lAvg.x * rect.width
            let ly = rect.origin.y + lAvg.y * rect.height
            let rx = rect.origin.x + rAvg.x * rect.width
            let ry = rect.origin.y + rAvg.y * rect.height
            angle = atan2(ry - ly, rx - lx)
            // Guard against upside-down angle spikes
            if abs(angle) > 0.75 {
                angle = 0
            }
        }
        return (centerX, centerY, side, angle)
    }

    private static func cropAndAlignFace(pixelBuffer: CVPixelBuffer, face: VNFaceObservation) -> CGImage? {
        let w = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let h = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let p = alignmentParameters(width: w, height: h, face: face)
        let size = outputSize
        let scale = CGFloat(size) / max(1, p.side)

        var t = CGAffineTransform.identity
        t = t.translatedBy(x: CGFloat(size) / 2.0, y: CGFloat(size) / 2.0)
        t = t.scaledBy(x: scale, y: scale)
        t = t.rotated(by: -p.angle)
        t = t.translatedBy(x: -p.centerX, y: -p.centerY)

        let outRect = CGRect(x: 0, y: 0, width: size, height: size)
        let transformed = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: t).cropped(to: outRect)
        let bg = CIImage(color: .black).cropped(to: outRect)
        let composited = transformed.composited(over: bg)
        return cpuCIContext.createCGImage(composited, from: outRect, format: .RGBA8, colorSpace: rgbColorSpace)
    }

    /// Crop square region around face with consistent padding, aligned horizontally by eye centers when available.
    private static func cropAndAlignFace(image: CGImage, face: VNFaceObservation) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let p = alignmentParameters(width: w, height: h, face: face)

        let size = outputSize
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: rgbColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.interpolationQuality = .medium

        let scale = CGFloat(size) / max(1, p.side)
        ctx.translateBy(x: CGFloat(size) / 2.0, y: CGFloat(size) / 2.0)
        ctx.scaleBy(x: scale, y: scale)
        ctx.rotate(by: -p.angle)
        ctx.translateBy(x: -p.centerX, y: -p.centerY)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        return ctx.makeImage()
    }

    private static func averagePoint(_ pts: [CGPoint]) -> CGPoint {
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for p in pts {
            sx += p.x
            sy += p.y
        }
        return CGPoint(x: sx / CGFloat(pts.count), y: sy / CGFloat(pts.count))
    }

    private static func meanBrightness(of image: CGImage) -> Double {
        let w = 32
        let h = 32
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0.5
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0
        let count = w * h
        for i in 0..<count {
            let r = Double(buf[i * 4])
            let g = Double(buf[i * 4 + 1])
            let b = Double(buf[i * 4 + 2])
            sum += (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
        }
        return sum / Double(count)
    }
}
