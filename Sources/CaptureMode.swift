import Foundation

/// The two things Dan scans. Everything that changes between them lives here.
enum CaptureMode: String, Codable, CaseIterable, Identifiable {
    case object      // a part, a tool, anything you can walk around within arm's reach
    case equipment   // trucks, rig components, machinery outdoors

    var id: String { rawValue }

    var title: String {
        switch self {
        case .object: return "Object / Part"
        case .equipment: return "Big Equipment"
        }
    }

    var subtitle: String {
        switch self {
        case .object: return "Pump parts, tools, anything you can walk around"
        case .equipment: return "Trucks, rig components, machinery outdoors"
        }
    }

    var symbol: String {
        switch self {
        case .object: return "cube.transparent"
        case .equipment: return "truck.box"
        }
    }

    /// Minimum camera travel before the next automatic photo (metres).
    var minMove: Float { self == .object ? 0.07 : 0.30 }
    /// Minimum view-direction change before the next automatic photo (radians, ~7°).
    var minTurn: Float { 0.12 }
    /// Above these speeds a photo would be blurred, so the shutter waits.
    var maxLinearSpeed: Float { self == .object ? 0.30 : 0.55 }
    var maxAngularSpeed: Float { 0.40 }
    /// Each ring sector wants this many photos so neighbouring photos overlap.
    var photosPerSector: Int { 2 }
    /// Guess for the subject distance when the user taps "Set center" on nothing.
    var fallbackDistance: Float { self == .object ? 0.6 : 4.0 }

    /// Camera elevation (degrees, relative to the subject center) that splits low / level / high passes.
    var lowBelow: Float { self == .object ? 10 : -5 }
    var highAbove: Float { self == .object ? 40 : 22 }

    var passNames: (low: String, level: String, high: String) {
        switch self {
        case .object: return ("low, near table height", "around at a 20–30° angle", "high, looking down")
        case .equipment: return ("crouched low, aiming up underneath", "around at chest height", "phone held high over your head")
        }
    }
}
