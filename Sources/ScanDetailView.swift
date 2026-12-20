import SwiftUI
import QuickLook

/// After a scan: see the photos, send them to the PC (best quality), or make a quick model on the phone.
struct ScanDetailView: View {
    let scan: ScanEntry
    let onChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var zipURL: URL?
    @State private var zipping = false
    @State private var building = false
    @State private var buildProgress = 0.0
    @State private var message: String?
    @State private var previewURL: URL?
    @State private var thumbs: [UIImage] = []
    @State private var confirmDelete = false
    @State private var hasModel = false
    @State private var showSend = false
    @State private var previewMesh: ScanMesh?
    @State private var previewStatus: (Double, String)?
    @State private var previewMode: PreviewColorMode = .photo
    @State private var previewNote: String?
    @State private var lidarOnlyMesh: ScanMesh?
    @State private var showPhotoDetail = true
    @State private var showAppleBuild = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                previewSection
                stats

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                    ForEach(Array(thumbs.enumerated()), id: \.offset) { _, img in
                        Image(uiImage: img).resizable().scaledToFill()
                            .frame(minHeight: 70, maxHeight: 70).clipped()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 1. Best quality: PC
                VStack(alignment: .leading, spacing: 10) {
                    Label("Highest detail: build on your PC", systemImage: "desktopcomputer").font(.headline)
                    Button { showSend = true } label: {
                        Label("Send to PC", systemImage: "paperplane.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    Text("Sends over Wi-Fi to the PC running **LiDAR Scan Receiver**, which builds the textured model in RealityScan automatically.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let z = zipURL {
                        ShareLink(item: z) {
                            Label("Other ways (AirDrop, Drive, Files)…", systemImage: "square.and.arrow.up")
                                .font(.subheadline)
                        }
                    } else {
                        Button { makeZip() } label: {
                            HStack {
                                if zipping { ProgressView() }
                                Text(zipping ? "Packing photos…" : "Other ways (AirDrop, Drive, Files)…")
                            }.font(.subheadline)
                        }
                        .disabled(zipping)
                    }
                }
                .padding()
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))

                // 2. Apple's own photo-only builder: an alternative to the model above, kept out of the way
                DisclosureGroup("Another way: Apple's photo-only quick model", isExpanded: $showAppleBuild) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Builds a second, coarser model from the photos alone (Apple limits it to about 50,000 triangles). The model at the top of this screen is usually better.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if building {
                            ProgressView(value: buildProgress) { Text("Building… \(Int(buildProgress * 100))%") }
                        } else if hasModel {
                            HStack {
                                Button { previewURL = scan.phoneModel } label: {
                                    Label("View model", systemImage: "cube").frame(maxWidth: .infinity).padding(.vertical, 10)
                                }.buttonStyle(.borderedProminent)
                                ShareLink(item: scan.phoneModel) {
                                    Label("Share USDZ", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity).padding(.vertical, 10)
                                }.buttonStyle(.bordered)
                            }
                        } else {
                            Button { buildOnPhone() } label: {
                                Text("Build Apple's quick model").frame(maxWidth: .infinity).padding(.vertical, 10)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.subheadline)
                .padding()
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))

                if let m = message {
                    Text(m).font(.footnote).padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
                }

                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("Delete scan", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .padding(.top, 8)
            }
            .padding()
        }
        .navigationTitle(scan.info?.mode.title ?? "Scan")
        .navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($previewURL)
        .sheet(isPresented: $showSend) { SendToPCSheet(scan: scan) }
        .confirmationDialog("Delete this scan and its photos?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { ScanLibrary.delete(scan); onChange(); dismiss() }
        }
        .task { await load() }
        .task { await watchPreview() }
    }

    @ViewBuilder
    private var previewSection: some View {
        if let m = previewMesh {
            VStack(alignment: .leading, spacing: 6) {
                ScanPreviewView(mesh: showPhotoDetail ? m : (lidarOnlyMesh ?? m), mode: previewMode, wireframe: false)
                    .frame(height: 320)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                Picker("View", selection: $previewMode) {
                    ForEach(PreviewColorMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .pickerStyle(.segmented)
                if lidarOnlyMesh != nil {
                    Toggle("Photo detail (off = LiDAR only)", isOn: $showPhotoDetail)
                        .font(.footnote)
                }
                Text("Drag to spin, pinch to zoom. Photo shows the colours; Shape shows the bare surface."
                     + (lidarOnlyMesh != nil ? " Turn Photo detail off to see what the laser alone measured." : ""))
                    .font(.caption2).foregroundStyle(.secondary)
                ShareLink(item: ScanPreviewBuilder.glbURL(scan.folder)) {
                    Label("Share this 3-D model (.glb)", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
                Text("\(m.triangleCount.formatted()) triangles. Opens in Blender, Windows 3D Viewer and most 3-D tools. "
                     + (previewNote.map { "How it was built: \($0)." } ?? "Older scan: Apple's coarse LiDAR mesh coloured from the photos."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } else if let p = previewStatus, p.0 < 1 {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: p.0) { Text("Building 3-D preview… \(Int(p.0 * 100))%").font(.subheadline.bold()) }
                Text(p.1).font(.caption).foregroundStyle(.secondary)
            }
            .padding().background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        } else if let p = previewStatus, p.0 >= 1, p.1 != "done" {
            Text("No 3-D preview: \(p.1).")
                .font(.footnote).padding()
                .background(Color.orange.opacity(0.2), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func watchPreview() async {
        let folder = scan.folder
        for _ in 0..<720 {            // up to ~6 minutes
            // Read the model off the main thread: a detailed one is tens of megabytes.
            let loaded = await Task.detached(priority: .userInitiated) { () -> (ScanMesh, ScanMesh?, String?)? in
                guard let m = ScanPreviewBuilder.load(ScanPreviewBuilder.meshURL(folder)) else { return nil }
                let lidar = ScanPreviewBuilder.load(ScanPreviewBuilder.lidarMeshURL(folder))
                let note = try? String(contentsOf: folder.appendingPathComponent("preview.note"), encoding: .utf8)
                return (m, lidar, note)
            }.value
            if let l = loaded {
                previewNote = l.2
                lidarOnlyMesh = l.1
                previewMesh = l.0
                return
            }
            previewStatus = ScanPreviewBuilder.progress(folder)
            if let p = previewStatus, p.0 >= 1, p.1 != "done" { return }
            if let p = previewStatus, p.0 < 1, let age = ScanPreviewBuilder.progressAge(folder), age > 240 {
                // Nothing has moved for minutes: the app was closed or put away before the model was finished.
                previewStatus = (1, "the app was closed before the model was finished. The photos are safe and the PC build still works")
                return
            }
            if previewStatus == nil, Date().timeIntervalSince(scan.date) > 180 {
                return                // older scan that never had a preview
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private var stats: some View {
        HStack {
            stat("\(scan.photoCount)", "photos")
            if let i = scan.info {
                stat("\(Int((i.surfaceCoverage ?? i.coverage) * 100))%", i.surfaceCoverage == nil ? "coverage" : "surface")
                stat("\(i.rejectedBlurry)", "blurry skipped")
            }
            stat(ByteCountFormatter.string(fromByteCount: scan.sizeOnDisk, countStyle: .file), "size")
        }
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(spacing: 2) {
            Text(v).font(.headline.monospacedDigit())
            Text(l).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func load() async {
        hasModel = scan.hasPhoneModel
        let existingZip = scan.folder.deletingLastPathComponent().appendingPathComponent(scan.folder.lastPathComponent + ".zip")
        if FileManager.default.fileExists(atPath: existingZip.path) { zipURL = existingZip }
        let urls = scan.imageURLs(limit: 16)
        thumbs = await Task.detached { urls.compactMap { ScanLibrary.thumbnail($0, maxPixel: 200) } }.value
        if let i = scan.info, (i.surfaceCoverage ?? i.coverage) < 0.6 {
            message = "Coverage is \(Int((i.surfaceCoverage ?? i.coverage) * 100))%. Missing sides usually become holes in the model — rescan if you can."
        }
    }

    private func makeZip() {
        zipping = true
        let folder = scan.folder
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try ScanStore.zipFolder(folder) }
            DispatchQueue.main.async {
                zipping = false
                switch result {
                case .success(let u): zipURL = u
                case .failure(let e): message = "Couldn't pack the scan: \(e.localizedDescription)"
                }
            }
        }
    }

    private func buildOnPhone() {
        guard #available(iOS 17.0, *) else {
            message = "Building on the phone needs iOS 17 or newer. Use the PC build."
            return
        }
        building = true
        buildProgress = 0
        message = nil
        let images = scan.images, out = scan.phoneModel
        Task {
            do {
                try await PhotoModelBuilder.build(images: images, output: out) { p in
                    Task { @MainActor in buildProgress = p }
                }
                await MainActor.run { building = false; hasModel = true; previewURL = out }
            } catch {
                await MainActor.run {
                    building = false
                    message = "Phone build failed: \(error.localizedDescription)\nThis is a known Apple issue on some iPhone 17 Pro models — your photos are fine; use the PC build."
                }
            }
        }
    }
}
