import Foundation
import simd

/// Tracks which sides of the subject have been photographed:
/// 24 directions around it × 3 heights (low / level / high).
/// This is what stops holes: the ring shows grey where nothing has been shot yet.
struct CoverageMap {
    static let sectors = 24
    enum Band: Int, CaseIterable { case low = 0, level = 1, high = 2 }

    private(set) var counts = Array(repeating: Array(repeating: 0, count: CoverageMap.sectors), count: 3)
    private(set) var center: SIMD3<Float>?
    let mode: CaptureMode

    init(mode: CaptureMode) { self.mode = mode }

    mutating func setCenter(_ c: SIMD3<Float>) {
        center = c
        counts = Array(repeating: Array(repeating: 0, count: CoverageMap.sectors), count: 3)
    }

    /// Where the camera sits relative to the subject. nil if no center yet.
    func locate(camera p: SIMD3<Float>) -> (sector: Int, band: Band, distance: Float, azimuth: Float)? {
        guard let c = center else { return nil }
        let v = p - c
        let horiz = sqrt(v.x * v.x + v.z * v.z)
        guard horiz.isFinite, horiz > 0.03 else { return nil }
        let az = atan2(v.x, v.z)                             // -pi..pi around the vertical axis
        var s = Int(floor((az + .pi) / (2 * .pi) * Float(CoverageMap.sectors)))
        s = min(max(s, 0), CoverageMap.sectors - 1)
        let elevDeg = atan2(v.y, horiz) * 180 / .pi
        let band: Band = elevDeg < mode.lowBelow ? .low : (elevDeg > mode.highAbove ? .high : .level)
        return (s, band, simd_length(v), az)
    }

    /// Counts a photo only if the camera was actually looking at the subject.
    @discardableResult
    mutating func record(camera p: SIMD3<Float>, forward f: SIMD3<Float>) -> Bool {
        guard let c = center, let loc = locate(camera: p) else { return false }
        let toCenter = simd_normalize(c - p)
        guard simd_dot(simd_normalize(f), toCenter) > cos(Float(55) * .pi / 180) else { return false }
        counts[loc.band.rawValue][loc.sector] += 1
        return true
    }

    func filled(_ band: Band) -> Int {
        counts[band.rawValue].filter { $0 >= mode.photosPerSector }.count
    }

    /// 0…1. The level ring matters most; high and low passes finish the job.
    var score: Double {
        let n = Double(CoverageMap.sectors)
        let level = Double(filled(.level)) / n
        let high = Double(filled(.high)) / n
        let low = Double(filled(.low)) / n
        return min(1, 0.6 * level + 0.25 * high + 0.15 * low)
    }

    /// Fill targets per pass: level and high need (almost) the full ring, low only part of it.
    func target(for band: Band) -> Int {
        let needLow = mode == .equipment ? 0.6 : 0.4
        return band == .low ? Int(Double(CoverageMap.sectors) * needLow) : CoverageMap.sectors - 2
    }

    /// The pass to work on now: level first, then high, then low. nil when all are done.
    var currentPass: Band? {
        for band in [Band.level, .high, .low] where filled(band) < target(for: band) { return band }
        return nil
    }

    /// Elevation window (degrees) of a pass, for the height gauge.
    func elevationRange(_ band: Band) -> ClosedRange<Float> {
        switch band {
        case .low: return -60...mode.lowBelow
        case .level: return mode.lowBelow...mode.highAbove
        case .high: return mode.highAbove...80
        }
    }

    /// Camera elevation above the subject center, degrees.
    func elevation(camera p: SIMD3<Float>) -> Float? {
        guard let c = center else { return nil }
        let v = p - c
        let horiz = sqrt(v.x * v.x + v.z * v.z)
        guard horiz > 0.03 else { return nil }
        return atan2(v.y, horiz) * 180 / .pi
    }

    /// One plain instruction for the person holding the phone.
    func guidance(camera p: SIMD3<Float>?) -> String {
        guard center != nil else { return "Tap the object to start (or aim at it and press Set Center)." }
        for band in [Band.level, .high, .low] {
            if filled(band) >= target(for: band) { continue }
            let passName: String
            switch band {
            case .level: passName = mode.passNames.level
            case .high: passName = mode.passNames.high
            case .low: passName = mode.passNames.low
            }
            guard let p = p, let here = locate(camera: p) else { return "Next pass: \(passName)." }
            if here.band != band { return "Next pass: \(passName)." }
            // Find the nearest unfinished sector in this band and say which way to walk.
            var best: (steps: Int, dir: Int)?
            for d in 0..<(CoverageMap.sectors / 2 + 1) {
                for dir in [1, -1] {
                    let s = (here.sector + dir * d + CoverageMap.sectors) % CoverageMap.sectors
                    if counts[band.rawValue][s] < mode.photosPerSector { best = (d, dir); break }
                }
                if best != nil { break }
            }
            guard let b = best else { continue }
            if b.steps == 0 { return "Hold here a moment — filling this side (\(passName))." }
            // Facing the subject, stepping to your right increases the azimuth.
            return b.dir > 0 ? "Walk slowly to your RIGHT around it (\(passName))." : "Walk slowly to your LEFT around it (\(passName))."
        }
        return "Coverage done ✓  Add close-ups of small details, then tap Done."
    }
}
