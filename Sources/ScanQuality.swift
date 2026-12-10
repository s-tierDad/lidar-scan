import Foundation

enum ScanQuality: String, CaseIterable, Identifiable {
    case standard = "Standard"
    case high = "High"
    case ultra = "Ultra"
    case pro = "Pro"

    var id: String { rawValue }

    /// Pro = capture a photogrammetry-grade dataset for the PC pipeline; the phone skips its own colour bake.
    var buildsOnPhone: Bool { self != .pro }

    /// How many times every triangle is split 1→4 so photo colour has finer resolution than ARKit's coarse mesh.
    var maxSubdivisionLevel: Int {
        switch self { case .standard: return 0; case .high: return 1; case .ultra: return 2; case .pro: return 0 }
    }
    /// Hard cap on triangles after refinement (memory/GPU safety).
    var triangleBudget: Int {
        let base: Int
        switch self { case .standard: base = 1_500_000; case .high: base = 3_000_000; case .ultra: base = 6_000_000; case .pro: base = 1_500_000 }
        return Int(Double(base) * DeviceProfile.memoryScale)
    }
    var jpegQuality: Double {
        switch self { case .standard: return 0.80; case .high: return 0.85; case .ultra: return 0.90; case .pro: return 0.92 }
    }
    var maxKeyframes: Int {
        let base: Int
        switch self { case .standard: base = 100; case .high: base = 140; case .ultra: base = 140; case .pro: base = 300 }
        return min(450, Int(Double(base) * DeviceProfile.memoryScale))
    }
    var wants4K: Bool { self == .ultra || self == .pro }

    /// A new photo is taken after the phone moved this far (metres) ...
    var keyframeMinMove: Float { self == .pro ? 0.08 : 0.15 }
    /// ... or turned this much (radians).
    var keyframeMinTurn: Float { self == .pro ? 0.12 : 0.17 }

    var blurb: String {
        switch self {
        case .standard: return "Fast. Coarser color detail."
        case .high:     return "Sharper color detail. Recommended on-phone."
        case .ultra:    return "4K photos + densest mesh on the phone. Slower, warms the phone."
        case .pro:      return "Best quality: 4K photo + depth dataset for the PC pipeline (real texture, clean mesh). Up to ~1 GB."
        }
    }

    /// Number of 1→4 splits that fits the triangle budget.
    func refinementLevel(forTriangles tris: Int) -> Int {
        var level = 0
        var t = tris
        while level < maxSubdivisionLevel && t * 4 <= triangleBudget {
            t *= 4
            level += 1
        }
        return level
    }
}
