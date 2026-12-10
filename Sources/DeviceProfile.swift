import Foundation
import ARKit
import AVFoundation

/// Reads what the actual phone can do instead of hard-coding a model.
enum DeviceProfile {

    static var ramGiB: Double { Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 }

    /// Scales triangle budgets and photo counts. 1.0 = 8 GB-class phone.
    static var memoryScale: Double {
        if ramGiB >= 10 { return 1.4 }     // 12 GB phones (e.g. iPhone 17 Pro / Pro Max class)
        if ramGiB >= 7 { return 1.0 }
        return 0.6
    }

    /// e.g. "iPhone18,2"
    static var modelIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafePointer(to: &info.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    static var summary: String {
        String(format: "%@ · %.0f GB RAM", modelIdentifier, ramGiB)
    }

    /// True when iOS is already throttling because the phone is hot.
    static var isHot: Bool {
        ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// The highest-resolution back wide-camera format ARKit offers on this phone
    /// (on current Pro iPhones this is the 4K format).
    static func highestResolutionVideoFormat() -> ARConfiguration.VideoFormat? {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDevicePosition == .back && $0.captureDeviceType == .builtInWideAngleCamera
        }
        return formats.max { a, b in
            a.imageResolution.width * a.imageResolution.height < b.imageResolution.width * b.imageResolution.height
        }
    }
}

/// Which camera mode Ultra / Pro use.
enum PhotoFormat: String, CaseIterable, Identifiable {
    case maxRes = "Max res (4K)"
    case standard = "4:3 (full depth)"
    var id: String { rawValue }
}
