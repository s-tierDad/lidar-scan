import Foundation

/// Scans live in  Documents/Scans/<timestamp>/  — visible in the Files app
/// (On My iPhone ▸ LiDAR Scan) because Info.plist enables file sharing.
enum ScanStore {
    static var scansRoot: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Scans", isDirectory: true)
    }

    static func makeScanFolder() throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        let folder = scansRoot.appendingPathComponent("Scan_" + f.string(from: Date()), isDirectory: true)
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
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: zipped, to: dest)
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
