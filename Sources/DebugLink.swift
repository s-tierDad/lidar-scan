import Foundation
import UIKit
import RealityKit

/// Streams what the scanner sees (a small screenshot) plus its internal numbers to the paired PC,
/// so a scan can be watched and diagnosed live. Uses the PC + PIN remembered by Send to PC.
final class DebugLink {
    private var inFlight = false
    private var counter = 0
    private let scan: String

    init(scanName: String) { scan = scanName }

    static var available: Bool { PCLink.savedURL != nil && PCLink.savedName.flatMap { UserDefaults.standard.string(forKey: "pc.pin." + $0) } != nil }

    func send(view: ARView?, stats: [String: Any]) {
        guard !inFlight, let base = PCLink.savedURL, let name = PCLink.savedName,
              let pin = UserDefaults.standard.string(forKey: "pc.pin." + name), let view = view else { return }
        inFlight = true
        counter += 1
        let n = counter
        view.snapshot(saveToHDR: false) { [weak self] image in
            guard let self = self else { return }
            // JSON can't hold NaN/inf: a single bad number would drop the whole report
            var body = stats.mapValues { v -> Any in
                if let d = v as? Double, !d.isFinite { return -1 }
                if let f = v as? Float, !f.isFinite { return -1 }
                if let c = v as? CGFloat, !c.isFinite { return -1 }
                return v
            }
            body["n"] = n
            body["scan"] = self.scan
            body["t"] = Date().timeIntervalSince1970
            let json = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
            self.post(base: base, path: "debug/stats", pin: pin, data: json, type: "application/json") {
                guard let img = image, let jpg = Self.small(img)?.jpegData(compressionQuality: 0.6) else { self.inFlight = false; return }
                self.post(base: base, path: "debug/frame", pin: pin, data: jpg, type: "image/jpeg") { self.inFlight = false }
            }
        }
    }

    private static func small(_ img: UIImage) -> UIImage? {
        let w: CGFloat = 720
        let scale = w / max(img.size.width, 1)
        guard scale < 1 else { return img }
        let size = CGSize(width: w, height: img.size.height * scale)
        return UIGraphicsImageRenderer(size: size).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
    }

    private func post(base: URL, path: String, pin: String, data: Data, type: String, done: @escaping () -> Void) {
        var c = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "scan", value: scan)]
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.timeoutInterval = 5
        r.setValue(pin, forHTTPHeaderField: "X-Pin")
        r.setValue(type, forHTTPHeaderField: "Content-Type")
        URLSession.shared.uploadTask(with: r, from: data) { _, _, _ in DispatchQueue.main.async(execute: done) }.resume()
    }
}
