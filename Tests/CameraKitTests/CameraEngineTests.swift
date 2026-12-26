import AVFoundation
import XCTest
@testable import CameraKit

/// The Camera Engine's shared rules and results, without a camera: what may run when, what a
/// capture reports, and how a measurement borrows the camera.
@MainActor
final class CameraEngineTests: XCTestCase {
    private func activity(running: Bool = true, recording: Bool = false, photos: Int = 0, measuring: Bool = false) -> CameraActivity {
        CameraActivity(running: running, recording: recording, photosInFlight: photos, measuring: measuring)
    }

    // MARK: Rules

    func testShutterDoesWhatTheModeSays() {
        XCTAssertEqual(CameraRules.shutterAction(videoMode: false, recording: false), .photo)
        XCTAssertEqual(CameraRules.shutterAction(videoMode: false, recording: true), .photo)
        XCTAssertEqual(CameraRules.shutterAction(videoMode: true, recording: false), .startRecording)
        XCTAssertEqual(CameraRules.shutterAction(videoMode: true, recording: true), .stopRecording)
    }

    func testCapturesNeedARunningCameraThatIsntMeasuring() {
        XCTAssertNil(CameraRules.check(.photo, activity()))
        XCTAssertNil(CameraRules.check(.photo, activity(recording: true)), "a still during a recording is allowed")
        XCTAssertEqual(CameraRules.check(.photo, activity(running: false)), .notRunning)
        XCTAssertEqual(CameraRules.check(.photo, activity(running: false, measuring: true)), .measuring)
        XCTAssertNil(CameraRules.check(.startRecording, activity()))
        XCTAssertEqual(CameraRules.check(.startRecording, activity(recording: true)), .recording(.startRecording))
        XCTAssertEqual(CameraRules.check(.startRecording, activity(measuring: true)), .measuring)
        XCTAssertEqual(CameraRules.check(.stopRecording, activity()), .notRecording)
        XCTAssertNil(CameraRules.check(.stopRecording, activity(recording: true)))
    }

    func testRecordingBlocksModeFlipAndFormatWithTheirOwnMessages() {
        for op in [CameraOperation.changeMode, .flip, .changeFormat] {
            XCTAssertNil(CameraRules.check(op, activity()))
            XCTAssertEqual(CameraRules.check(op, activity(recording: true)), .recording(op))
        }
        XCTAssertEqual(CameraOperationError.recording(.changeMode).localizedDescription, "Stop the recording before changing mode.")
        XCTAssertEqual(CameraOperationError.recording(.flip).localizedDescription, "Can't switch cameras while recording.")
        XCTAssertEqual(CameraOperationError.recording(.changeFormat).localizedDescription, "Stop the recording before changing the format.")
    }

    // MARK: Measurement gate

    func testReserveRefusesARecordingAPhotoOrASecondMeasurement() {
        var gate = MeasurementGate()
        XCTAssertThrowsError(try gate.reserve(activity(recording: true))) {
            XCTAssertEqual($0 as? CameraOperationError, .recording(.reserveMeasurement))
        }
        XCTAssertThrowsError(try gate.reserve(activity(photos: 1))) {
            XCTAssertEqual($0 as? CameraOperationError, .capturingPhoto)
        }
        XCTAssertFalse(gate.isActive)
        XCTAssertNoThrow(try gate.reserve(activity(running: false)), "a stopped camera can be lent")
        XCTAssertThrowsError(try gate.reserve(activity())) {
            XCTAssertEqual($0 as? CameraOperationError, .measurementInProgress)
        }
    }

    func testPauseNeedsAReservationAndHappensOnce() throws {
        var gate = MeasurementGate()
        XCTAssertThrowsError(try gate.pause())
        try gate.reserve(activity())
        XCTAssertTrue(gate.allowsSessionStart)
        XCTAssertTrue(try gate.pause())
        XCTAssertFalse(try gate.pause())
        XCTAssertFalse(gate.allowsSessionStart, "a start request waits for the release")
    }

    func testReleaseRestartsOnlyAPausedCameraThatIsStillWanted() throws {
        var gate = MeasurementGate()
        try gate.reserve(activity())
        XCTAssertFalse(gate.release(cameraWanted: true), "never paused: nothing to restore")

        try gate.reserve(activity())
        try gate.pause()
        XCTAssertTrue(gate.release(cameraWanted: true))
        XCTAssertFalse(gate.isActive)

        try gate.reserve(activity())
        try gate.pause()
        XCTAssertFalse(gate.release(cameraWanted: false), "left the camera screen or the app meanwhile")
    }

    func testEachReservationGetsANewTicket() throws {
        var gate = MeasurementGate()
        try gate.reserve(activity())
        let first = gate.ticket
        _ = gate.release(cameraWanted: true)
        try gate.reserve(activity())
        XCTAssertNotEqual(gate.ticket, first)
    }

    // MARK: Results

    func testSaveOutcomesKeepTheMessagesTheAppShows() {
        XCTAssertEqual(MediaSaveOutcome.saved.message(.photo), "Photo saved")
        XCTAssertEqual(MediaSaveOutcome.photosAccessOff.message(.photo), "Photo taken, but Photos access is off")
        XCTAssertEqual(MediaSaveOutcome.failed("disk").message(.video), "Couldn't save video: disk")
        XCTAssertEqual(MediaSaveOutcome.photosAccessOff.message(.video), "Video recorded, but Photos access is off")
    }

    func testACaptureFailureIsNotASaveFailure() async {
        let failed = await PhotoCaptureDelegate.finish(data: nil, error: NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "sensor"]),
                                                       save: { _ in XCTFail("nothing to save"); return .saved })
        guard case .failure(.captureFailed(let why)) = failed else { return XCTFail("\(failed)") }
        XCTAssertEqual(why, "sensor")

        let denied = await PhotoCaptureDelegate.finish(data: Data([1, 2, 3]), error: nil, save: { _ in .photosAccessOff })
        guard case .success(let photo) = denied else { return XCTFail("\(denied)") }
        XCTAssertEqual(photo.data, Data([1, 2, 3]), "the photo was taken; only the save failed")
        XCTAssertEqual(photo.save, .photosAccessOff)
        XCTAssertFalse(photo.save.isSaved)
    }

    func testDurationComesFromTheMediaBeforePhotosMovesIt() async throws {
        // A short PCM track gives AVFoundation an exact duration without a camera or codec.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("duration-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2000))
        samples.frameLength = 2000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: samples)
        let result = await MovieRecordingDelegate.finish(url: url, error: nil) { file in
            try? FileManager.default.removeItem(at: file)
            return .saved
        }
        let video = try result.get()
        XCTAssertEqual(try XCTUnwrap(video.seconds), 0.25, accuracy: 0.001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testARecordingThatStoppedEarlyButPlaysIsKept() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("engine-test-\(UUID()).mov")
        let full = NSError(domain: AVFoundationErrorDomain, code: -11807,
                           userInfo: [AVErrorRecordingSuccessfullyFinishedKey: true, NSLocalizedDescriptionKey: "disk full"])
        let kept = await MovieRecordingDelegate.finish(url: url, error: full, save: { _ in .saved })
        guard case .success(let r) = kept else { return XCTFail("\(kept)") }
        XCTAssertEqual(r.save, .saved)
        XCTAssertEqual(r.endedEarly, "disk full")

        let broken = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSLocalizedDescriptionKey: "broken"])
        let lost = await MovieRecordingDelegate.finish(url: url, error: broken, save: { _ in XCTFail("no file to save"); return .saved })
        XCTAssertEqual(lost.map { _ in true }, .failure(.recordingFailed("broken")))
    }

    // MARK: Waiting for one answer

    func testCompletionOnceAnswersOnce() {
        var got: [Int] = []
        let once = CompletionOnce<Int> { got.append($0) }
        once(1)
        once(2)
        XCTAssertEqual(got, [1])
        XCTAssertTrue(once.isDone)
    }

    func testAwaitReturnsAnImmediateRefusal() async {
        do {
            let _: Int = try await awaitCameraResult(timeout: .seconds(5), op: .photo) { $0(.failure(.notRunning)) }
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error as? CameraOperationError, .notRunning)
        }
    }

    func testAwaitTakesTheFirstOfLateAnswerAndTimeout() async throws {
        var deliver: ((Result<Int, CameraOperationError>) -> Void)?
        let value: Int = try await awaitCameraResult(timeout: .seconds(5), op: .photo) { done in
            deliver = done
            Task { @MainActor in deliver?(.success(7)) }
        }
        XCTAssertEqual(value, 7)

        do {
            let _: Int = try await awaitCameraResult(timeout: .milliseconds(50), op: .photo) { _ in }
            XCTFail("should time out")
        } catch {
            XCTAssertEqual(error as? CameraOperationError, .timedOut(.photo))
        }
    }

#if os(iOS)
    // MARK: The controller (no capture session runs in tests)

    func testControllerLendsTheCameraAndRefusesCapturesMeanwhile() async throws {
        let camera = CameraController()
        try camera.reserveForMeasurement()
        XCTAssertTrue(camera.isMeasuring)
        XCTAssertThrowsError(try camera.reserveForMeasurement()) {
            XCTAssertEqual($0 as? CameraOperationError, .measurementInProgress)
        }
        do {
            _ = try await camera.capturePhoto()
            XCTFail("a measurement holds the camera")
        } catch {
            XCTAssertEqual(error as? CameraOperationError, .measuring)
        }
        XCTAssertEqual(camera.check(.startRecording), .measuring)
        camera.shutterPressed()   // refused with a toast, never a capture
        XCTAssertFalse(camera.isRecording)

        try await camera.pauseForMeasurement()
        try await camera.pauseForMeasurement()   // twice is harmless
        camera.releaseMeasurement()
        XCTAssertFalse(camera.isMeasuring)
        XCTAssertFalse(camera.wantsRunning, "nobody asked for the camera, so release doesn't start it")
        camera.releaseMeasurement()   // twice is harmless
    }

    func testPauseWithoutReservationThrows() async {
        let camera = CameraController()
        do {
            try await camera.pauseForMeasurement()
            XCTFail("should throw")
        } catch {
            XCTAssertEqual(error as? CameraOperationError, .measurementNotReserved)
        }
    }

    func testStopDuringAMeasurementKeepsTheCameraStoppedAfterIt() async throws {
        let camera = CameraController()
        camera.start()
        XCTAssertTrue(camera.wantsRunning)
        try camera.reserveForMeasurement()
        try await camera.pauseForMeasurement()
        camera.stop()   // the app went to the background
        camera.releaseMeasurement()
        XCTAssertFalse(camera.wantsRunning)
        XCTAssertNotEqual(camera.status, .running)
    }
#endif
}
