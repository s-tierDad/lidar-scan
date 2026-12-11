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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                stats

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                    ForEach(Array(thumbs.enumerated()), id: \.offset) { _, img in
                        Image(uiImage: img).resizable().scaledToFill()
                            .frame(minHeight: 70, maxHeight: 70).clipped()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // 1. Best quality: PC
                VStack(alignment: .leading, spacing: 8) {
                    Label("Best quality — build on your PC", systemImage: "desktopcomputer").font(.headline)
                    Text("Send the zip to your PC (AirDrop, iCloud Drive, Google Drive or cable). Unzip it and drag the folder onto **Build_Model.bat**. RealityScan on your RTX card builds a full-detail textured model.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let z = zipURL {
                        ShareLink(item: z) {
                            Label("Send \(z.lastPathComponent)", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button { makeZip() } label: {
                            HStack {
                                if zipping { ProgressView().tint(.white) }
                                Text(zipping ? "Packing photos…" : "Prepare for PC")
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(zipping)
                    }
                }
                .padding()
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))

                // 2. Quick preview on the phone
                VStack(alignment: .leading, spacing: 8) {
                    Label("Quick model on this iPhone", systemImage: "iphone").font(.headline)
                    Text("A fast preview (Apple limits phone builds to about 50,000 triangles). Good for checking the scan worked before you leave the site.")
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
                            Text("Build quick model").frame(maxWidth: .infinity).padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                }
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
        .confirmationDialog("Delete this scan and its photos?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { ScanLibrary.delete(scan); onChange(); dismiss() }
        }
        .task { await load() }
    }

    private var stats: some View {
        HStack {
            stat("\(scan.photoCount)", "photos")
            if let i = scan.info {
                stat("\(Int(i.coverage * 100))%", "coverage")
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
        if let i = scan.info, i.coverage < 0.6 {
            message = "Coverage is \(Int(i.coverage * 100))%. Missing sides usually become holes in the model — rescan if you can."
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
