#if os(macOS)
import AVFoundation

/// An explicit choice must never silently switch to a different camera.
enum MacCameraSelection {
    static func resolve(_ requested: String?, preferred: String?, available: [String]) -> String? {
        if let requested { return available.contains(requested) ? requested : nil }
        if let preferred, available.contains(preferred) { return preferred }
        return available.first
    }
}

struct MacCaptureCapabilities {
    let deviceID: String
    let photo: Bool
    let movie: Bool
    let audio: Bool
    let frames: Bool
}

@MainActor
protocol MacCaptureHardware: AnyObject {
    var session: AVCaptureSession { get }
    func start(deviceID: String?, includeAudio: Bool) async throws -> MacCaptureCapabilities
    nonisolated func stop()
    func routeFrames(to tap: FrameTap?)
    func capturePhoto(_ settings: AVCapturePhotoSettings, delegate: PhotoCaptureDelegate) throws
    func record(to url: URL, delegate: MovieRecordingDelegate) throws
    func stopRecording()
}

// Session mutations run on queue. The controller attaches delegates and issues captures
// only between the start acknowledgement and the next queued teardown.
final class MacCaptureSession: @unchecked Sendable {
    let session = AVCaptureSession()
    private let photos = AVCapturePhotoOutput()
    private let movies = AVCaptureMovieFileOutput()
    private let frames = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camerakit.mac.session")

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    @MainActor
    func start(deviceID: String?, includeAudio: Bool) async throws -> MacCaptureCapabilities {
        try Task.checkCancellation()
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw CameraOperationError.refused("Camera access is off. Allow access in System Settings.")
        }
        try Task.checkCancellation()
        var audio = false
        if includeAudio { audio = await AVCaptureDevice.requestAccess(for: .audio) }
        try Task.checkCancellation()
        let useAudio = audio
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let devices = Self.devices()
                    let id = MacCameraSelection.resolve(deviceID, preferred: AVCaptureDevice.systemPreferredCamera?.uniqueID,
                                                        available: devices.map(\.uniqueID))
                    guard let camera = devices.first(where: { $0.uniqueID == id }) else {
                        throw CameraOperationError.refused("The requested camera is unavailable.")
                    }
                    try configure(camera, audio: useAudio)
                    session.startRunning()
                    guard session.isRunning, camera.isConnected else {
                        throw CameraOperationError.refused("The camera couldn't start.")
                    }
                    continuation.resume(returning: MacCaptureCapabilities(
                        deviceID: camera.uniqueID,
                        photo: photos.connection(with: .video)?.isActive == true,
                        movie: movies.connection(with: .video)?.isActive == true,
                        audio: movies.connection(with: .audio)?.isActive == true,
                        frames: frames.connection(with: .video)?.isActive == true))
                } catch {
                    tearDown()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // The serial queue orders configuration, startup and teardown, including a quick stop/restart.
    private func configure(_ camera: AVCaptureDevice, audio: Bool) throws {
        let video = try AVCaptureDeviceInput(device: camera)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(video) else { throw CameraOperationError.refused("Can't attach this camera.") }
        session.addInput(video)
        if audio, let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInput(input)
        }
        frames.alwaysDiscardsLateVideoFrames = true
        for output in [frames, photos, movies] as [AVCaptureOutput] where session.canAddOutput(output) {
            session.addOutput(output)
        }
    }

    func stop() {
        queue.async { [self] in tearDown() }
    }

    private func tearDown() {
        frames.setSampleBufferDelegate(nil, queue: nil)
        session.stopRunning()
        session.beginConfiguration()
        for output in session.outputs { session.removeOutput(output) }
        for input in session.inputs { session.removeInput(input) }
        session.commitConfiguration()
    }

    func routeFrames(to tap: FrameTap?) {
        let previous = frames.sampleBufferDelegate as? FrameTap
        guard previous !== tap else { return }
        frames.setSampleBufferDelegate(tap, queue: tap?.queue)
        // Discard any last buffer already in flight on the old delegate queue.
        if let previous { previous.queue.async { previous.clear() } }
    }

    func capturePhoto(_ settings: AVCapturePhotoSettings, delegate: PhotoCaptureDelegate) throws {
        guard session.isRunning, photos.connection(with: .video)?.isActive == true else {
            throw CameraOperationError.notRunning
        }
        photos.capturePhoto(with: settings, delegate: delegate)
    }

    func record(to url: URL, delegate: MovieRecordingDelegate) throws {
        guard session.isRunning, movies.connection(with: .video)?.isActive == true else {
            throw CameraOperationError.notRunning
        }
        movies.startRecording(to: url, recordingDelegate: delegate)
    }

    func stopRecording() { movies.stopRecording() }
}

extension MacCaptureSession: MacCaptureHardware {}
#endif
