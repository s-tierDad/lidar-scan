import SwiftUI
import MetalKit

/// Full-screen live vision: GPU-filtered camera + LiDAR, HUD reticle with range, palette scale.
struct VisionScreen: View {
    let onClose: () -> Void
    @StateObject private var r = VisionRenderer()

    var body: some View {
        ZStack {
            MetalView(renderer: r).ignoresSafeArea()
            HUD(r: r, onClose: onClose)
        }
        .statusBarHidden()
        .sheet(item: $r.snapshot) { snap in SnapshotSheet(url: snap.url) }
        .onAppear { r.run(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { r.pause(); UIApplication.shared.isIdleTimerDisabled = false }
    }
}

private struct MetalView: UIViewRepresentable {
    let renderer: VisionRenderer
    func makeUIView(context: Context) -> MTKView { renderer.makeView() }
    func updateUIView(_ uiView: MTKView, context: Context) {}
}

private struct HUD: View {
    @ObservedObject var r: VisionRenderer
    let onClose: () -> Void
    private let accent = Color(red: 0.35, green: 1.0, blue: 0.85)

    var body: some View {
        VStack(spacing: 0) {
            // top status rail
            HStack(alignment: .center, spacing: 10) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left").font(.headline).frame(width: 40, height: 40)
                        .background(.black.opacity(0.45), in: Circle())
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.mode.label).font(.system(.headline, design: .monospaced).weight(.heavy))
                    Text(r.status).font(.system(size: 10, weight: .semibold, design: .monospaced)).opacity(0.75)
                }
                Spacer()
                Text("\(r.fps) FPS").font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(accent.opacity(0.6), lineWidth: 1))
                Button { r.requestSnapshot() } label: {
                    Image(systemName: "camera").frame(width: 40, height: 40).background(.black.opacity(0.45), in: Circle())
                }
                Button { r.hapticsOn.toggle() } label: {
                    VStack(spacing: 1) {
                        Image(systemName: r.hapticsOn ? "iphone.radiowaves.left.and.right" : "iphone.slash").font(.system(size: 13))
                        Text(r.hapticsOn ? "BUZZ" : "QUIET").font(.system(size: 8, weight: .heavy, design: .monospaced))
                    }
                    .frame(width: 44, height: 40).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(.horizontal).padding(.top, 8)

            Spacer()
            Reticle(distance: r.centerDistance ?? (r.rangePlus ? r.aiCentre : nil),
                    isAI: r.centerDistance == nil && r.rangePlus && r.aiCentre != nil, accent: accent)
            Spacer()

            // palette scale + note
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(r.mode.note).font(.system(size: 11, weight: .medium, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                    if let n = r.nearestAhead {
                        Text(String(format: "NEAREST %.2f m", n))
                            .font(.system(size: 12, weight: .heavy, design: .monospaced))
                            .foregroundStyle(n < 1 ? Color.red : accent)
                    }
                }
                Spacer()
                ScaleBar(mode: r.mode, near: r.nearM, far: r.farM)
                    .frame(width: 34, height: 150)
            }
            .padding(.horizontal)

            // range / gain controls
            VStack(spacing: 6) {
                LabeledSlider(title: "RANGE", value: Binding(get: { Double(r.farM) }, set: { r.farM = Float($0) }),
                              range: 0.8...(r.rangePlus ? 30.0 : 5.0), format: "%.1f m", accent: accent)
                if r.rangePlusAvailable {
                    Button { r.rangePlus.toggle(); if !r.rangePlus { r.farM = min(r.farM, 5) } } label: {
                        HStack {
                            Image(systemName: r.rangePlus ? "scope" : "plus.viewfinder")
                            Text(r.rangePlus ? "RANGE+ ON · \(r.aiInfo)" : "RANGE+ (AI depth past 5 m)")
                                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                            Spacer()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(r.rangePlus ? accent.opacity(0.25) : Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                if r.mode == .night {
                    LabeledSlider(title: "GAIN", value: Binding(get: { Double(r.gain) }, set: { r.gain = Float($0) }),
                                  range: 1...12, format: "×%.0f", accent: accent)
                }
            }
            .padding(.horizontal).padding(.top, 8)

            // mode dial
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(VisionMode.allCases) { m in
                        Button { withAnimation(.easeOut(duration: 0.15)) { r.mode = m } } label: {
                            VStack(spacing: 4) {
                                Image(systemName: m.symbol).font(.system(size: 18, weight: .semibold))
                                Text(m.label).font(.system(size: 10, weight: .heavy, design: .monospaced))
                                if m.worksInDark {
                                    Text("0 LUX").font(.system(size: 8, weight: .bold, design: .monospaced)).opacity(0.7)
                                } else {
                                    Text(" ").font(.system(size: 8))
                                }
                            }
                            .frame(width: 74, height: 64)
                            .background(r.mode == m ? accent.opacity(0.22) : Color.black.opacity(0.45),
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(r.mode == m ? accent : Color.white.opacity(0.15), lineWidth: r.mode == m ? 1.5 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
            .padding(.vertical, 12)
        }
        .foregroundStyle(.white)
    }
}

/// Shows a saved Vision picture and offers to share or save it.
private struct SnapshotSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 16) {
            if let img = UIImage(contentsOfFile: url.path) {
                Image(uiImage: img).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12))
            }
            ShareLink(item: url) {
                Label("Share or save this picture", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            Button("Close") { dismiss() }
        }
        .padding()
    }
}

/// Crosshair with live range at the centre of the view.
private struct Reticle: View {
    let distance: Float?
    var isAI = false
    let accent: Color
    var body: some View {
        ZStack {
            Circle().stroke(accent.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, dash: [4, 6]))
                .frame(width: 120, height: 120)
            ForEach(0..<4) { i in
                Rectangle().fill(accent).frame(width: 2, height: 16)
                    .offset(y: -70).rotationEffect(.degrees(Double(i) * 90))
            }
            Circle().fill(accent).frame(width: 4, height: 4)
            Text(distance.map { String(format: isAI ? "~%.1f m AI" : "%.2f m", $0) } ?? "— — m")
                .font(.system(size: 15, weight: .heavy, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                .offset(y: 86)
        }
        .allowsHitTesting(false)
    }
}

/// Vertical palette legend: what colour means what distance.
private struct ScaleBar: View {
    let mode: VisionMode
    let near: Float
    let far: Float
    var body: some View {
        VStack(spacing: 4) {
            Text(String(format: "%.1f", near)).font(.system(size: 9, weight: .bold, design: .monospaced))
            RoundedRectangle(cornerRadius: 4)
                .fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(0.4), lineWidth: 1))
            Text(String(format: "%.1fm", far)).font(.system(size: 9, weight: .bold, design: .monospaced))
        }
    }
    private var colors: [Color] {
        switch mode {
        case .heat: return [.white, .yellow, .orange, Color(red: 0.8, green: 0.05, blue: 0.25), .purple, .black]
        case .hunter: return [.white, .red, .yellow, .green, .cyan, .blue]
        case .night: return [Color(red: 0.6, green: 1, blue: 0.6), Color(red: 0.05, green: 0.4, blue: 0.1), .black]
        case .sonar: return [.cyan, Color(red: 0, green: 0.3, blue: 0.4), .black]
        case .lidarX: return [.white, Color(red: 0.4, green: 0.6, blue: 1), Color(red: 0.1, green: 0.2, blue: 0.6)]
        }
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: String
    let accent: Color
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 10, weight: .heavy, design: .monospaced)).frame(width: 46, alignment: .leading)
            Slider(value: $value, in: range).tint(accent)
            Text(String(format: format, value)).font(.system(size: 11, weight: .bold, design: .monospaced))
                .frame(width: 52, alignment: .trailing)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}
