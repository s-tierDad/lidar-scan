import Foundation

/// Scans live in  Documents/Scans/<timestamp>/  — visible in the Files app
/// (On My iPhone ▸ LiDAR Scan) because Info.plist enables file sharing.
enum ScanStore {
    static var scansRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Scans", isDirectory: true)
    }

    static func makeScanFolder(label: String = "") throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let clean = label.components(separatedBy: CharacterSet.alphanumerics.union(.init(charactersIn: "-_ ")).inverted)
            .joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).joined(separator: "-")
        let prefix = clean.isEmpty ? "Scan" : String(clean.prefix(32))
        let folder = scansRoot.appendingPathComponent(prefix + "_" + f.string(from: Date()) + "_" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Zips a scan folder (uses the system's own folder->zip support, no libraries needed).
    /// The zip lands next to the folder, so it also shows up in the Files app.
    static func zipFolder(_ folder: URL) throws -> URL {
        var coordError: NSError?
        var result: URL?
        var thrown: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordError) { zipped in
            let dest = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + ".zip")
            do {
                let fm = FileManager.default
                let staging = dest.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
                defer { try? fm.removeItem(at: staging) }
                try fm.copyItem(at: zipped, to: staging)
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: staging)
                } else {
                    try fm.moveItem(at: staging, to: dest)
                }
                result = dest
            } catch {
                thrown = error
            }
        }
        if let e = coordError { throw e }
        if let e = thrown { throw e }
        guard let r = result else { throw CocoaError(.fileWriteUnknown) }
        return r
    }
}
