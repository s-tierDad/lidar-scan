import Foundation

struct CaptureDirections {
    private var firstAngle: Double?
    private(set) var level = Set<Int>()
    private(set) var upper = Set<Int>()
    mutating func observe(x: Double, y: Double, z: Double) {
        let radius = hypot(x, z)
        guard radius.isFinite, y.isFinite, radius > 0.02 else { return }
        let angle = atan2(x, z)
        if firstAngle == nil { firstAngle = angle }
        let sector = (Int(((angle - (firstAngle ?? angle)) / (.pi / 4)).rounded()) + 16) % 8
        if atan2(y, radius) >= .pi / 6 { upper.insert(sector) }
        else { level.insert(sector) }
    }
    var guidance: String? {
        guard firstAngle != nil else { return nil }
        let high = level.count == 8
        let covered = high ? upper : level
        let positions = ["the starting side","the next diagonal","one quarter turn from the start","the far diagonal","the opposite side","the other far diagonal","three quarters around","the last diagonal"]
        let counts = "Photo angles: \(level.count)/8 around · \(upper.count)/8 above."
        guard let gap = (0..<8).first(where: { !covered.contains($0) }) else { return counts }
        return counts + " Photograph " + positions[gap] + (high ? " from above." : " near object height.")
    }
}
