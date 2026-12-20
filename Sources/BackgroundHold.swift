import UIKit

/// Asks iOS for a little extra running time (about 30 seconds) so that finishing a scan's model isn't cut off
/// when the phone is locked or the app is left right after tapping Done. Create and end on the main thread.
final class BackgroundHold {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    /// Safe to call more than once and from any thread.
    func end() {
        DispatchQueue.main.async {
            guard self.id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.id)
            self.id = .invalid
        }
    }
}
