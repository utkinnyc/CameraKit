#if os(macOS)
import AVFoundation
import XCTest
@testable import CameraKit

@MainActor
final class MacCaptureTests: XCTestCase {
    private final class Hardware: MacCaptureHardware {
        let session = AVCaptureSession()
        var active = MacCaptureCapabilities(deviceID: "usb", photo: true, movie: true, audio: false, frames: true)
        var open: (() async throws -> Void)?
        var selected: String?
        var audioRequested = false
        var tap: FrameTap?
        var startMovie: ((URL, MovieRecordingDelegate) -> Void)?
        var endMovie: (() -> Void)?
        var photoRequests = 0

        func start(deviceID: String?, includeAudio: Bool) async throws -> MacCaptureCapabilities {
            selected = deviceID
            audioRequested = includeAudio
            try await open?()
            return active
        }

        nonisolated func stop() {}
        func routeFrames(to tap: FrameTap?) { self.tap = tap }
        func capturePhoto(_ settings: AVCapturePhotoSettings, delegate: PhotoCaptureDelegate) { photoRequests += 1 }
        func record(to url: URL, delegate: MovieRecordingDelegate) { startMovie?(url, delegate) }
        func stopRecording() { endMovie?() }
    }

    func testSelectionRespectsExplicitChoiceAndUsesPreferenceOnlyForAutomaticSelection() {
        let ids = ["built-in", "usb", "continuity"]
        XCTAssertEqual(MacCameraSelection.resolve("usb", preferred: "built-in", available: ids), "usb")
        XCTAssertNil(MacCameraSelection.resolve("missing", preferred: "built-in", available: ids))
        XCTAssertEqual(MacCameraSelection.resolve(nil, preferred: "continuity", available: ids), "continuity")
        XCTAssertEqual(MacCameraSelection.resolve(nil, preferred: "missing", available: ids), "built-in")
        XCTAssertNil(MacCameraSelection.resolve(nil, preferred: nil, available: []))
    }

    func testSelectedCameraMonitoringPrivacyAndUnexpectedStop() async {
        let old = UserDefaults.standard.object(forKey: "liveView")
        defer { UserDefaults.standard.set(old, forKey: "liveView") }
        let hardware = Hardware()
        let camera = CameraController(hardware: hardware)
        camera.setLiveViewEnabled(false)
        camera.start(deviceID: "usb", includeAudio: false)
        await camera.startup?.value
        XCTAssertEqual(camera.status, .running)
        XCTAssertEqual(hardware.selected, "usb")
        XCTAssertEqual(camera.activeDeviceID, "usb")
        XCTAssertFalse(hardware.audioRequested)
        XCTAssertFalse(camera.hasAudio)
        XCTAssertNil(hardware.tap)
        camera.setMonitoring(true)
        XCTAssertTrue(hardware.tap === camera.monitorFrames)
        XCTAssertFalse(hardware.tap === camera.frameTap)
        camera.setLiveViewEnabled(true)
        XCTAssertTrue(hardware.tap === camera.frameTap)
        camera.setLiveViewEnabled(false)
        XCTAssertFalse(hardware.tap === camera.frameTap)
        camera.setMonitoring(false)
        XCTAssertNil(hardware.tap)
        camera.setMonitoring(true)
        NotificationCenter.default.post(name: AVCaptureSession.didStopRunningNotification, object: camera.session)
        guard case .unavailable = camera.status else { return XCTFail("Camera should have stopped") }
        XCTAssertNil(hardware.tap)
        XCTAssertNil(camera.activeDeviceID)
        XCTAssertFalse(camera.canRecordVideo)
    }

    func testStopDuringPermissionPromptCannotReviveAnOldSession() async {
        let hardware = Hardware()
        let camera = CameraController(hardware: hardware)
        let waiting = expectation(description: "waiting for access")
        var grant: CheckedContinuation<Void, Never>?
        hardware.open = {
            await withCheckedContinuation { grant = $0; waiting.fulfill() }
        }
        camera.start()
        let old = camera.startup
        await fulfillment(of: [waiting], timeout: 2)
        camera.stop()
        hardware.open = { throw CameraOperationError.refused("Denied") }
        camera.start()
        await camera.startup?.value
        grant?.resume()
        await old?.value
        XCTAssertEqual(camera.status, .unavailable("Denied"))
        XCTAssertNil(hardware.tap)
        XCTAssertNil(camera.activeDeviceID)
    }

    func testHardwareRejectsCaptureAfterLosingTheSession() {
        let hardware = MacCaptureSession()
        let photo = PhotoCaptureDelegate { _ in XCTFail("No photo should be delivered") }
        let movie = MovieRecordingDelegate(started: { XCTFail("No recording should start") },
                                           done: { _ in XCTFail("No movie should be delivered") })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        XCTAssertThrowsError(try hardware.capturePhoto(AVCapturePhotoSettings(), delegate: photo)) {
            XCTAssertEqual($0 as? CameraOperationError, .notRunning)
        }
        XCTAssertThrowsError(try hardware.record(to: url, delegate: movie)) {
            XCTAssertEqual($0 as? CameraOperationError, .notRunning)
        }
    }

    func testUnavailableOutputsAreRefusedBeforeIssuingHardwareCommands() async {
        let hardware = Hardware()
        hardware.active = MacCaptureCapabilities(deviceID: "usb", photo: false, movie: false, audio: false, frames: false)
        let camera = CameraController(hardware: hardware)
        XCTAssertEqual(camera.check(.photo), .notRunning)
        camera.start()
        await camera.startup?.value
        XCTAssertNotNil(camera.liveViewProblem)
        XCTAssertNil(hardware.tap)
        do {
            _ = try await camera.capturePhoto()
            XCTFail("Photo should be refused")
        } catch { guard case CameraOperationError.refused = error else { return XCTFail("\(error)") } }
        XCTAssertEqual(hardware.photoRequests, 0)
        do {
            try await camera.beginRecording()
            XCTFail("Recording should be refused")
        } catch { guard case CameraOperationError.refused = error else { return XCTFail("\(error)") } }
        XCTAssertFalse(camera.isRecording)
    }

    func testShutdownWhileFinishingPreservesTheFileResult() async throws {
        let hardware = Hardware()
        let camera = CameraController(hardware: hardware)
        camera.start()
        await camera.startup?.value
        let output = AVCaptureMovieFileOutput()
        let stopping = expectation(description: "file output is finishing")
        var complete: (() -> Void)?
        hardware.startMovie = { url, delegate in
            delegate.fileOutput(output, didStartRecordingTo: url, from: [])
            complete = {
                delegate.fileOutput(output, didFinishRecordingTo: url, from: [],
                                    error: NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "disk"]))
            }
        }
        hardware.endMovie = { stopping.fulfill() }
        try await camera.beginRecording()
        let finish = Task { try await camera.finishRecording() }
        await fulfillment(of: [stopping], timeout: 2)
        camera.stop()
        XCTAssertFalse(camera.isRecording)
        camera.start()
        await camera.startup?.value
        let previousCompletion = complete
        try await camera.beginRecording()
        previousCompletion?()
        do {
            _ = try await finish.value
            XCTFail("The file error should survive shutdown")
        } catch { XCTAssertEqual(error as? CameraOperationError, .recordingFailed("disk")) }
        XCTAssertTrue(camera.isRecording, "The previous completion must leave the new movie alone")
        XCTAssertEqual(camera.status, .running)
        hardware.endMovie = nil
        camera.stop()
    }

    func testRecordingWaitsForDelegateAndRecoversFromFileFailure() async throws {
        let hardware = Hardware()
        let camera = CameraController(hardware: hardware)
        camera.start()
        await camera.startup?.value
        let output = AVCaptureMovieFileOutput()
        hardware.startMovie = { [weak hardware] url, delegate in
            delegate.fileOutput(output, didStartRecordingTo: url, from: [])
            hardware?.endMovie = {
                delegate.fileOutput(output, didFinishRecordingTo: url, from: [],
                                    error: NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "disk"]))
            }
        }
        try await camera.beginRecording()
        XCTAssertTrue(camera.isRecording)
        XCTAssertEqual(camera.check(.startRecording), .recording(.startRecording))
        do {
            _ = try await camera.finishRecording()
            XCTFail("The failed output should be reported")
        } catch { XCTAssertEqual(error as? CameraOperationError, .recordingFailed("disk")) }
        XCTAssertFalse(camera.isRecording)
        XCTAssertEqual(camera.check(.stopRecording), .notRecording)
        XCTAssertNil(camera.check(.startRecording))
    }
}
#endif
