import Foundation
import UIKit
import ImageIO

/// info.json written into every scan folder.
struct ScanInfo: Codable {
    static let currentVersion = "3.2"
    var mode: CaptureMode
    var created: Date
    var photos: Int
    var coverage: Double
    var finished: Bool
    var rejectedBlurry: Int
    var appVersion: String
    var surfaceCoverage: Double? = nil

    func write(to folder: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: folder.appendingPathComponent("info.json"), options: .atomic)
    }

    static func read(from folder: URL) -> ScanInfo? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("info.json")) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ScanInfo.self, from: data)
    }
}

/// One saved scan folder, including ones made by older versions of the app.
struct ScanEntry: Identifiable, Hashable {
    let folder: URL
    let info: ScanInfo?
    let photoCount: Int
    let date: Date
    var id: URL { folder }

    var title: String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return (info?.mode.title ?? "Older scan") + " · " + f.string(from: date)
    }
    var images: URL { folder.appendingPathComponent("images") }
    var phoneModel: URL { folder.appendingPathComponent("model_phone.usdz") }
    var hasPhoneModel: Bool { FileManager.default.fileExists(atPath: phoneModel.path) }

    static func == (a: ScanEntry, b: ScanEntry) -> Bool { a.folder == b.folder }
    func hash(into h: inout Hasher) { h.combine(folder) }

    func imageURLs(limit: Int = .max) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: images, includingPropertiesForKeys: nil)) ?? []
        return Array(all.filter { ["jpg", "jpeg", "heic", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .prefix(limit))
    }

    var sizeOnDisk: Int64 {
        let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let u = e?.nextObject() as? URL {
            total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

enum ScanLibrary {
    static func all() -> [ScanEntry] {
        let fm = FileManager.default
        let root = ScanStore.scansRoot
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey])) ?? []
        var out: [ScanEntry] = []
        for d in dirs {
            guard (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            let info = ScanInfo.read(from: d)
            let imgs = (try? fm.contentsOfDirectory(atPath: d.appendingPathComponent("images").path)) ?? []
            let count = imgs.filter { !$0.hasPrefix(".") }.count
            if info == nil && count == 0 { continue }
            let date = info?.created ?? (try? d.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            out.append(ScanEntry(folder: d, info: info, photoCount: count, date: date))
        }
        return out.sorted { $0.date > $1.date }
    }

    static func delete(_ e: ScanEntry) {
        try? FileManager.default.removeItem(at: e.folder)
        try? FileManager.default.removeItem(at: e.folder.deletingLastPathComponent().appendingPathComponent(e.folder.lastPathComponent + ".zip"))
    }

    /// Small, memory-cheap thumbnail straight from the JPEG.
    static func thumbnail(_ url: URL, maxPixel: Int = 240) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
