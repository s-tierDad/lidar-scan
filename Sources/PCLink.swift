import Foundation
import Network
import UIKit

/// Finds PCs running Start_Receiver.bat on the local network and uploads scans to them.
final class PCLink: NSObject, ObservableObject, URLSessionTaskDelegate {

    struct PC: Identifiable, Hashable {
        var name: String
        var url: URL            // http://192.168.x.x:8765
        var id: String { url.absoluteString }
    }

    enum Phase: Equatable {
        case idle, searching, needPIN, packing, uploading(Double), done(String), failed(String)
    }

    @Published var found: [PC] = []
    @Published var selected: PC?
    @Published var phase: Phase = .idle
    @Published var autoBuild = UserDefaults.standard.object(forKey: "pc.autoBuild") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoBuild, forKey: "pc.autoBuild") }
    }

    private var browser: NWBrowser?
    private var observation: NSKeyValueObservation?
    private var task: URLSessionUploadTask?

    // MARK: remembered PC + PIN

    static var savedURL: URL? {
        get { UserDefaults.standard.string(forKey: "pc.url").flatMap(URL.init(string:)) }
        set { UserDefaults.standard.set(newValue?.absoluteString, forKey: "pc.url") }
    }
    static var savedName: String? {
        get { UserDefaults.standard.string(forKey: "pc.name") }
        set { UserDefaults.standard.set(newValue, forKey: "pc.name") }
    }
    func pin(for pc: PC) -> String? { UserDefaults.standard.string(forKey: "pc.pin." + pc.name) }
    func savePIN(_ pin: String, for pc: PC) { UserDefaults.standard.set(pin, forKey: "pc.pin." + pc.name) }

    // MARK: discovery

    func startSearching() {
        phase = .searching
        if let u = Self.savedURL, let n = Self.savedName {
            add(PC(name: n, url: u))
        }
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_lidarscan._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            for r in results {
                guard case let .bonjour(txt) = r.metadata,
                      let s = txt["url"], let url = URL(string: s) else { continue }
                var name = txt["name"] ?? url.host ?? "PC"
                if case let .service(svcName, _, _, _) = r.endpoint { name = txt["name"] ?? svcName }
                DispatchQueue.main.async { self?.add(PC(name: name, url: url)) }
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed = state { DispatchQueue.main.async { self?.browserFailed() } }
        }
        b.start(queue: .main)
        browser = b
        // If nothing turns up, stop spinning and offer manual entry.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self = self, self.phase == .searching, self.found.isEmpty else { return }
            self.phase = .failed("No PC found. On the PC, double-click Start_Receiver.bat, and make sure the phone and PC are on the same Wi-Fi. Or type the address it shows.")
        }
    }

    func stopSearching() { browser?.cancel(); browser = nil }

    private func browserFailed() {
        if found.isEmpty {
            phase = .failed("Can't search the local network. Allow “Local Network” for LiDAR Scan in iPhone Settings → Privacy & Security, or type the PC's address.")
        }
    }

    private func add(_ pc: PC) {
        if let i = found.firstIndex(where: { $0.name == pc.name }) { found[i] = pc } else { found.append(pc) }
        if selected == nil || selected?.name == pc.name { selected = pc }
        if phase == .searching { phase = .idle }
    }

    /// From the PC's QR code: remembers PC + PIN, then sends straight away.
    func pair(_ code: PairingCode) -> PC {
        let pc = PC(name: code.name, url: code.url)
        savePIN(code.pin, for: pc)
        Self.savedURL = pc.url
        Self.savedName = pc.name
        add(pc)
        selected = pc
        phase = .idle
        return pc
    }

    /// Manual address like "192.168.1.20" or "192.168.1.20:8765".
    func addManual(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespaces)
        if !t.contains("://") { t = "http://" + t }
        guard var c = URLComponents(string: t), c.host != nil else { phase = .failed("That address doesn't look right."); return }
        if c.port == nil { c.port = 8765 }
        guard let url = c.url else { return }
        add(PC(name: c.host ?? "PC", url: url))
        phase = .idle
    }

    // MARK: upload

    /// Zips the scan (if needed) and uploads it. Asks for the PIN when the PC doesn't know this phone yet.
    func send(scan: ScanEntry, to pc: PC, pin: String?) {
        guard let pin = pin ?? self.pin(for: pc) else { phase = .needPIN; return }
        phase = .packing
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.global(qos: .userInitiated).async {
            let zip: URL
            do {
                let existing = scan.folder.deletingLastPathComponent().appendingPathComponent(scan.folder.lastPathComponent + ".zip")
                zip = FileManager.default.fileExists(atPath: existing.path) ? existing : try ScanStore.zipFolder(scan.folder)
            } catch {
                DispatchQueue.main.async { self.finish(.failed("Couldn't pack the scan: \(error.localizedDescription)")) }
                return
            }
            DispatchQueue.main.async { self.upload(zip: zip, to: pc, pin: pin) }
        }
    }

    private func upload(zip: URL, to pc: PC, pin: String) {
        var comps = URLComponents(url: pc.url.appendingPathComponent("upload"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "name", value: zip.lastPathComponent)]
        var req = URLRequest(url: comps.url!)
        req.httpMethod = "POST"
        req.setValue(pin, forHTTPHeaderField: "X-Pin")
        req.setValue(autoBuild ? "1" : "0", forHTTPHeaderField: "X-Auto-Build")
        req.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForResource = 60 * 60
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        phase = .uploading(0)
        let t = session.uploadTask(with: req, fromFile: zip) { [weak self] data, response, error in
            DispatchQueue.main.async { self?.handle(data: data, response: response, error: error, pc: pc, pin: pin) }
        }
        observation = t.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            DispatchQueue.main.async {
                if case .uploading = self?.phase { self?.phase = .uploading(p.fractionCompleted) }
            }
        }
        task = t
        t.resume()
    }

    private func handle(data: Data?, response: URLResponse?, error: Error?, pc: PC, pin: String) {
        observation = nil
        if let e = error as NSError? {
            if e.code == NSURLErrorCancelled { return finish(.idle) }
            return finish(.failed("Upload failed: \(e.localizedDescription). Is the receiver window still open on the PC?"))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        switch code {
        case 200:
            savePIN(pin, for: pc)
            Self.savedURL = pc.url
            Self.savedName = pc.name
            let photos = json["photos"] as? Int ?? 0
            let building = json["building"] as? Bool ?? false
            finish(.done("Sent \(photos) photos to \(pc.name)." + (building ? " RealityScan is building the model on the PC now." : " Saved in Documents\\LiDAR Scans.")))
        case 403:
            UserDefaults.standard.removeObject(forKey: "pc.pin." + pc.name)
            finish(.needPIN)
        default:
            finish(.failed("PC answered \(code): \(json["error"] as? String ?? "unknown error")"))
        }
    }

    func cancel() { task?.cancel() }

    private func finish(_ p: Phase) {
        UIApplication.shared.isIdleTimerDisabled = false
        phase = p
    }
}
