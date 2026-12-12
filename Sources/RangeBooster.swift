import Foundation
import ARKit
import CoreML
import CoreImage
import Metal

/// RANGE+: extends depth past the LiDAR's ~5 m with Apple's on-device Depth Anything V2 model.
/// The model only knows *relative* depth, so every run it is calibrated to metres against the LiDAR
/// wherever both see the same surface (confident LiDAR pixels 0.3–4.5 m), choosing whichever fits better:
///   1/d = a·r + b   (model output is disparity-like)   or   d = a·r + b   (depth-like)
/// Beyond the LiDAR the calibrated model fills in. Accuracy falls with distance; the UI marks it "AI".
final class RangeBooster {
    private(set) var available = false
    private var model: MLModel?
    private var inputName = ""
    private var constraint: MLImageConstraint?
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private let queue = DispatchQueue(label: "range.booster", qos: .userInitiated)
    private var busy = false
    private(set) var texture: MTLTexture?
    private(set) var size = SIMD2<Float>(1, 1)
    private(set) var fitInfo = ""
    private(set) var centreMetres: Float?
    private let device: MTLDevice

    init(device: MTLDevice) {
        self.device = device
        queue.async { self.load() }
    }

    private func load() {
        guard let url = Bundle.main.url(forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc", subdirectory: "Models")
                ?? Bundle.main.url(forResource: "DepthAnythingV2SmallF16", withExtension: "mlmodelc") else { return }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let m = try? MLModel(contentsOf: url, configuration: cfg),
              let input = m.modelDescription.inputDescriptionsByName.first(where: { $0.value.type == .image }),
              let c = input.value.imageConstraint else { return }
        model = m
        inputName = input.key
        constraint = c
        available = true
    }

    /// Runs the model on this frame if the previous run has finished. Cheap to call every frame.
    func submit(_ frame: ARFrame) {
        guard available, !busy, let depth = (frame.smoothedSceneDepth ?? frame.sceneDepth) else { return }
        busy = true
        let image = frame.capturedImage
        let dm = depth.depthMap, cm = depth.confidenceMap
        queue.async {
            defer { self.busy = false }
            guard let model = self.model, let c = self.constraint else { return }
            // shrink the camera frame to the model's input with CoreImage, then let CoreML convert it
            let src = CIImage(cvPixelBuffer: image)
            let s = CGFloat(c.pixelsWide) / src.extent.width
            let small = src.transformed(by: CGAffineTransform(scaleX: s, y: CGFloat(c.pixelsHigh) / src.extent.height))
            guard let cg = self.ci.createCGImage(small, from: CGRect(x: 0, y: 0, width: c.pixelsWide, height: c.pixelsHigh)),
                  let fv = try? MLFeatureValue(cgImage: cg, constraint: c, options: nil),
                  let input = try? MLDictionaryFeatureProvider(dictionary: [self.inputName: fv]),
                  let out = try? model.prediction(from: input),
                  let name = out.featureNames.first, let v = out.featureValue(for: name),
                  let res = Self.floats(v) else { return }
            self.calibrate(rel: res.0, w: res.1, h: res.2, depth: dm, conf: cm)
        }
    }

    /// Model output as a flat Float array, whatever form CoreML hands back.
    private static func floats(_ v: MLFeatureValue) -> ([Float], Int, Int)? {
        if let pb = v.imageBufferValue {
            CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
            guard let b = CVPixelBufferGetBaseAddress(pb) else { return nil }
            var out = [Float](repeating: 0, count: w * h)
            switch CVPixelBufferGetPixelFormatType(pb) {
            case kCVPixelFormatType_OneComponent16Half:
                for y in 0..<h { let p = (b + y * row).assumingMemoryBound(to: Float16.self); for x in 0..<w { out[y * w + x] = Float(p[x]) } }
            case kCVPixelFormatType_OneComponent32Float, kCVPixelFormatType_DepthFloat32:
                for y in 0..<h { let p = (b + y * row).assumingMemoryBound(to: Float32.self); for x in 0..<w { out[y * w + x] = p[x] } }
            case kCVPixelFormatType_OneComponent8:
                for y in 0..<h { let p = (b + y * row).assumingMemoryBound(to: UInt8.self); for x in 0..<w { out[y * w + x] = Float(p[x]) / 255 } }
            case kCVPixelFormatType_OneComponent16:
                for y in 0..<h { let p = (b + y * row).assumingMemoryBound(to: UInt16.self); for x in 0..<w { out[y * w + x] = Float(p[x]) / 65535 } }
            default:
                return nil
            }
            return (out, w, h)
        }
        if let a = v.multiArrayValue, a.shape.count >= 2 {
            let h = a.shape[a.shape.count - 2].intValue, w = a.shape[a.shape.count - 1].intValue
            var out = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { out[i] = a[i].floatValue }
            return (out, w, h)
        }
        return nil
    }

    private func calibrate(rel: [Float], w: Int, h: Int, depth: CVPixelBuffer, conf: CVPixelBuffer?) {
        CVPixelBufferLockBaseAddress(depth, .readOnly); defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        if let c = conf { CVPixelBufferLockBaseAddress(c, .readOnly) }
        defer { if let c = conf { CVPixelBufferUnlockBaseAddress(c, .readOnly) } }
        guard let db = CVPixelBufferGetBaseAddress(depth) else { return }
        let dw = CVPixelBufferGetWidth(depth), dh = CVPixelBufferGetHeight(depth), drow = CVPixelBufferGetBytesPerRow(depth)
        let cb = conf.flatMap { CVPixelBufferGetBaseAddress($0) }, crow = conf.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        // pairs (model value r, LiDAR metres d) on a grid; both maps cover the same full camera view
        var rs: [Float] = [], ds: [Float] = []
        for gy in 0..<24 {
            for gx in 0..<32 {
                let u = (Float(gx) + 0.5) / 32, v = (Float(gy) + 0.5) / 24
                let x = Int(u * Float(dw)), y = Int(v * Float(dh))
                if let cb = cb, (cb + y * crow).assumingMemoryBound(to: UInt8.self)[x] < 2 { continue }
                let d = (db + y * drow).assumingMemoryBound(to: Float32.self)[x]
                guard d > 0.3, d < 4.5 else { continue }
                let r = rel[min(h - 1, Int(v * Float(h))) * w + min(w - 1, Int(u * Float(w)))]
                guard r.isFinite else { continue }
                rs.append(r); ds.append(d)
            }
        }
        guard rs.count >= 40 else { fitInfo = "calibrating…"; return }
        // fit both relations by least squares, keep the one with the smaller relative error
        func fit(_ ys: [Float]) -> (Float, Float) {
            let n = Float(rs.count)
            let mx = rs.reduce(0, +) / n, my = ys.reduce(0, +) / n
            var sxy: Float = 0, sxx: Float = 0
            for i in rs.indices { sxy += (rs[i] - mx) * (ys[i] - my); sxx += (rs[i] - mx) * (rs[i] - mx) }
            let a = sxx > 1e-9 ? sxy / sxx : 0
            return (a, my - a * mx)
        }
        let (a1, b1) = fit(ds.map { 1 / $0 })
        let (a2, b2) = fit(ds)
        func err(_ f: (Float) -> Float) -> Float {
            var e: Float = 0
            for i in rs.indices { let m = f(rs[i]); e += m.isFinite && m > 0 ? abs(m - ds[i]) / ds[i] : 1 }
            return e / Float(rs.count)
        }
        let inv: (Float) -> Float = { r in let q = a1 * r + b1; return q > 0.02 ? 1 / q : 60 }
        let lin: (Float) -> Float = { r in a2 * r + b2 }
        let e1 = err(inv), e2 = err(lin)
        let f = e1 <= e2 ? inv : lin
        let e = min(e1, e2)
        guard e < 0.25 else { fitInfo = "AI fit poor (\(Int(e * 100))%)"; return }   // don't show nonsense

        var metres = [Float](repeating: 0, count: w * h)
        for i in metres.indices { metres[i] = min(max(f(rel[i]), 0.2), 60) }
        centreMetres = metres[(h / 2) * w + w / 2]
        fitInfo = String(format: "AI fit ±%.0f%%", e * 100)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead
        let tex = (texture?.width == w && texture?.height == h) ? texture : device.makeTexture(descriptor: desc)
        metres.withUnsafeBytes { raw in
            tex?.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: w * 4)
        }
        texture = tex
        size = SIMD2(Float(w), Float(h))
    }
}
