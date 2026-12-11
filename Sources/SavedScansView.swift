import SwiftUI
import UIKit
import ImageIO

private struct EditModel: Identifiable { let id: URL }

private struct SavedScan: Identifiable {
    let id: URL
    let date: Date
    let photos: Int
    let models: [URL]
    let thumbnail: UIImage?
    let hasManifest: Bool

    static func list() throws -> [SavedScan] {
        let fm = FileManager.default
        let root = ScanStore.scansRoot
        if !fm.fileExists(atPath: root.path) { return [] }
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: [.skipsHiddenFiles]).compactMap { folder -> SavedScan? in
            let info = try folder.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey])
            guard info.isDirectory == true else { return nil }
            let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let images = (try? fm.contentsOfDirectory(at: folder.appendingPathComponent("images"), includingPropertiesForKeys: nil)) ?? []
            let photos = images.filter { ["jpg", "jpeg", "heic", "heif", "png"].contains($0.pathExtension.lowercased()) }
            var thumb: UIImage?
            if let first = photos.min(by: { $0.lastPathComponent < $1.lastPathComponent }),
               let src = CGImageSourceCreateWithURL(first as CFURL, nil) {
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                 kCGImageSourceCreateThumbnailWithTransform: true,
                                                 kCGImageSourceThumbnailMaxPixelSize: 144]
                if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) { thumb = UIImage(cgImage: img) }
            }
            let models = files.filter { ["glb","ply","obj","usdz"].contains($0.pathExtension.lowercased()) }
            guard !photos.isEmpty || !models.isEmpty else { return nil }
            return SavedScan(id: folder, date: info.creationDate ?? .distantPast, photos: photos.count,
                             models: models
                                .sorted { $0.lastPathComponent < $1.lastPathComponent }, thumbnail: thumb,
                             hasManifest: files.contains { $0.lastPathComponent == "transforms.json" })
        }.sorted { $0.date > $1.date }
    }
}

private struct FolderCopy: UIViewControllerRepresentable {
    let folder: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [folder], asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

struct SavedScansView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var scans: [SavedScan] = []
    @State private var loading = true
    @State private var error: String?
    @State private var editing: EditModel?
    @State private var rebuilding: SavedScan?
    @State private var copying: SavedScan?
    @State private var packing: URL?
    @State private var archives: [URL: URL] = [:]

    var body: some View {
        NavigationStack {
            List {
                if loading { ProgressView("Reading saved scans") }
                if let error { Text(error).foregroundStyle(.red) }
                if !loading && scans.isEmpty && error == nil { Text("Your captures will appear here after you scan.") }
                ForEach(scans) { scan in
                    Section {
                        HStack {
                            if let thumb = scan.thumbnail {
                                Image(uiImage: thumb).resizable().scaledToFill().frame(width: 60, height: 48).clipped()
                            }
                            VStack(alignment: .leading) {
                                Text(scan.id.lastPathComponent).font(.headline).textSelection(.enabled)
                                Text("\(scan.photos) photos · \(scan.date.formatted(date: .abbreviated, time: .shortened))").font(.caption)
                            }
                        }
                        Text(scan.models.isEmpty ? "Photos saved · No model file yet" : "\(scan.models.count) model files saved").font(.caption)
                        if !scan.hasManifest && scan.photos > 0 && !FileManager.default.fileExists(atPath: scan.id.appendingPathComponent("object-capture").path) { Text("Photo poses unavailable. Original files can still be copied.").font(.caption) }
                        #if !targetEnvironment(simulator)
                        if #available(iOS 17.0, *), ObjectBuildView.supported, scan.photos > 0 {
                            Button("Build object from saved photos") { rebuilding = scan }.disabled(packing != nil)
                        }
                        #endif
                        Button("Copy scan folder to Files") { copying = scan }
                        if let zip = archives[scan.id] {
                            ShareLink(item: zip) { Label("Share scan ZIP", systemImage: "square.and.arrow.up") }
                        } else {
                            Button(packing == scan.id ? "Preparing ZIP…" : "Prepare ZIP for transfer") { pack(scan.id) }
                                .disabled(packing != nil)
                        }
                        ForEach(scan.models, id: \.self) { file in
                            if file.pathExtension.lowercased() == "usdz" {
                                Button("Trim " + file.lastPathComponent) { editing = EditModel(id: file) }.disabled(packing != nil)
                            }
                            ShareLink(item: file) { Label(file.lastPathComponent, systemImage: "cube") }
                        }
                    }
                }
            }
            .navigationTitle("Saved scans")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(packing != nil) } }
            .interactiveDismissDisabled(packing != nil)
            .sheet(item: $rebuilding, onDismiss: {
                do { scans = try SavedScan.list(); archives.removeAll() } catch { self.error = error.localizedDescription }
            }) { scan in
                #if !targetEnvironment(simulator)
                if #available(iOS 17.0, *) { ObjectBuildView(folder: scan.id) }
                #endif
            }
            .fullScreenCover(item: $editing, onDismiss: {
                Task {
                    do { scans = try await Task.detached { try SavedScan.list() }.value; archives.removeAll() }
                    catch { self.error = error.localizedDescription }
                }
            }) { item in ModelTrimView(file: item.id) }
            .sheet(item: $copying) { scan in FolderCopy(folder: scan.id) }
            .task {
                do { scans = try await Task.detached(priority: .userInitiated) { try SavedScan.list() }.value }
                catch { self.error = error.localizedDescription }
                loading = false
            }
        }
    }

    private func pack(_ folder: URL) {
        guard packing == nil else { return }
        packing = folder
        error = nil
        Task {
            defer { packing = nil }
            do { archives[folder] = try await Task.detached(priority: .userInitiated) { try ScanStore.zipFolder(folder) }.value }
            catch { self.error = error.localizedDescription }
        }
    }
}
