import Foundation

/// Why iOS took the camera away for now. It gives it back by itself.
enum CaptureInterruption: String, Equatable, Sendable {
    /// The app left the foreground. Expected, never a problem to show.
    case background
    /// A call or another app holds the microphone.
    case microphoneInUse
    /// Another app holds the camera.
    case cameraInUse
    /// Another app shares the screen.
    case multipleApps
    /// The phone is too hot or overloaded.
    case systemPressure
    /// iOS paused the camera for a reason of its own.
    case pausedBySystem
    case unknown
}

/// What a capture engine reports when its session loses the picture.
enum CaptureTrouble: Equatable, Sendable {
    /// iOS took the camera away for now.
    case interrupted(CaptureInterruption)
    /// The session hit an error and the engine is restarting it by itself.
    case recovering
    /// The session is down and needs a new start.
    case stopped(detail: String?)
    /// A movie file could not be written. The camera itself may be fine.
    case recordingFailed(detail: String)

    /// The short reason for logs and for a take that had to stop.
    var text: String {
        switch self {
        case .interrupted(.background): "You left the app"
        case .interrupted(.microphoneInUse): "A call came in"
        case .interrupted(.cameraInUse): "Another app took the camera"
        case .interrupted(.multipleApps): "Camera unavailable in split view"
        case .interrupted(.systemPressure): "The phone got too hot"
        case .interrupted(.pausedBySystem): "Camera paused by system"
        case .interrupted(.unknown): "Interrupted"
        case .recovering: "The camera stopped"
        case .stopped(let detail): detail ?? "The camera stopped"
        case .recordingFailed(let detail): detail
        }
    }
}

/// What is wrong with the camera, as the camera screen explains it.
struct SessionProblem: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        // iOS took the camera and gives it back by itself.
        case microphoneInUse, cameraInUse, multipleApps, tooHot, pausedBySystem
        // The camera is down until it is started again.
        case startFailed, timedOut, stopped
        /// Plain text from an engine with no kind of its own.
        case other
    }

    var kind: Kind
    /// Technical text for the log and the small details line. Never the headline.
    var detail: String?

    init(_ kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    /// iOS ends these by itself, so there is nothing to retry.
    var endsByItself: Bool {
        switch kind {
        case .microphoneInUse, .cameraInUse, .multipleApps, .tooHot, .pausedBySystem: true
        case .startFailed, .timedOut, .stopped, .other: false
        }
    }

    /// One plain line, for callers that only show or log a string.
    var text: String {
        switch kind {
        case .microphoneInUse: "Another app is using the microphone"
        case .cameraInUse: "Another app is using the camera"
        case .multipleApps: "The camera is off while another app shares the screen"
        case .tooHot: "iPhone needs to cool down"
        case .pausedBySystem: "The camera is paused"
        case .startFailed: "The camera didn’t start"
        case .timedOut: "The camera took too long to start"
        case .stopped: "The camera stopped"
        case .other: detail ?? "The camera stopped"
        }
    }

    /// The problem to show for an interruption, or nil when there is nothing to show.
    static func interruption(_ interruption: CaptureInterruption) -> SessionProblem? {
        switch interruption {
        case .background: nil
        case .microphoneInUse: SessionProblem(.microphoneInUse)
        case .cameraInUse: SessionProblem(.cameraInUse)
        case .multipleApps: SessionProblem(.multipleApps)
        case .systemPressure: SessionProblem(.tooHot)
        case .pausedBySystem, .unknown: SessionProblem(.pausedBySystem)
        }
    }
}

/// What the camera is running without, compared with what was chosen. Empty when it runs as chosen.
struct LighterSetup: Equatable, Sendable {
    /// Both cameras were chosen and only one is running.
    var secondCameraOff = false
    /// The picture format in use when it is lower than the chosen one, such as "HD 30".
    var format: String?
    /// The phone's heat or load is the reason, as far as the engine can tell.
    var becauseOfHeat = false

    var isEmpty: Bool { !secondCameraOff && format == nil }
}