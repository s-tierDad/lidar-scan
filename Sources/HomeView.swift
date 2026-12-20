import SwiftUI

/// Home: pick what you're scanning, see your scans. Nothing else.
struct ContentView: View {
    @State private var scans: [ScanEntry] = []
    @State private var capturing: CaptureMode?
    @State private var path: [ScanEntry] = []
    @State private var showVision = false
    @State private var showMeasure = false
    @State private var showWiFi = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("What are you scanning?")
                        .font(.title2.bold())
                        .padding(.top, 8)

                    ForEach(CaptureMode.allCases) { mode in
                        Button { capturing = mode } label: { ModeCard(mode: mode) }
                            .buttonStyle(.plain)
                    }

                    Button { showVision = true } label: { VisionCard() }
                        .buttonStyle(.plain)
                        .fullScreenCover(isPresented: $showVision) { VisionScreen { showVision = false } }

                    Button { showMeasure = true } label: {
                        ToolCard(symbol: "ruler", title: "Measure", subtitle: "LiDAR tape measure — chain points, ± accuracy shown",
                                 colors: [.yellow, .orange])
                    }
                    .buttonStyle(.plain)
                    .fullScreenCover(isPresented: $showMeasure) { MeasureScreen { showMeasure = false } }

                    Button { showWiFi = true } label: {
                        ToolCard(symbol: "wifi", title: "Wi-Fi", subtitle: "Signal map · nearby networks · through-wall motion (ESP32)",
                                 colors: [.cyan, .blue])
                    }
                    .buttonStyle(.plain)
                    .fullScreenCover(isPresented: $showWiFi) { WiFiScreen { showWiFi = false } }

                    TipsCard()

                    if !scans.isEmpty {
                        Text("My scans").font(.headline).padding(.top, 8)
                        ForEach(scans) { scan in
                            NavigationLink(value: scan) { ScanRow(scan: scan) }
                                .buttonStyle(.plain)
                        }
                    }
                    Text("LiDAR Scan v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")")
                        .font(.caption2).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 8)
                }
                .padding()
            }
            .navigationTitle("LiDAR Scan")
            .navigationDestination(for: ScanEntry.self) { scan in
                ScanDetailView(scan: scan) { reload() }
            }
            .onAppear(perform: reload)
            .refreshable { reload() }
        }
        .fullScreenCover(item: $capturing) { mode in
            CaptureScreen(mode: mode) { finishedFolder in
                capturing = nil
                reload()
                if let f = finishedFolder, let entry = scans.first(where: { $0.folder.standardizedFileURL == f.standardizedFileURL }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { path = [entry] }
                }
            }
        }
    }

    private func reload() { scans = ScanLibrary.all() }
}

private struct ModeCard: View {
    let mode: CaptureMode
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: mode.symbol)
                .font(.system(size: 34, weight: .semibold))
                .frame(width: 56, height: 56)
                .foregroundStyle(.white)
                .background(mode == .object ? Color.blue : Color.orange, in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                Text(mode.title).font(.title3.bold())
                Text(mode.subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct VisionCard: View {
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "eye.trianglebadge.exclamationmark")
                .font(.system(size: 30, weight: .semibold))
                .frame(width: 56, height: 56)
                .foregroundStyle(.white)
                .background(LinearGradient(colors: [.purple, .red, .orange], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                Text("Vision").font(.title3.bold())
                Text("Heat-map, hunter, night, sonar, LiDAR-X — live, works in the dark")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct ToolCard: View {
    let symbol: String, title: String, subtitle: String, colors: [Color]
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 30, weight: .semibold))
                .frame(width: 56, height: 56).foregroundStyle(.black)
                .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.bold())
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct TipsCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("For the best models", systemImage: "lightbulb").font(.subheadline.bold())
            Text("• Even light: overcast or shade beats harsh sun.\n• Walk slowly — the app takes the photos for you.\n• Fill the whole ring, then add close-ups.\n• Shiny or plain-painted surfaces: add tape marks or chalk for texture.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemBackground).opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ScanRow: View {
    let scan: ScanEntry
    @State private var thumb: UIImage?
    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let t = thumb { Image(uiImage: t).resizable().scaledToFill() }
                else { Color.gray.opacity(0.3) }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(scan.title).font(.subheadline.bold()).lineLimit(1)
                Text("\(scan.photoCount) photos" + (scan.info.map { " · \(Int($0.coverage * 100))% covered" } ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .task {
            if thumb == nil, let first = scan.imageURLs(limit: 1).first {
                thumb = await Task.detached { ScanLibrary.thumbnail(first) }.value
            }
        }
    }
}
