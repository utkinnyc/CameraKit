import AVFoundation
import XCTest
@testable import CameraKit

/// Audio and workflow pieces that don't need a microphone or a camera: levels, inputs, the
/// session plan, the route freeze, saved settings, storage maths and take metadata.
@MainActor
final class CameraAudioMetadataTests: XCTestCase {

    // MARK: Levels

    func testDecibelConversion() {
        XCTAssertEqual(AudioLevel.dbfs(linear: 1), 0, accuracy: 0.001)
        XCTAssertEqual(AudioLevel.dbfs(linear: 0.5), -6.02, accuracy: 0.01)
        XCTAssertEqual(AudioLevel.dbfs(linear: 0), AudioLevel.floor)
        XCTAssertEqual(AudioLevel.dbfs(linear: -1), AudioLevel.floor)
        XCTAssertEqual(AudioLevel.linear(dbfs: -6.0206), 0.5, accuracy: 0.001)
        XCTAssertEqual(AudioLevel.linear(dbfs: -200), 0)
        XCTAssertEqual(AudioLevel.clamp(-.infinity), AudioLevel.floor, "silence must stay JSON-safe")
        XCTAssertEqual(AudioLevel.clamp(.nan), AudioLevel.floor)
        XCTAssertEqual(AudioLevel.clamp(3), 0, "nothing reads above full scale")
        XCTAssertEqual(AudioLevel.rounded(-12.345), -12.3)
    }

    func testPeakHoldHoldsThenDecays() {
        var hold = PeakHold(holdSeconds: 1.5, decayPerSecond: 20)
        XCTAssertEqual(hold.update(peak: -10, at: 0), -10)
        XCTAssertEqual(hold.update(peak: -30, at: 1), -10, "held for 1.5 s")
        XCTAssertEqual(hold.level(at: 2.5), -30, accuracy: 0.001, "then falls 20 dB/s")
        XCTAssertEqual(hold.update(peak: -40, at: 2.0), -20, accuracy: 0.001)
        XCTAssertEqual(hold.level(at: 2.5), -30, accuracy: 0.001, "the decay carries on smoothly after a quieter reading")
        XCTAssertEqual(hold.update(peak: -5, at: 3), -5, "a louder peak resets the hold")
        XCTAssertEqual(hold.level(at: 100), AudioLevel.floor, "never below the floor")
    }

    func testMeterCountsEachClipOnce() {
        var m = AudioMeter()
        m.ingest(average: [-20, -22], peak: [-6, -7], at: 0)
        XCTAssertEqual(m.channels.count, 2)
        XCTAssertFalse(m.clipped)
        m.ingest(average: [-3, -3], peak: [-0.2, -9], at: 0.1)
        m.ingest(average: [-3, -3], peak: [-0.1, -9], at: 0.2)
        XCTAssertEqual(m.clipCount, 1, "a clip lasting several readings counts once")
        m.ingest(average: [-20, -20], peak: [-10, -10], at: 0.3)
        m.ingest(average: [-3, -3], peak: [-12, 0], at: 0.4)
        XCTAssertEqual(m.clipCount, 2)
        XCTAssertEqual(m.lastClipAt, 0.4)
        let json = m.json(at: 0.4)
        XCTAssertEqual(json[0]["peak_hold_dbfs"] as? Double, -0.1)
        m.resetClips()
        XCTAssertFalse(m.clipped)
        m.ingest(average: [-50], peak: [-40], at: 1)
        XCTAssertEqual(m.channels.count, 1, "a channel-count change (mono ↔ stereo) restarts the meters")
    }

#if os(iOS)
    // MARK: Inputs

    func testPortTypesMapToKinds() {
        XCTAssertEqual(AudioInputKind(port: .builtInMic), .builtIn)
        XCTAssertEqual(AudioInputKind(port: .headsetMic), .wired)
        XCTAssertEqual(AudioInputKind(port: .usbAudio), .wired)
        XCTAssertEqual(AudioInputKind(port: .lineIn), .wired)
        XCTAssertEqual(AudioInputKind(port: .bluetoothHFP), .bluetooth)
        XCTAssertEqual(AudioInputKind(port: .continuityMicrophone), .continuity)
        XCTAssertEqual(AudioInputKind(port: .carAudio), .other)
    }

    private let inputs = [
        AudioInputInfo(uid: "Built-In Microphone", name: "iPhone Microphone", kind: .builtIn, supportsStereoPattern: true),
        AudioInputInfo(uid: "USB-1", name: "RØDE VideoMic", kind: .wired),
    ]

    func testInputChoicesParse() throws {
        XCTAssertEqual(try AudioInputPreference.parse("auto", available: inputs), .automatic)
        XCTAssertEqual(try AudioInputPreference.parse("", available: inputs), .automatic)
        XCTAssertEqual(try AudioInputPreference.parse("bluetooth", available: inputs), AudioInputPreference(kind: .bluetooth))
        XCTAssertEqual(try AudioInputPreference.parse("AirPods", available: inputs), AudioInputPreference(kind: .bluetooth))
        XCTAssertEqual(try AudioInputPreference.parse("USB-1", available: inputs), AudioInputPreference(kind: .wired, uid: "USB-1"))
        XCTAssertThrowsError(try AudioInputPreference.parse("toaster", available: inputs)) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("toaster") && text.contains("USB-1"), "the error lists what can be chosen: \(text)")
        }
        XCTAssertEqual(AudioInputPreference(kind: .wired, uid: "USB-1").text, "USB-1")
        XCTAssertEqual(AudioInputPreference(kind: .builtIn).text, "built_in")
        XCTAssertEqual(AudioInputPreference.automatic.text, "auto")
    }

    func testInputChoicesResolveAgainstWhatIsConnected() {
        XCTAssertEqual(AudioInputResolution.resolve(.automatic, available: inputs), .system)
        XCTAssertEqual(AudioInputResolution.resolve(AudioInputPreference(kind: .wired), available: inputs), .port(inputs[1]))
        XCTAssertEqual(AudioInputResolution.resolve(AudioInputPreference(kind: .wired, uid: "gone"), available: inputs), .port(inputs[1]),
                       "a remembered port that's gone falls back to another of the same kind")
        guard case .unavailable(let why) = AudioInputResolution.resolve(AudioInputPreference(kind: .bluetooth), available: inputs) else {
            return XCTFail("no Bluetooth mic is connected")
        }
        XCTAssertTrue(why.contains("Bluetooth"))
    }

    // MARK: Session plan and route freeze

    func testSessionPlanFollowsTheInputChoice() {
        let plain = AudioSessionPlan.derive(AudioPrefs(), highQualityBluetoothSupported: true)
        XCTAssertEqual(plain.mode, .videoRecording)
        XCTAssertEqual(plain.category, .playAndRecord)
        XCTAssertFalse(plain.options.contains(.allowBluetoothHFP), "Bluetooth mics don't take over unless chosen")
        XCTAssertTrue(plain.options.isSuperset(of: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]))

        var bt = AudioPrefs()
        bt.input = AudioInputPreference(kind: .bluetooth)
        let hq = AudioSessionPlan.derive(bt, highQualityBluetoothSupported: true)
        XCTAssertTrue(hq.allowBluetoothInput)
        XCTAssertTrue(hq.bluetoothHighQuality)
        XCTAssertEqual(hq.mode, .default, "full-bandwidth Bluetooth works only with the default mode")
        XCTAssertTrue(hq.options.contains(.allowBluetoothHFP))

        let oldOS = AudioSessionPlan.derive(bt, highQualityBluetoothSupported: false)
        XCTAssertFalse(oldOS.bluetoothHighQuality)
        XCTAssertEqual(oldOS.mode, .videoRecording)

        bt.bluetoothHighQuality = false
        XCTAssertEqual(AudioSessionPlan.derive(bt, highQualityBluetoothSupported: true).mode, .videoRecording)
    }

    func testRouteIsFrozenWhileRecordingButGainIsNot() {
        for change in [AudioChange.input, .stereo, .bluetoothQuality, .gain] {
            XCTAssertNil(AudioRouteRules.check(change, recording: false))
        }
        XCTAssertEqual(AudioRouteRules.check(.input, recording: true), .routeFrozen)
        XCTAssertEqual(AudioRouteRules.check(.stereo, recording: true), .routeFrozen)
        XCTAssertEqual(AudioRouteRules.check(.bluetoothQuality, recording: true), .routeFrozen)
        XCTAssertNil(AudioRouteRules.check(.gain, recording: true))
        XCTAssertTrue(CameraAudioError.routeFrozen.localizedDescription.hasPrefix("Stop the recording"))
    }

    func testTheAudioOwnerRefusesRouteChangesDuringATake() throws {
        let audio = CameraAudio(store: nil)
        audio.recordingWillStart()
        for change in [{ try audio.setInput("built_in") }, { try audio.setStereo(true) }, { try audio.setBluetoothHighQuality(false) }] {
            XCTAssertThrowsError(try change()) { XCTAssertEqual($0 as? CameraAudioError, .routeFrozen) }
        }
        XCTAssertThrowsError(try audio.setGain(0.5)) { error in
            XCTAssertNotEqual(error as? CameraAudioError, .routeFrozen, "the gain isn't part of the route")
        }
        XCTAssertEqual(audio.prefs, AudioPrefs(), "a refused change leaves the choices alone")
        audio.recordingDidStop()
        XCTAssertThrowsError(try audio.setInput("toaster")) { error in
            guard case .unknownInput = error as? CameraAudioError else { return XCTFail("after the take the choice is checked, not frozen: \(error)") }
        }
    }

    func testStereoPrefersThePolarPatternAndOnlyOnBuiltInMics() {
        XCTAssertEqual(StereoDecision.choose(want: false, inputKind: .builtIn, captureSupportsStereo: true, dataSourceSupportsStereo: true), .off)
        XCTAssertEqual(StereoDecision.choose(want: true, inputKind: .builtIn, captureSupportsStereo: true, dataSourceSupportsStereo: true), .on(.capture),
                       "the capture input's stereo mode comes first: it is what reaches the recording")
        XCTAssertEqual(StereoDecision.choose(want: true, inputKind: .builtIn, captureSupportsStereo: false, dataSourceSupportsStereo: true), .on(.audioSession))
        guard case .unavailable = StereoDecision.choose(want: true, inputKind: .builtIn, captureSupportsStereo: false, dataSourceSupportsStereo: false),
              case .unavailable(let why) = StereoDecision.choose(want: true, inputKind: .wired, captureSupportsStereo: true, dataSourceSupportsStereo: true)
        else { return XCTFail("stereo needs a capable built-in mic") }
        XCTAssertTrue(why.contains("wired"))
    }

    func testStereoImageFollowsHowThePhoneIsHeld() {
        XCTAssertEqual(StereoOrientation.from(captureAngle: 90, previewAngle: 90), .portrait)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 0, previewAngle: 90), .landscapeRight)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 180, previewAngle: 90), .landscapeLeft)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 270, previewAngle: 90), .portraitUpsideDown)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 270, previewAngle: 0), .landscapeRight, "front camera reports 0° in portrait")
    }

    func testStereoWithARotatingPreview() {
        XCTAssertEqual(StereoOrientation.from(captureAngle: 180, previewAngle: 180, interfaceAngle: 90), .landscapeLeft)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 0, previewAngle: 0, interfaceAngle: -90), .landscapeRight)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 270, previewAngle: 270, interfaceAngle: -90), .landscapeRight)
        XCTAssertEqual(StereoOrientation.from(captureAngle: 90, previewAngle: 180, interfaceAngle: 90), .portrait)
    }

    // MARK: Saved settings

    private func sampleDocument() -> CameraSettingsDocument {
        var doc = CameraSettingsDocument()
        doc.mode = "video"
        doc.facing = "front"
        doc.zoom = 2
        doc.videoFormat = "4K 30"
        doc.stabilization = true
        doc.whiteBalance = .init(mode: "manual", kelvin: 3200, tint: 4)
        var audio = AudioPrefs()
        audio.input = AudioInputPreference(kind: .wired, uid: "USB-1")
        audio.gain = 0.6
        audio.stereo = true
        doc.audio = audio
        return doc
    }

    func testSettingsDocumentRoundTrips() throws {
        let doc = sampleDocument()
        let data = try XCTUnwrap(doc.encoded())
        XCTAssertEqual(CameraSettingsDocument.decode(data), doc)
    }

    func testSettingsDocumentNeverCarriesSceneSettings() throws {
        let data = try XCTUnwrap(sampleDocument().encoded())
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        func keys(_ any: Any) -> Set<String> {
            guard let o = any as? [String: Any] else { return (any as? [Any])?.reduce(into: Set()) { $0.formUnion(keys($1)) } ?? [] }
            return o.reduce(into: Set(o.keys)) { $0.formUnion(keys($1.value)) }
        }
        XCTAssertTrue(keys(object).isDisjoint(with: CameraSettingsDocument.excludedKeys), "found \(keys(object).intersection(CameraSettingsDocument.excludedKeys))")
        XCTAssertEqual(object["version"] as? Int, CameraSettingsDocument.currentVersion)
    }

    func testSettingsDocumentVersioning() {
        XCTAssertNil(CameraSettingsDocument.decode(Data(#"{"version": 99, "mode": "photo"}"#.utf8)), "a newer app's document is ignored")
        XCTAssertNil(CameraSettingsDocument.decode(Data("not json".utf8)))
        let legacy = CameraSettingsDocument.decode(Data(#"{"mode": "photo", "zoom": 0.5, "unknown_key": 1}"#.utf8))
        XCTAssertEqual(legacy?.mode, "photo", "a document without a version is read as the first version")
        XCTAssertEqual(legacy?.version, CameraSettingsDocument.currentVersion)
        XCTAssertEqual(legacy?.zoom, 0.5)
        let partialAudio = CameraSettingsDocument.decode(Data(#"{"version": 1, "audio": {"stereo": true}}"#.utf8))
        XCTAssertEqual(partialAudio?.audio, AudioPrefs(input: .automatic, gain: nil, stereo: true, bluetoothHighQuality: true),
                       "audio fields added later fall back to their defaults")
    }

    func testRestoreOrderPutsTheCameraSideFirst() {
        let steps = sampleDocument().restoreSteps
        XCTAssertEqual(steps, [.facing("front"), .videoFormat("4K 30"), .zoom(2), .stabilization(true), .mode("video"),
                               .whiteBalance(.init(mode: "manual", kelvin: 3200, tint: 4))])
        var partial = CameraSettingsDocument()
        partial.zoom = 0
        partial.mode = "photo"
        XCTAssertEqual(partial.restoreSteps, [.mode("photo")], "missing or nonsense values are skipped")
    }

    func testSettingsStoreUpdatesKeepOtherParts() throws {
        let suite = "CameraAudioMetadataTests.settings"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CameraSettingsStore(defaults: defaults)
        XCTAssertNil(store.load())
        store.update { $0.mode = "photo" }
        store.update { $0.audio = AudioPrefs(input: .automatic, gain: 0.3, stereo: true, bluetoothHighQuality: false) }
        let doc = try XCTUnwrap(store.load())
        XCTAssertEqual(doc.mode, "photo")
        XCTAssertEqual(doc.audio?.gain, 0.3)
        XCTAssertEqual(doc.audio?.stereo, true)
    }

    // MARK: Storage

    func testBitrateTableReadsFormatTextLoosely() {
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("4K 30"), 170)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("4K 24"), 135)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("HD 60"), 90)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("HD 30"), 60)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("4K 25") ?? 0, 140.83, accuracy: 0.01, "between listed rates")
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("1080p30 H.264") ?? 0, 102, accuracy: 0.01)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("4K 30 ProRes Log"), 6000)
        XCTAssertEqual(VideoBitrateTable.megabytesPerMinute("4K 120") ?? 0, 800, accuracy: 0.01, "beyond the table: proportional")
        XCTAssertNil(VideoBitrateTable.megabytesPerMinute("Cinematic"))
    }

    func testMinutesLeft() {
        XCTAssertEqual(RecordingBudget.minutesLeft(freeBytes: 10_500_000_000, megabytesPerMinute: 170), 58.8)
        XCTAssertEqual(RecordingBudget.minutesLeft(freeBytes: 400_000_000, megabytesPerMinute: 170), 0, "the reserve isn't usable")
        XCTAssertEqual(RecordingBudget.minutesLeft(freeBytes: 10_000_000_000, megabytesPerMinute: 0), 0)
        XCTAssertEqual(RecordingBudget.minutesLeft(freeBytes: 1_100_000_000, megabytesPerMinute: 60, reserveBytes: 500_000_000), 10)
    }

    func testStorageStateCarriesFreeSpaceAndMinutesLeft() {
        let s = CameraStorage.shared.stateJSON(format: "4K 30")
        let free = s["storage_free_gb"] as? Double
        XCTAssertNotNil(free)
        XCTAssertNotNil(s["record_minutes_left"] as? Double)
        XCTAssertNil(CameraStorage.shared.stateJSON(format: "Cinematic")["record_minutes_left"], "no guess for a format the table can't read")
        let report = CameraStorage.shared.report(format: "4K 30", recordingSeconds: nil)
        XCTAssertEqual(report["estimate_mb_per_minute"] as? Double, 170)
    }

    func testThermalStatesHaveNames() {
        XCTAssertEqual(CameraStorage.thermalText(.nominal), "nominal")
        XCTAssertEqual(CameraStorage.thermalText(.critical), "critical")
    }

#endif
    // MARK: Slate, markers, sidecar

    func testSlateHeadingAndMovieMetadata() {
        var slate = TakeSlate(title: "Launch", scene: "4", take: 2, notes: "Wide")
        XCTAssertEqual(slate.heading, "Launch · Scene 4 · Take 2")
        let items = Dictionary(uniqueKeysWithValues: slate.movieMetadata.map { ($0.0.rawValue, $0.1) })
        XCTAssertEqual(items[AVMetadataIdentifier.quickTimeMetadataTitle.rawValue], "Launch · Scene 4 · Take 2")
        XCTAssertEqual(items[AVMetadataIdentifier.quickTimeMetadataDescription.rawValue], "Wide")
        XCTAssertEqual(items[AVMetadataIdentifier.quickTimeMetadataSoftware.rawValue], CameraHost.name)
        XCTAssertEqual(items[AVMetadataIdentifier.quickTimeMetadataComment.rawValue], "title=Launch; scene=4; take=2")
        slate.notes = ""
        XCTAssertNil(Dictionary(uniqueKeysWithValues: slate.movieMetadata.map { ($0.0.rawValue, $0.1) })[AVMetadataIdentifier.quickTimeMetadataDescription.rawValue])
        XCTAssertEqual(TakeSlate().heading, "Take 1")
    }

    func testMarkersCountFromTheConfirmedStart() throws {
        var log = TakeLog()
        XCTAssertThrowsError(try log.addMarker("too early", at: Date())) { XCTAssertEqual($0 as? TakeError, .notRecording) }
        try log.setSlate(title: "Launch", scene: "4", take: 7)
        XCTAssertThrowsError(try log.setSlate(take: 0)) { XCTAssertEqual($0 as? TakeError, .badTake) }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        log.begin(file: "FlowLab-A.mov", at: t0, videoFormat: "4K 30", audioInput: "iPhone Microphone", audioStereo: true)
        log.confirmStart(at: t0.addingTimeInterval(0.4))
        XCTAssertEqual(try log.addMarker("good line", at: t0.addingTimeInterval(2.9)).seconds, 2.5)
        XCTAssertEqual(try log.addMarker("  ", at: t0.addingTimeInterval(3.4)).label, "Marker 2")
        let sidecar = try XCTUnwrap(log.finish(duration: 12.3, savedToPhotos: true, endedEarly: nil, audioClipped: false, produced: true))
        XCTAssertEqual(sidecar.slate.take, 7, "the sidecar keeps the take it was recorded as")
        XCTAssertEqual(sidecar.markers.map(\.seconds), [2.5, 3.0])
        XCTAssertEqual(sidecar.startedAt, t0.addingTimeInterval(0.4))
        XCTAssertEqual(log.slate.take, 8, "the slate moves to the next take")
        XCTAssertFalse(log.isRecording)
    }

    func testMarkersAreCappedPerTake() throws {
        var log = TakeLog()
        log.begin(file: "FlowLab-E.mov", at: Date(), videoFormat: nil, audioInput: nil, audioStereo: nil)
        for i in 0..<TakeLog.maxMarkers { try log.addMarker("m\(i)", at: Date()) }
        XCTAssertThrowsError(try log.addMarker("one too many", at: Date())) { XCTAssertEqual($0 as? TakeError, .tooManyMarkers) }
    }

    func testAFailedTakeKeepsItsNumberAndWritesNothing() {
        var log = TakeLog()
        log.begin(file: "FlowLab-B.mov", at: Date(), videoFormat: nil, audioInput: nil, audioStereo: nil)
        XCTAssertNil(log.finish(duration: nil, savedToPhotos: nil, endedEarly: nil, audioClipped: nil, produced: false))
        XCTAssertEqual(log.slate.take, 1)
        XCTAssertNil(log.last)
    }

    func testSidecarJSON() throws {
        let sidecar = TakeSidecar(file: "FlowLab-C.mov", startedAt: Date(timeIntervalSince1970: 1_800_000_000), durationSeconds: 4,
                                  slate: TakeSlate(title: "T", scene: "1", take: 3, notes: "n"),
                                  markers: [TakeMarker(seconds: 1.25, label: "clap")], videoFormat: "HD 60",
                                  audioInput: "iPhone Microphone", audioStereo: false, audioClipped: true,
                                  savedToPhotos: true, endedEarly: nil)
        let data = try sidecar.encoded()
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["file"] as? String, "FlowLab-C.mov")
        XCTAssertEqual(object["started_at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(object["video_format"] as? String, "HD 60")
        XCTAssertEqual(object["audio_clipped"] as? Bool, true)
        XCTAssertEqual((object["slate"] as? [String: Any])?["take"] as? Int, 3)
        XCTAssertEqual(((object["markers"] as? [[String: Any]])?.first)?["label"] as? String, "clap")
        XCTAssertEqual(try TakeSidecar.decoder.decode(TakeSidecar.self, from: data), sidecar)
        XCTAssertEqual(TakeSidecar.fileName(forMovie: "FlowLab-C.mov"), "FlowLab-C.json")
    }

    func testTakesWriteASidecarFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("takes-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let takes = CameraTakes(folder: folder)
        try takes.setSlate(title: "Doc", take: 4)
        let metadata = takes.begin(file: "FlowLab-D.mov", videoFormat: "4K 30", audioInput: "iPhone Microphone", audioStereo: false)
        XCTAssertEqual(metadata.first?.identifier, .quickTimeMetadataTitle)
        let title = try await metadata.first?.load(.value)
        XCTAssertEqual(title as? String, "Doc · Take 4")
        takes.confirmStart()
        _ = try takes.addMarker("look")
        takes.finish(.success(RecordingResult(seconds: 3, save: .saved, endedEarly: nil)), audioClipped: false)
        let data = try Data(contentsOf: folder.appendingPathComponent("FlowLab-D.json"))
        let sidecar = try TakeSidecar.decoder.decode(TakeSidecar.self, from: data)
        XCTAssertEqual(sidecar.slate.title, "Doc")
        XCTAssertEqual(sidecar.markers.map(\.label), ["look"])
        XCTAssertEqual(sidecar.savedToPhotos, true)
        let last = try XCTUnwrap(takes.stateJSON["last_take"] as? [String: Any])
        XCTAssertEqual(last["sidecar"] as? String, "FlowLab-D.json")
        XCTAssertEqual((takes.stateJSON["slate"] as? [String: Any])?["take"] as? Int, 5)
    }
}
