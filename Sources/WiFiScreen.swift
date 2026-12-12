import SwiftUI
import ARKit
import RealityKit
import simd

/// Wi-Fi tools, one screen, three modes:
///  SIGNAL MAP  – walk around; the floor is painted with how good the Wi-Fi link is at each spot
///  NETWORKS    – every network the PC can hear: signal, band, channel crowding
///  WALL SENSE  – through-wall motion/presence from an ESP32 running ESPectre (ESPHome)
/// iPhone apps can't read Wi-Fi signal bars, so Signal Map measures what you actually feel:
/// download speed and delay from your PC, sampled where you stand.
enum WiFiMode: String, CaseIterable, Identifiable {
    case map = "SIGNAL MAP", networks = "NETWORKS", wall = "WALL SENSE"
    var id: String { rawValue }
}

struct WiFiScreen: View {
    let onClose: () -> Void
    @State private var mode: WiFiMode = .map
    private let accent = Color(red: 0.35, green: 1.0, blue: 0.85)

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            switch mode {
            case .map: SignalMapView(accent: accent)
            case .networks: NetworksView(accent: accent)
            case .wall: WallSenseView(accent: accent)
            }
            HStack(spacing: 8) {
                Button(action: onClose) {
                    Image(systemName: "chevron.left").font(.headline).frame(width: 40, height: 40)
                        .background(.black.opacity(0.55), in: Circle())
                }
                ForEach(WiFiMode.allCases) { m in
                    Button { mode = m } label: {
                        Text(m.rawValue).font(.system(size: 11, weight: .heavy, design: .monospaced))
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(mode == m ? accent.opacity(0.25) : Color.black.opacity(0.55), in: Capsule())
                            .overlay(Capsule().stroke(mode == m ? accent : .white.opacity(0.2), lineWidth: 1))
                    }
                }
            }
            .padding(.top, 8)
        }
        .foregroundStyle(.white)
        .statusBarHidden()
    }
}

// MARK: - shared PC access

enum PCAccess {
    static var base: URL? { PCLink.savedURL }
    static var pin: String? { PCLink.savedName.flatMap { UserDefaults.standard.string(forKey: "pc.pin." + $0) } }
    static func request(_ path: String, query: [URLQueryItem] = []) -> URLRequest? {
        guard let b = base, let p = pin, var c = URLComponents(url: b.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { return nil }
        if !query.isEmpty { c.queryItems = query }
        guard let u = c.url else { return nil }
        var r = URLRequest(url: u)
        r.setValue(p, forHTTPHeaderField: "X-Pin")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.timeoutInterval = 6
        return r
    }
}

private struct NeedsPC: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark").font(.system(size: 44))
            Text("Pair your PC first").font(.headline)
            Text("Open LiDAR Scan Receiver on the PC, then on any scan tap Send to PC → Scan pairing code. This mode uses that PC.")
                .font(.footnote).multilineTextAlignment(.center).opacity(0.8)
        }
        .padding(30)
    }
}

// MARK: - SIGNAL MAP

final class SignalMapController: NSObject, ObservableObject, ARSessionDelegate {
    struct Sample { let p: SIMD3<Float>; let mbps: Double; let rttMs: Double }
    @Published var samples: [Sample] = []
    @Published var current: Sample?
    @Published var status = "Walk slowly — a sample is taken every couple of steps"
    @Published var colorBySpeed = true
    weak var arView: ARView?
    private let root = AnchorEntity(world: .zero)
    private var measuring = false
    private var lastPos: SIMD3<Float>?
    private var floorY: Float?

    func start(_ v: ARView) {
        arView = v
        let c = ARWorldTrackingConfiguration()
        c.planeDetection = [.horizontal]
        v.session.delegate = self
        v.session.run(c)
        v.scene.addAnchor(root)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // lowest big horizontal plane = the floor
        for a in frame.anchors {
            if let p = a as? ARPlaneAnchor, p.alignment == .horizontal {
                let y = p.transform.columns.3.y
                if floorY == nil || y < floorY! - 0.05 { floorY = y }
            }
        }
        let t = frame.camera.transform.columns.3
        let pos = SIMD3(t.x, t.y, t.z)
        guard !measuring, case .normal = frame.camera.trackingState else { return }
        if let lp = lastPos, simd_distance(SIMD2(lp.x, lp.z), SIMD2(pos.x, pos.z)) < 0.7 { return }
        measure(at: pos)
    }

    private func measure(at pos: SIMD3<Float>) {
        guard let ping = PCAccess.request("ping"), let speed = PCAccess.request("speed", query: [URLQueryItem(name: "n", value: "1048576")]) else {
            status = "No paired PC"; return
        }
        measuring = true
        lastPos = pos
        Task {
            // delay: best of three pings; speed: 1 MB download
            var rtts: [Double] = []
            for _ in 0..<3 {
                let t0 = CACurrentMediaTime()
                if (try? await URLSession.shared.data(for: ping)) != nil { rtts.append((CACurrentMediaTime() - t0) * 1000) }
            }
            var mbps = 0.0
            let t0 = CACurrentMediaTime()
            if let res = try? await URLSession.shared.data(for: speed) {
                let dt = CACurrentMediaTime() - t0
                mbps = Double(res.0.count) * 8 / max(dt, 0.001) / 1_000_000
            }
            let rtt = rtts.min() ?? 999
            await MainActor.run {
                self.measuring = false
                guard !rtts.isEmpty else { self.status = "PC not answering here — dead spot or receiver closed"; self.add(Sample(p: pos, mbps: 0, rttMs: 999)); return }
                self.status = "Walk slowly — a sample is taken every couple of steps"
                self.add(Sample(p: pos, mbps: mbps, rttMs: rtt))
            }
        }
    }

    private func add(_ s: Sample) {
        samples.append(s)
        current = s
        let y = floorY ?? (s.p.y - 1.35)
        let disc = ModelEntity(mesh: .generatePlane(width: 0.5, depth: 0.5, cornerRadius: 0.25),   // round tile, iOS 13+
                               materials: [UnlitMaterial(color: UIColor(color(s)).withAlphaComponent(0.75))])
        disc.position = SIMD3(s.p.x, y + 0.01, s.p.z)
        root.addChild(disc)
    }

    func color(_ s: Sample) -> Color {
        if colorBySpeed {
            switch s.mbps { case ..<1: return .red; case ..<10: return .orange; case ..<50: return .yellow; default: return .green }
        }
        switch s.rttMs { case 150...: return .red; case 50...: return .orange; case 15...: return .yellow; default: return .green }
    }

    func recolor() {
        root.children.removeAll()
        let old = samples
        samples = []
        old.forEach(add)
    }

    func clear() { samples = []; current = nil; root.children.removeAll(); lastPos = nil }
}

private struct SignalMapView: View {
    let accent: Color
    @StateObject private var c = SignalMapController()

    var body: some View {
        if PCAccess.base == nil { NeedsPC().padding(.top, 80) } else {
            ZStack {
                MapAR(c: c).ignoresSafeArea()
                VStack {
                    Spacer().frame(height: 60)
                    HStack(spacing: 14) {
                        readout(c.current.map { String(format: "%.0f", $0.mbps) } ?? "—", "Mb/s")
                        readout(c.current.map { $0.rttMs >= 999 ? "—" : String(format: "%.0f", $0.rttMs) } ?? "—", "ms delay")
                        readout("\(c.samples.count)", "spots")
                    }
                    Text(c.status).font(.caption.weight(.semibold)).padding(8)
                        .background(.black.opacity(0.55), in: Capsule())
                    Spacer()
                    HStack(alignment: .bottom) {
                        TopDown(c: c).frame(width: 150, height: 150)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
                        Spacer()
                        VStack(spacing: 10) {
                            Button { c.colorBySpeed.toggle(); c.recolor() } label: {
                                Text(c.colorBySpeed ? "COLOR: SPEED" : "COLOR: DELAY").font(.system(size: 11, weight: .heavy, design: .monospaced))
                                    .padding(10).background(.black.opacity(0.55), in: Capsule())
                            }
                            Button { c.clear() } label: {
                                Text("CLEAR").font(.system(size: 11, weight: .heavy, design: .monospaced))
                                    .padding(10).background(.black.opacity(0.55), in: Capsule())
                            }
                        }
                    }
                    .padding()
                    Text("Green fast · yellow ok · orange slow · red dead. Measures speed + delay to your PC — iPhone apps can't read Wi-Fi bars.")
                        .font(.system(size: 10, design: .monospaced)).opacity(0.7).padding(.horizontal).padding(.bottom, 16)
                        .multilineTextAlignment(.center)
                }
            }
        }
    }

    private func readout(_ v: String, _ l: String) -> some View {
        VStack(spacing: 0) {
            Text(v).font(.system(size: 26, weight: .heavy, design: .monospaced)).foregroundStyle(accent)
            Text(l).font(.system(size: 10, weight: .bold, design: .monospaced)).opacity(0.8)
        }
        .frame(width: 92).padding(.vertical, 6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct MapAR: UIViewRepresentable {
    let c: SignalMapController
    func makeUIView(context: Context) -> ARView {
        let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        c.start(v)
        return v
    }
    func updateUIView(_ uiView: ARView, context: Context) {}
    static func dismantleUIView(_ uiView: ARView, coordinator: ()) { uiView.session.pause() }
}

/// Bird's-eye map of the samples, scaled to fit.
private struct TopDown: View {
    @ObservedObject var c: SignalMapController
    var body: some View {
        Canvas { ctx, size in
            let pts = c.samples
            guard !pts.isEmpty else { return }
            let xs = pts.map(\.p.x), zs = pts.map(\.p.z)
            let minX = xs.min()!, maxX = xs.max()!, minZ = zs.min()!, maxZ = zs.max()!
            let span = max(maxX - minX, maxZ - minZ, 2)
            let s = Float(min(size.width, size.height) - 20) / span
            for p in pts {
                let x = CGFloat((p.p.x - minX) * s) + 10, y = CGFloat((p.p.z - minZ) * s) + 10
                ctx.fill(Path(ellipseIn: CGRect(x: x - 6, y: y - 6, width: 12, height: 12)), with: .color(c.color(p)))
            }
        }
    }
}

// MARK: - NETWORKS

private struct NetworksView: View {
    let accent: Color
    struct Net: Identifiable { let id = UUID(); let ssid: String, bssid: String, auth: String, band: String, radio: String; let signal: Int, channel: Int }
    @State private var nets: [Net] = []
    @State private var pcLink: [String: String] = [:]
    @State private var note = "Scanning from your PC…"
    @State private var loading = false

    var body: some View {
        if PCAccess.base == nil { NeedsPC().padding(.top, 80) } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Spacer().frame(height: 56)
                    if !pcLink.isEmpty {
                        Text("PC is on \(pcLink["ssid"] ?? "?") · \(pcLink["signal"] ?? "?") · ch \(pcLink["channel"] ?? "?") · \(pcLink["receive rate (mbps)"] ?? "?") Mb/s")
                            .font(.system(size: 12, weight: .bold, design: .monospaced)).foregroundStyle(accent)
                    }
                    ChannelChart(nets: nets, accent: accent).frame(height: 140)
                    if let tip = channelTip { Text(tip).font(.footnote.weight(.semibold)).foregroundStyle(.yellow) }
                    Text(note).font(.caption).opacity(0.7)
                    ForEach(nets) { n in
                        HStack(spacing: 10) {
                            SignalBars(percent: n.signal, accent: accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(n.ssid).font(.subheadline.bold())
                                Text("\(n.band) · ch \(n.channel) · \(n.radio) · \(n.auth)").font(.caption2).opacity(0.7)
                            }
                            Spacer()
                            Text("\(n.signal)%").font(.system(.headline, design: .monospaced))
                        }
                        .padding(10).background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button { Task { await load() } } label: {
                        Label(loading ? "Scanning…" : "Rescan", systemImage: "arrow.clockwise").frame(maxWidth: .infinity).padding(10)
                    }
                    .buttonStyle(.bordered).disabled(loading)
                }
                .padding()
            }
            .task { await load() }
        }
    }

    /// Least-crowded of the non-overlapping 2.4 GHz channels, weighted by how loud the neighbours are.
    private var channelTip: String? {
        let two = nets.filter { $0.channel > 0 && $0.channel <= 14 }
        guard !two.isEmpty else { return nil }
        let load: (Int) -> Int = { ch in two.filter { abs($0.channel - ch) < 5 }.reduce(0) { $0 + $1.signal } }
        let best = [1, 6, 11].min { load($0) < load($1) }!
        return "Least crowded 2.4 GHz channel here: \(best)"
    }

    private func load() async {
        guard let r = PCAccess.request("wifi/networks") else { return }
        loading = true
        defer { loading = false }
        guard let res = try? await URLSession.shared.data(for: r),
              let j = try? JSONSerialization.jsonObject(with: res.0) as? [String: Any] else { note = "PC didn't answer — is the receiver open?"; return }
        if (j["supported"] as? Bool) == false { note = "Network scan needs the Windows PC app." }
        let list = (j["networks"] as? [[String: Any]]) ?? []
        nets = list.map { Net(ssid: $0["ssid"] as? String ?? "?", bssid: $0["bssid"] as? String ?? "", auth: $0["auth"] as? String ?? "",
                              band: $0["band"] as? String ?? "", radio: $0["radio"] as? String ?? "",
                              signal: $0["signal"] as? Int ?? 0, channel: $0["channel"] as? Int ?? 0) }
        pcLink = (j["pc_link"] as? [String: String]) ?? [:]
        note = "\(nets.count) access points heard by \(j["pc"] as? String ?? "PC") · signal is what the PC hears"
    }
}

private struct SignalBars: View {
    let percent: Int
    let accent: Color
    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<4) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(percent > i * 25 ? accent : Color.white.opacity(0.2))
                    .frame(width: 4, height: CGFloat(6 + i * 4))
            }
        }
    }
}

/// Each network as a hill centred on its channel: overlap = interference.
private struct ChannelChart: View {
    let nets: [NetworksView.Net]
    let accent: Color
    var body: some View {
        Canvas { ctx, size in
            let two = nets.filter { $0.channel >= 1 && $0.channel <= 14 }
            let w = size.width, h = size.height - 16
            for ch in [1, 6, 11] {
                let x = CGFloat(ch) / 14 * w
                ctx.draw(Text("\(ch)").font(.system(size: 9, design: .monospaced)).foregroundColor(.white), at: CGPoint(x: x, y: h + 8))
            }
            for (i, n) in two.enumerated() {
                let cx = CGFloat(n.channel) / 14 * w, half = 2.2 / 14 * w
                let top = h * (1 - CGFloat(n.signal) / 100)
                var p = Path()
                p.move(to: CGPoint(x: cx - half, y: h))
                p.addQuadCurve(to: CGPoint(x: cx + half, y: h), control: CGPoint(x: cx, y: 2 * top - h))
                let hue = Double(i) / Double(max(two.count, 1))
                ctx.stroke(p, with: .color(Color(hue: hue, saturation: 0.8, brightness: 1)), lineWidth: 2)
            }
            ctx.stroke(Path(CGRect(x: 0, y: 0, width: w, height: h)), with: .color(.white.opacity(0.15)))
        }
        .overlay(alignment: .topLeading) {
            Text("2.4 GHz channel overlap").font(.system(size: 10, weight: .bold, design: .monospaced)).padding(4).opacity(0.7)
        }
    }
}

// MARK: - WALL SENSE (ESPHome web server events from an ESPectre sensor)

final class WallSenseController: ObservableObject {
    @Published var host = UserDefaults.standard.string(forKey: "wall.host") ?? ""
    @Published var connected = false
    @Published var motion: Bool?
    @Published var score: Double?
    @Published var history: [Double] = []
    @Published var entities: [String: String] = [:]
    @Published var status = "Enter the sensor's IP address"
    private var task: Task<Void, Never>?

    func connect() {
        task?.cancel()
        let h = host.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(h, forKey: "wall.host")
        guard let url = URL(string: (h.contains("://") ? h : "http://" + h) + "/events") else { status = "That address doesn't look right"; return }
        status = "Connecting…"
        task = Task { await listen(url) }
    }

    func disconnect() { task?.cancel(); connected = false; status = "Disconnected" }

    /// ESPHome's web_server streams Server-Sent Events: "event: state" + "data: {id, state, value}".
    private func listen(_ url: URL) async {
        var req = URLRequest(url: url)
        req.timeoutInterval = 3600
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
                await MainActor.run { status = "Sensor answered but has no event stream — add `web_server:` to its ESPHome config" }
                return
            }
            await MainActor.run { connected = true; status = "Live" }
            var event = ""
            for try await line in bytes.lines {
                if line.hasPrefix("event:") { event = line.dropFirst(6).trimmingCharacters(in: .whitespaces) }
                else if line.hasPrefix("data:"), event == "state" {
                    let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    guard let d = json.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let id = o["id"] as? String else { continue }
                    let state = (o["state"] as? String) ?? "\(o["value"] ?? "")"
                    let lid = id.lowercased()
                    await MainActor.run {
                        entities[id] = state
                        let isMotion = ["motion", "movement", "presence", "occupancy"].contains { lid.contains($0) }
                        if lid.hasPrefix("binary_sensor"), isMotion {
                            motion = (o["value"] as? Bool) ?? (state.uppercased() == "ON")
                        } else if lid.hasPrefix("sensor"), isMotion || lid.contains("score") || lid.contains("variance") {
                            let v = (o["value"] as? Double) ?? Double(state.split(separator: " ").first ?? "")
                            if let v = v { score = v; history.append(v); if history.count > 240 { history.removeFirst() } }
                        }
                    }
                }
            }
            await MainActor.run { connected = false; status = "Stream ended" }
        } catch {
            await MainActor.run { connected = false; status = "Can't reach the sensor: \(error.localizedDescription)" }
        }
    }
}

private struct WallSenseView: View {
    let accent: Color
    @StateObject private var c = WallSenseController()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Spacer().frame(height: 56)
                ZStack {
                    Circle().stroke(Color.white.opacity(0.15), lineWidth: 2).frame(width: 220, height: 220)
                    Circle().fill((c.motion == true ? Color.red : accent).opacity(c.connected ? 0.25 : 0.05))
                        .frame(width: c.motion == true ? 210 : 150, height: c.motion == true ? 210 : 150)
                        .animation(.easeInOut(duration: 0.4), value: c.motion)
                    VStack(spacing: 4) {
                        Text(!c.connected ? "OFFLINE" : (c.motion == true ? "MOTION" : (c.motion == false ? "CLEAR" : "LISTENING")))
                            .font(.system(size: 30, weight: .heavy, design: .monospaced))
                        if let s = c.score { Text(String(format: "score %.2f", s)).font(.system(size: 13, design: .monospaced)) }
                    }
                }
                Sparkline(values: c.history, accent: accent).frame(height: 80)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                Text(c.status).font(.caption).opacity(0.8)
                HStack {
                    TextField("Sensor IP, e.g. 192.168.1.50", text: $c.host)
                        .keyboardType(.numbersAndPunctuation).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .padding(10).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    Button(c.connected ? "Stop" : "Connect") { c.connected ? c.disconnect() : c.connect() }
                        .buttonStyle(.borderedProminent).tint(accent).foregroundStyle(.black)
                }
                if !c.entities.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(c.entities.keys.sorted(), id: \.self) { k in
                            HStack { Text(k).font(.caption2.monospaced()).opacity(0.7); Spacer(); Text(c.entities[k] ?? "").font(.caption.monospaced()) }
                        }
                    }
                    .padding(10).background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("How to set it up (~15 min, ~$10)").font(.subheadline.bold())
                    Text("1. Get an ESP32-S3 or ESP32-C6 board.\n2. Flash ESPectre (github.com/francescopace/espectre) following its guide, and make sure its ESPHome config includes `web_server:`.\n3. Put it in the room you want to watch, on the same Wi-Fi. Keep the room still for ~30 s while it calibrates.\n4. Type its IP here. Works through walls; it senses movement and presence, not shapes.")
                        .font(.footnote).opacity(0.8)
                }
                .padding(12).background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }
            .padding()
        }
        .onDisappear { c.disconnect() }
    }
}

private struct Sparkline: View {
    let values: [Double]
    let accent: Color
    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1, let lo = values.min(), let hi = values.max() else { return }
            let span = max(hi - lo, 1e-6)
            var p = Path()
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) / CGFloat(values.count - 1) * size.width
                let y = size.height - CGFloat((v - lo) / span) * (size.height - 8) - 4
                i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
            }
            ctx.stroke(p, with: .color(accent), lineWidth: 2)
        }
    }
}
