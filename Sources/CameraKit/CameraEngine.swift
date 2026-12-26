import Foundation

enum CameraHost {
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "CameraKit"
    static let filePrefix = name.replacingOccurrences(of: "/", with: "-")
}

// The Camera Engine's vocabulary: what a capture produced, why an operation was refused, and
// the rules every caller shares (the shutter button, the gimbal, the Watch, the hub, a
// height measurement). `CameraController` owns the hardware and applies these; the types
// here are plain values so the rules can be tested without a camera.

// MARK: - Results

/// What happened when a capture was handed to the Photos library. A capture can succeed while
/// its save fails, so the two outcomes are kept apart.
public enum MediaSaveOutcome: Equatable, Sendable {
    case saved
    /// The user hasn't allowed adding to Photos.
    case photosAccessOff
    case failed(String)

    public enum Kind: Sendable { case photo, video }

    public var isSaved: Bool { self == .saved }

    /// The line the app shows (and the hub reports) for this outcome.
    public func message(_ kind: Kind) -> String {
        switch (self, kind) {
        case (.saved, .photo): return "Photo saved"
        case (.saved, .video): return "Video saved"
        case (.photosAccessOff, .photo): return "Photo taken, but Photos access is off"
        case (.photosAccessOff, .video): return "Video recorded, but Photos access is off"
        case (.failed(let why), .photo): return "Couldn't save photo: \(why)"
        case (.failed(let why), .video): return "Couldn't save video: \(why)"
        }
    }
}

/// A photo that was really taken: the file as captured (HEIC or JPEG) and where it ended up.
public struct PhotoCaptureResult: Sendable {
    public let data: Data
    public let save: MediaSaveOutcome
    public var message: String { save.message(.photo) }
}

/// A recording that produced a playable file.
public struct RecordingResult: Sendable {
    /// Duration of the finished video, when available.
    public let seconds: Double?
    public let save: MediaSaveOutcome
    /// Set when the recording stopped by itself (disk full, session stopped…) yet left a playable file.
    public let endedEarly: String?
    /// Audio channels actually in the file (1 = mono, 2 = stereo), read before Photos takes it.
    public var audioChannels: Int? = nil
    public var poster: Data? = nil
    public var message: String { save.message(.video) }
}

/// What a shutter press did.
public enum ShutterOutcome: Sendable {
    case photo(PhotoCaptureResult)
    case recordingStarted
    case recordingFinished(RecordingResult)
}

// MARK: - Errors

/// An operation the camera refused or that failed. The text is shown as-is to whoever asked.
public enum CameraOperationError: LocalizedError, Equatable, Sendable {
    case notRunning
    /// The camera is lent to a height measurement for a few seconds.
    case measuring
    /// Not possible while recording; the operation says which message fits.
    case recording(CameraOperation)
    /// A photo is still being captured or saved.
    case capturingPhoto
    case notRecording
    case measurementInProgress
    case measurementNotReserved
    case captureFailed(String)
    case recordingFailed(String)
    case timedOut(CameraOperation)
    /// iOS turns the photo output off while Apple Log video is active.
    case logBlocksPhotos
    /// Refused for a reason given as-is (a photo format that isn't available, too little storage…).
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning: return "Camera isn't running"
        case .measuring: return "The camera is busy measuring the height for a few seconds. Try again in a moment."
        case .recording(let op):
            switch op {
            case .changeMode: return "Stop the recording before changing mode."
            case .flip: return "Can't switch cameras while recording."
            case .changeFormat: return "Stop the recording before changing the format."
            case .reserveMeasurement: return "Stop recording first: measuring borrows the camera for a few seconds."
            case .startRecording: return "Already recording."
            case .photo, .stopRecording: return "Not possible while recording."
            }
        case .capturingPhoto: return "A photo is still being taken. Try again in a moment."
        case .notRecording: return "Not recording."
        case .measurementInProgress: return "A height measurement is already running."
        case .measurementNotReserved: return "The camera wasn't reserved for a measurement."
        case .captureFailed(let why): return "Photo failed: \(why)"
        case .recordingFailed(let why): return "Recording failed: \(why)"
        case .timedOut(let op):
            switch op {
            case .photo: return "The photo didn't finish within 15 seconds."
            case .startRecording: return "The recording didn't start."
            case .stopRecording: return "The recording didn't finish saving in time."
            default: return "The camera didn't answer in time."
            }
        case .logBlocksPhotos:
            return "Photos are off while Apple Log video is active (iOS turns the photo output off). Switch to photo mode, or set the video colour to sdr or hdr."
        case .refused(let why): return why
        }
    }
}

// MARK: - Shared rules

/// Everything the rules need to know about the camera right now.
public struct CameraActivity: Equatable, Sendable {
    public var running = false
    /// Starting, recording or stopping a video.
    public var recording = false
    public var photosInFlight = 0
    /// Reserved or paused for a measurement.
    public var measuring = false
    /// Apple Log video is active, which turns the photo output off.
    public var logVideo = false
}

public enum CameraOperation: Equatable, Sendable {
    case photo, startRecording, stopRecording, reserveMeasurement, changeMode, flip, changeFormat
}

/// What the shutter does in each mode.
enum ShutterAction: Equatable, Sendable {
    case photo, startRecording, stopRecording

    var operation: CameraOperation {
        switch self {
        case .photo: return .photo
        case .startRecording: return .startRecording
        case .stopRecording: return .stopRecording
        }
    }
}

/// The one place that decides whether an operation may run. Native controls, the Watch, the
/// gimbal's buttons, hub clients and measurements all go through it.
enum CameraRules {
    static func check(_ op: CameraOperation, _ a: CameraActivity) -> CameraOperationError? {
        switch op {
        case .photo:
            if a.measuring { return .measuring }
            if !a.running { return .notRunning }
            if a.logVideo { return .logBlocksPhotos }
            return nil   // a still during a recording is fine
        case .startRecording:
            if a.measuring { return .measuring }
            if !a.running { return .notRunning }
            if a.recording { return .recording(.startRecording) }
            return nil
        case .stopRecording:
            return a.recording ? nil : .notRecording
        case .reserveMeasurement:
            if a.measuring { return .measurementInProgress }
            if a.recording { return .recording(.reserveMeasurement) }
            if a.photosInFlight > 0 { return .capturingPhoto }
            return nil
        case .changeMode, .flip, .changeFormat:
            return a.recording ? .recording(op) : nil
        }
    }

    /// Photo mode takes a photo; video mode starts or stops recording.
    static func shutterAction(videoMode: Bool, recording: Bool) -> ShutterAction {
        guard videoMode else { return .photo }
        return recording ? .stopRecording : .startRecording
    }
}

// MARK: - Lending the camera to a measurement

/// The camera's side of a height measurement: reserve (synchronously, so nothing can start a
/// capture in between), pause the session, release. Whether the session comes back depends on
/// whether the app still wants the camera at release time, not on what it did at pause time:
/// leaving the camera screen or going to the background during a measurement wins.
struct MeasurementGate: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case free, reserved, paused }

    private(set) var phase: Phase = .free
    /// Counts reservations, so a stale pause can tell that its reservation was released.
    private(set) var ticket = 0

    var isActive: Bool { phase != .free }
    var isPaused: Bool { phase == .paused }

    mutating func reserve(_ activity: CameraActivity) throws {
        var a = activity
        a.measuring = isActive
        if let refusal = CameraRules.check(.reserveMeasurement, a) { throw refusal }
        phase = .reserved
        ticket += 1
    }

    /// Marks the session paused. Returns false if it already was.
    @discardableResult
    mutating func pause() throws -> Bool {
        switch phase {
        case .free: throw CameraOperationError.measurementNotReserved
        case .paused: return false
        case .reserved:
            phase = .paused
            return true
        }
    }

    /// Ends the measurement. True if the capture session should be started again.
    mutating func release(cameraWanted: Bool) -> Bool {
        let wasPaused = phase == .paused
        phase = .free
        return wasPaused && cameraWanted
    }

    /// Whether a start request may run the session now (it waits while the camera is paused).
    var allowsSessionStart: Bool { phase != .paused }
}

// MARK: - Waiting for one completion

/// Hands on a value once; later calls are ignored. Bridges AVFoundation delegate callbacks,
/// timeouts and session shutdown to a single answer.
@MainActor
final class CompletionOnce<Value> {
    private var handler: ((Value) -> Void)?

    init(_ handler: @escaping (Value) -> Void) { self.handler = handler }

    var isDone: Bool { handler == nil }

    func callAsFunction(_ value: Value) {
        guard let h = handler else { return }
        handler = nil
        h(value)
    }
}

/// Starts an operation that reports once through a callback, and waits for that report or
/// for `timeout`, whichever comes first. `start` runs synchronously before any suspension.
@MainActor
func awaitCameraResult<T>(
    timeout: Duration, op: CameraOperation,
    _ start: (@escaping @MainActor (Result<T, CameraOperationError>) -> Void) -> Void
) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let once = CompletionOnce<Result<T, CameraOperationError>> { cont.resume(with: $0.mapError { $0 as Error }) }
        start { once($0) }
        guard !once.isDone else { return }
        Task { @MainActor in
            try? await Task.sleep(for: timeout)
            once(.failure(.timedOut(op)))
        }
    }
}
