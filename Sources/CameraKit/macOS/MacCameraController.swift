#if os(macOS)
import AVFoundation
import Observation

@MainActor
@Observable
public final class CameraController {
    public enum Status: Equatable {
        case idle, running
        case unavailable(String)
    }

    public typealias VideoFormat = CameraVideoFormat
    public static var availableCameras: [AVCaptureDevice] { MacCaptureSession.devices() }
    public var session: AVCaptureSession { hardware.session }
    public private(set) var status: Status = .idle
    public var activeDeviceID: String? { capabilities?.deviceID }
    public var canCapturePhoto: Bool { capabilities?.photo == true }
    public var canRecordVideo: Bool { capabilities?.movie == true }
    public var hasAudio: Bool { capabilities?.audio == true }
    public var liveViewProblem: String? {
        capabilities?.frames == false ? "This camera can't deliver monitoring frames." : nil
    }

    public let frameTap = FrameTap()
    private let privateFrames = FrameTap()
    public var monitorFrames: FrameTap { liveViewEnabled ? frameTap : privateFrames }
    public private(set) var liveViewEnabled = UserDefaults.standard.object(forKey: "liveView") as? Bool ?? true
    public var isRecording: Bool { recording != nil }

    private let hardware: any MacCaptureHardware
    private var capabilities: MacCaptureCapabilities?
    private var monitoring = false
    @ObservationIgnored private(set) var startup: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var photos: [Int64: PhotoCaptureDelegate] = [:]
    private var recording: Recording?

    // A movie can finish saving after the host has already started another session.
    @MainActor
    private final class Recording {
        var delegate: MovieRecordingDelegate?
        var started: ((Result<Void, CameraOperationError>) -> Void)?
        var finished: [(Result<RecordingResult, CameraOperationError>) -> Void] = []

        func complete(_ result: Result<RecordingResult, CameraOperationError>) {
            started?(result.map { _ in () })
            started = nil
            for done in finished { done(result) }
            finished.removeAll()
            delegate = nil
        }
    }

    public convenience init() { self.init(hardware: MacCaptureSession()) }

    init(hardware: any MacCaptureHardware) {
        self.hardware = hardware
        frameTap.allowSharing(liveViewEnabled)
    }

    deinit {
        startup?.cancel()
        hardware.stop()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    public func start() { start(deviceID: nil) }

    /// Select an available camera by uniqueID, or let macOS choose. Stop before changing devices.
    public func start(deviceID: String?, includeAudio: Bool = true) {
        guard startup == nil, status != .running else { return }
        status = .idle
        startup = Task { [weak self, hardware] in
            do {
                let active = try await hardware.start(deviceID: deviceID, includeAudio: includeAudio)
                guard !Task.isCancelled, let self else { return }
                capabilities = active
                status = .running
                updateFrames()
                observeSession()
            } catch {
                guard !Task.isCancelled else { return }
                self?.status = .unavailable(error.localizedDescription)
            }
            self?.startup = nil
        }
    }

    private func observeSession() {
        let center = NotificationCenter.default
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.didStopRunningNotification,
                     AVCaptureDevice.wasDisconnectedNotification] {
            let deviceEvent = name == AVCaptureDevice.wasDisconnectedNotification
            let token = center.addObserver(forName: name, object: deviceEvent ? nil : session, queue: .main) { [weak self] note in
                let reason = (note.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                MainActor.assumeIsolated {
                    guard let self, self.status == .running else { return }
                    if deviceEvent, (note.object as? AVCaptureDevice)?.uniqueID != self.activeDeviceID { return }
                    self.stop()
                    self.status = .unavailable(reason ?? "Camera disconnected or stopped.")
                }
            }
            observers.append(token)
        }
    }

    public func stop() {
        startup?.cancel()
        startup = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if capabilities?.frames == true { hardware.routeFrames(to: nil) }
        if let recording {
            if recording.finished.isEmpty || recording.started != nil { hardware.stopRecording() }
            recording.started?(.failure(.notRunning))
            recording.started = nil
            self.recording = nil
        }
        hardware.stop()
        capabilities = nil
        status = .idle
        frameTap.clear()
        privateFrames.clear()
    }

    public func setMonitoring(_ enabled: Bool) {
        monitoring = enabled
        updateFrames()
    }

    public func setLiveViewEnabled(_ on: Bool) {
        frameTap.allowSharing(on)
        liveViewEnabled = on
        UserDefaults.standard.set(on, forKey: "liveView")
        updateFrames()
    }

    private func updateFrames() {
        guard capabilities?.frames == true else { return }
        hardware.routeFrames(to: liveViewEnabled || monitoring ? monitorFrames : nil)
        privateFrames.clear()
    }

    public func check(_ operation: CameraOperation) -> CameraOperationError? {
        CameraRules.check(operation, CameraActivity(running: status == .running, recording: isRecording,
                                                     photosInFlight: photos.count))
    }

    public func capturePhoto() async throws -> PhotoCaptureResult {
        if let error = check(.photo) { throw error }
        guard canCapturePhoto else { throw CameraOperationError.refused("Photo capture is unavailable.") }
        let settings = AVCapturePhotoSettings()
        let id = settings.uniqueID
        defer { photos[id] = nil }
        return try await awaitCameraResult(timeout: .seconds(15), op: .photo) { done in
            let delegate = PhotoCaptureDelegate { result in Task { @MainActor in done(result) } }
            photos[id] = delegate
            do { try hardware.capturePhoto(settings, delegate: delegate) }
            catch { done(.failure(.notRunning)) }
        }
    }

    public func beginRecording() async throws {
        if let error = check(.startRecording) { throw error }
        guard canRecordVideo else { throw CameraOperationError.refused("Video recording is unavailable.") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(CameraHost.filePrefix)-\(UUID()).mov")
        let movie = Recording()
        let delegate = MovieRecordingDelegate(
            started: { [weak self, weak movie] in
                Task { @MainActor in
                    guard let self, let movie, self.recording === movie, let started = movie.started else { return }
                    movie.started = nil
                    started(.success(()))
                    if !movie.finished.isEmpty { self.hardware.stopRecording() }
                }
            },
            done: { [weak self, weak movie] result in
                Task { @MainActor in
                    guard let movie else { return }
                    if self?.recording === movie { self?.recording = nil }
                    movie.complete(result)
                }
            })
        movie.delegate = delegate
        recording = movie
        do {
            try await awaitCameraResult(timeout: .seconds(10), op: .startRecording) { done in
                movie.started = done
                do { try hardware.record(to: url, delegate: delegate) }
                catch { done(.failure(.notRunning)) }
            }
        } catch {
            if recording === movie { stop() }
            throw error
        }
    }

    public func finishRecording() async throws -> RecordingResult {
        guard let movie = recording else { throw CameraOperationError.notRecording }
        defer { withExtendedLifetime(movie) {} }
        do {
            return try await awaitCameraResult(timeout: .seconds(60), op: .stopRecording) { done in
                movie.finished.append(done)
                if movie.started == nil, movie.finished.count == 1 { hardware.stopRecording() }
            }
        } catch {
            if recording === movie { stop() }
            throw error
        }
    }
}
#endif
