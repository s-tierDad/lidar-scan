import SwiftUI

/// Orientation aids drawn over the camera (same coordinate space as the ARView, so it ignores safe areas):
///  • Horizon level — keep the phone straight; green within ±4°.
///  • Aim ring — the pink subject center; keep it inside the crosshair so every photo is centered.
///  • Height gauge — the elevation band for the current lap; the dot is you.
struct AttitudeOverlay: View {
    let attitude: PhotoCaptureController.Attitude
    let coverage: CoverageMap
    let centerSet: Bool

    var body: some View {
        GeometryReader { geo in
            let mid = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                horizon.position(x: mid.x, y: mid.y)
                if centerSet {
                    aim(in: geo.size, mid: mid)
                    gauge.frame(width: 44, height: geo.size.height * 0.36)
                        .position(x: geo.size.width - 34, y: mid.y)
                }
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: horizon

    private var horizon: some View {
        let roll = attitude.rollDeg ?? 0
        // Level means square to the horizon: upright, or turned on its side (handy for wide equipment).
        let err = abs(roll - (roll / 90).rounded() * 90)
        let color: Color = attitude.rollDeg == nil ? .white.opacity(0.4) : (err < 4 ? .green : (err < 10 ? .yellow : .red))
        return VStack(spacing: 6) {
            ZStack {
                Capsule().fill(color).frame(width: 170, height: 3)
                    .rotationEffect(.degrees(roll))          // stays parallel to the real horizon
                Capsule().fill(.white.opacity(0.35)).frame(width: 60, height: 2)  // phone's own level reference
            }
            .frame(width: 180, height: 60)
            Text(attitude.rollDeg == nil ? "" : (err < 4 ? "Level ✓" : String(format: "Tilt %.0f° — straighten phone", err)))
                .font(.caption.bold()).foregroundStyle(color)
                .shadow(color: .black, radius: 2)
        }
        .offset(y: 70)
    }

    // MARK: aim

    @ViewBuilder
    private func aim(in size: CGSize, mid: CGPoint) -> some View {
        let r: CGFloat = 46
        if let p = attitude.aimPoint, p.x.isFinite, p.y.isFinite {
            let inside = hypot(p.x - mid.x, p.y - mid.y) < r
            Circle().stroke(inside ? Color.green : Color.white.opacity(0.8), lineWidth: 2)
                .frame(width: r * 2, height: r * 2).position(mid)
            if p.x > 0, p.y > 0, p.x < size.width, p.y < size.height {
                Circle().stroke(Color.pink, lineWidth: 3).frame(width: 26, height: 26).position(p)
                if !inside {
                    Path { path in path.move(to: mid); path.addLine(to: p) }
                        .stroke(Color.pink.opacity(0.6), style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                }
            } else {
                edgeArrow(toward: p, size: size, mid: mid)
            }
        } else {
            Circle().stroke(Color.white.opacity(0.5), lineWidth: 2).frame(width: r * 2, height: r * 2).position(mid)
            Text("Turn toward the subject").font(.caption.bold()).padding(6)
                .background(.black.opacity(0.5), in: Capsule()).position(x: mid.x, y: mid.y - r - 18)
        }
    }

    private func edgeArrow(toward p: CGPoint, size: CGSize, mid: CGPoint) -> some View {
        let ang = atan2(p.y - mid.y, p.x - mid.x)
        let rx = size.width / 2 - 40, ry = size.height / 2 - 120
        let t = min(rx / max(abs(cos(ang)), 0.001), ry / max(abs(sin(ang)), 0.001))
        let pos = CGPoint(x: mid.x + cos(ang) * t, y: mid.y + sin(ang) * t)
        return Image(systemName: "arrow.right.circle.fill")
            .font(.system(size: 38)).foregroundStyle(.pink)
            .rotationEffect(.radians(Double(ang)))
            .position(pos)
    }

    // MARK: height gauge

    private var gauge: some View {
        GeometryReader { g in
            let lo: Float = -60, hi: Float = 80
            let h = g.size.height
            let y: (Float) -> CGFloat = { e in h * CGFloat(1 - (min(max(e, lo), hi) - lo) / (hi - lo)) }
            let pass = attitude.pass
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.35))
                ForEach([CoverageMap.Band.low, .level, .high], id: \.rawValue) { b in
                    let range = coverage.elevationRange(b)
                    let top = y(range.upperBound), bottom = y(range.lowerBound)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(b == pass ? Color.green.opacity(0.55) : Color.white.opacity(0.12))
                        .frame(height: max(2, bottom - top - 2))
                        .offset(y: top + 1)
                        .padding(.horizontal, 4)
                }
                if let e = attitude.elevationDeg {
                    Circle().fill(.white).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(.black, lineWidth: 2))
                        .offset(y: y(Float(e)) - 8)
                }
            }
            .overlay(alignment: .bottom) {
                Text(hint).font(.caption2.bold()).multilineTextAlignment(.center)
                    .fixedSize().offset(y: 22).shadow(color: .black, radius: 2)
            }
        }
    }

    private var hint: String {
        guard let e = attitude.elevationDeg, let pass = attitude.pass else { return attitude.pass == nil ? "All laps ✓" : "" }
        let r = coverage.elevationRange(pass)
        if Float(e) < r.lowerBound { return "▲ Raise" }
        if Float(e) > r.upperBound { return "▼ Lower" }
        return "Height ✓"
    }
}
