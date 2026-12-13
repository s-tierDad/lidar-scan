import SwiftUI
import RealityKit
import ARKit

/// The scanning screen: live camera, coverage ring, one line of guidance, Done.
struct CaptureScreen: View {
    let mode: CaptureMode
    let onClose: (URL?) -> Void

    @StateObject private var ctl: Holder
    @State private var confirmCancel = false
    @State private var finishing = false

    init(mode: CaptureMode, onClose: @escaping (URL?) -> Void) {
        self.mode = mode
        self.onClose = onClose
        _ctl = StateObject(wrappedValue: Holder(mode: mode))
    }

    var body: some View {
        ZStack {
            if let c = ctl.controller {
                CameraView(controller: c).ignoresSafeArea()
                AttitudeLayer(c: c).ignoresSafeArea()
                Overlay(c: c, mode: mode, finishing: finishing,
                        onDone: { finish(c) },
                        onCancel: { confirmCancel = true })
            } else {
                Color.black.ignoresSafeArea()
                VStack(spacing: 12) {
                    Text(ctl.error ?? "Starting…").foregroundStyle(.white).multilineTextAlignment(.center)
                    Button("Close") { onClose(nil) }.buttonStyle(.borderedProminent)
                }.padding()
            }
        }
        .statusBarHidden()
        .confirmationDialog("Stop this scan?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Keep the photos taken so far") { if let c = ctl.controller { finish(c) } }
            Button("Discard scan", role: .destructive) {
                ctl.controller?.pause()
                if let f = ctl.controller?.folder { try? FileManager.default.removeItem(at: f) }
                onClose(nil)
            }
            Button("Keep scanning", role: .cancel) {}
        }
    }

    private func finish(_ c: PhotoCaptureController) {
        guard !finishing else { return }
        finishing = true
        c.finish { folder in
            if c.photoCount == 0 { try? FileManager.default.removeItem(at: folder); onClose(nil) }
            else { onClose(folder) }
        }
    }

    final class Holder: ObservableObject {
        @Published var controller: PhotoCaptureController?
        @Published var error: String?
        init(mode: CaptureMode) {
            do { controller = try PhotoCaptureController(mode: mode) }
            catch { self.error = "Couldn't create the scan folder: \(error.localizedDescription)" }
        }
    }
}

private struct CameraView: UIViewRepresentable {
    let controller: PhotoCaptureController
    func makeUIView(context: Context) -> ARView {
        let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        v.renderOptions.insert(.disableMotionBlur)
        controller.start(on: v)
        // tap the object to set the centre (works again later to move it)
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        return v
    }
    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }
    final class Coordinator: NSObject {
        let controller: PhotoCaptureController
        init(controller: PhotoCaptureController) { self.controller = controller }
        @objc func tap(_ g: UITapGestureRecognizer) {
            guard let v = g.view, !controller.centerSet else { return }
            controller.setCenter(at: g.location(in: v))
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }
    func updateUIView(_ uiView: ARView, context: Context) {}
    static func dismantleUIView(_ uiView: ARView, coordinator: ()) { uiView.session.pause() }
}

/// Re-renders only the orientation aids at ~20 Hz, not the whole HUD.
private struct AttitudeLayer: View {
    @ObservedObject var c: PhotoCaptureController
    var body: some View {
        AttitudeOverlay(attitude: c.attitude, coverage: c.coverage, centerSet: c.centerSet)
    }
}

private struct Overlay: View {
    @ObservedObject var c: PhotoCaptureController
    let mode: CaptureMode
    let finishing: Bool
    let onDone: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack {
                Button(action: onCancel) {
                    Image(systemName: "xmark").font(.headline).padding(12)
                        .background(.ultraThinMaterial, in: Circle())
                }
                Spacer()
                VStack(spacing: 2) {
                    Text("\(c.photoCount) photos").font(.headline.monospacedDigit())
                    Text(c.rejectedBlurry > 0 ? "\(c.rejectedBlurry) blurry skipped" : (c.stillResolution.isEmpty ? mode.title : c.stillResolution))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                Spacer()
                if DebugLink.available {
                    Button { c.liveToPC.toggle() } label: {
                        Text(c.liveToPC ? "LIVE→PC ●" : "LIVE→PC").font(.caption.bold()).padding(10)
                            .background(c.liveToPC ? Color.red.opacity(0.85) : Color.gray.opacity(0.6), in: Capsule())
                    }
                }
                Button { c.setExposureLock(!c.exposureLocked) } label: {
                    Text(c.exposureLocked ? "AE·WB 🔒" : "AE·WB").font(.caption.bold()).padding(10)
                        .background(c.exposureLocked ? Color.yellow.opacity(0.8) : Color.gray.opacity(0.6), in: Capsule())
                }
                Button { c.autoShutter.toggle() } label: {
                    Text(c.autoShutter ? "AUTO" : "MANUAL").font(.caption.bold()).padding(10)
                        .background(c.autoShutter ? Color.green.opacity(0.8) : Color.gray.opacity(0.6), in: Capsule())
                }
            }
            .padding(.horizontal).padding(.top, 8)

            Text(c.guidance)
                .font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal).padding(.top, 10)

            if let w = c.warning {
                Text(w).font(.caption).padding(8)
                    .background(Color.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.top, 6)
            }

            Spacer()

            if !c.centerSet {
                VStack(spacing: 8) {
                    Image(systemName: "hand.tap").font(.system(size: 54, weight: .thin))
                    Text("TAP THE OBJECT").font(.system(size: 15, weight: .heavy, design: .monospaced))
                }
                .foregroundStyle(.white).shadow(color: .black, radius: 4)
                .offset(y: -40)
                Spacer()
            }

            // Bottom controls
            HStack(alignment: .bottom) {
                if c.surfacePercent == nil {
                    CoverageRing(map: c.coverage, sector: c.cameraSector, band: c.cameraBand)
                        .frame(width: 128, height: 128)
                        .padding(8)
                        .background(.ultraThinMaterial, in: Circle())
                } else {
                    // the object itself now shows progress (red/yellow/green), so the ring steps aside
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SURFACE").font(.system(size: 10, weight: .heavy, design: .monospaced)).opacity(0.8)
                        ProgressView(value: c.surfacePercent ?? 0).tint(.green).frame(width: 120)
                        Text("red = shoot it").font(.system(size: 10, design: .monospaced)).opacity(0.7)
                    }
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                Spacer()
                Button { c.requestManualShot() } label: {
                    Circle().strokeBorder(.white, lineWidth: 4)
                        .background(Circle().fill(c.flash ? Color.white : Color.white.opacity(0.25)).padding(6))
                        .frame(width: 76, height: 76)
                }
                Spacer()
                VStack(spacing: 10) {
                    if !c.centerSet {
                        Button("Set\nCenter") { c.setCenter() }
                            .font(.subheadline.bold()).multilineTextAlignment(.center)
                            .frame(width: 84, height: 60)
                            .background(Color.pink, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    } else {
                        VStack(spacing: 2) {
                            Text("\(Int((c.surfacePercent ?? c.coverage.score) * 100))%")
                                .font(.title3.bold().monospacedDigit())
                            Text(c.surfacePercent == nil ? "ring" : "surface").font(.caption2).opacity(0.8)
                        }
                        Button { c.showMesh.toggle() } label: {
                            Label(c.showMesh ? "Mesh on" : "Mesh off", systemImage: "square.grid.3x3")
                                .font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 6)
                                .background(c.showMesh ? Color.cyan.opacity(0.7) : Color.gray.opacity(0.6), in: Capsule())
                        }
                        Button { c.paintOn.toggle() } label: {
                            Label(c.paintOn ? "Paint on" : "Paint off", systemImage: c.paintOn ? "paintbrush.fill" : "paintbrush")
                                .font(.caption2.bold()).padding(.horizontal, 8).padding(.vertical, 6)
                                .background(c.paintOn ? Color.green.opacity(0.7) : Color.gray.opacity(0.6), in: Capsule())
                        }
                    }
                    Button(finishing ? "Saving…" : "Done") { onDone() }
                        .font(.headline)
                        .frame(width: 84, height: 48)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                        .disabled(finishing)
                }
            }
            .padding(.horizontal).padding(.bottom, 24)
        }
        .foregroundStyle(.white)
    }
}

/// Top-down view of the subject: 3 rings (outer = low pass, middle = level, inner = high pass),
/// 24 slices each. Grey = not shot, yellow = 1 photo, green = enough. White dot = you.
struct CoverageRing: View {
    let map: CoverageMap
    let sector: Int?
    let band: CoverageMap.Band?

    var body: some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let R = min(size.width, size.height) / 2
            let n = CoverageMap.sectors
            let rings: [(CoverageMap.Band, CGFloat, CGFloat)] = [(.low, R * 0.80, R * 1.0), (.level, R * 0.55, R * 0.78), (.high, R * 0.30, R * 0.53)]
            for (b, r0, r1) in rings {
                for s in 0..<n {
                    // True top-down map (no mirror): azimuth a maps to screen angle -pi/2 - a.
                    let aStart = Angle.radians(ang(Double(s + 1), n) + 0.02)
                    let aEnd = Angle.radians(ang(Double(s), n) - 0.02)
                    var p = Path()
                    p.addArc(center: center, radius: r1, startAngle: aStart, endAngle: aEnd, clockwise: false)
                    p.addArc(center: center, radius: r0, startAngle: aEnd, endAngle: aStart, clockwise: true)
                    p.closeSubpath()
                    let count = map.counts[b.rawValue][s]
                    let color: Color = count >= map.mode.photosPerSector ? .green : (count > 0 ? .yellow : .white.opacity(0.18))
                    ctx.fill(p, with: .color(color))
                }
            }
            if let s = sector, let b = band {
                let r: CGFloat = b == .low ? R * 0.9 : (b == .level ? R * 0.665 : R * 0.415)
                let a = ang(Double(s) + 0.5, n)
                let pt = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                ctx.fill(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.white))
                ctx.stroke(Path(ellipseIn: CGRect(x: pt.x - 7, y: pt.y - 7, width: 14, height: 14)), with: .color(.black), lineWidth: 2)
            }
            ctx.fill(Path(ellipseIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)), with: .color(.pink))
        }
    }

    /// Screen angle for a (fractional) sector index. Sector s spans azimuth -pi + s/n*2pi.
    private func ang(_ s: Double, _ n: Int) -> Double { -Double.pi / 2 - s / Double(n) * 2 * .pi }
}
