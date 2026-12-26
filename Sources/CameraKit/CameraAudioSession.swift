#if os(iOS)
import AVFoundation
import Observation

/// The app's one audio owner. It alone derives the audio session's category, mode, options and
/// preferred input (from `AudioPrefs`), so the background keep-alive player and the camera
/// apply the same plan instead of fighting. It also attaches the microphone to the capture
/// session, sets stereo, reads the level meters and freezes the route while recording.
@MainActor
@Observable
public final class CameraAudio {
    public static let shared = CameraAudio(store: .standard)

    /// The user's sticky choices (saved in the camera settings document).
    public private(set) var prefs: AudioPrefs
    /// Microphones iOS offers now. Bluetooth ones appear only while the input choice is Bluetooth.
    public private(set) var inputs: [AudioInputInfo] = []
    /// The microphone the route is using now.
    public private(set) var current: AudioInputInfo?
    /// The input gain (0…1), nil when iOS doesn't let apps set it for this input.
    public private(set) var gain: Float?
    /// How stereo is being recorded, nil for mono.
    public private(set) var stereo: StereoMethod?
    public private(set) var highQualityBluetoothActive = false
    public private(set) var recording = false
    /// A peak reached full scale during the current (or last) take.
    public private(set) var clippedThisTake = false
    /// Why the audio isn't what was asked for, if it isn't.
    public private(set) var problem: String?
    /// Why the camera has no microphone (access off, none available); kept until one attaches.
    public private(set) var micProblem: String?

    @ObservationIgnored public private(set) var meter = AudioMeter()
    @ObservationIgnored private let store: CameraSettingsStore?
    @ObservationIgnored private weak var session: AVCaptureSession?
    /// The camera's session queue: the one place the running session is reconfigured.
    @ObservationIgnored private var sessionQueue: DispatchQueue?
    @ObservationIgnored private var attaching = false
    @ObservationIgnored private var gate: SessionGate?
    @ObservationIgnored private(set) var micInput: AVCaptureDeviceInput?
    @ObservationIgnored private var channels: () -> [AVCaptureAudioChannel] = { [] }
    @ObservationIgnored private var angles: () -> [String: Double] = { [:] }
    @ObservationIgnored private var routeObserver: NSObjectProtocol?
    @ObservationIgnored private var sampler: Task<Void, Never>?
    /// Something changed while recording (a deferred plan, a route change): re-apply after it.
    @ObservationIgnored private var pendingApply = false
    /// The plan this owner last set on the audio session.
    @ObservationIgnored private var appliedPlan: AudioSessionPlan?

    init(store: CameraSettingsStore?) {
        self.store = store
        prefs = store?.load()?.audio ?? AudioPrefs()
    }

    public static var highQualityBluetoothSupported: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    // MARK: - Session

    /// Applies the plan for the current prefs. Called by the camera when it configures its
    /// session and by the keep-alive player when it starts; identical plans change nothing.
    public func applySession() {
        let s = AVAudioSession.sharedInstance()
        let plan = AudioSessionPlan.derive(prefs, highQualityBluetoothSupported: Self.highQualityBluetoothSupported)
        set(\.problem, nil)
        // Compare with the plan last applied, not with `categoryOptions` (iOS may report implied
        // options): re-setting an unchanged category would restart the keep-alive engine, which
        // applies the plan again, and so on.
        if plan != appliedPlan || s.category != plan.category || s.mode != plan.mode {
            if recording {
                pendingApply = true
            } else {
                do {
                    try s.setCategory(plan.category, mode: plan.mode, options: plan.options)
                    appliedPlan = plan
                } catch {
                    appliedPlan = nil
                    set(\.problem, "Couldn't set up the audio session: \(error.localizedDescription)")
                }
            }
        }
        try? s.setActive(true)
        observeRoute()
        refreshRoute()
        guard !recording else { return }
        applyInput()
        refreshRoute()
        applyStereo()
        applyGain()
        refreshRoute()
    }

    private func applyInput() {
        let s = AVAudioSession.sharedInstance()
        switch AudioInputResolution.resolve(prefs.input, available: inputs) {
        case .system:
            if s.preferredInput != nil { try? s.setPreferredInput(nil) }
        case .port(let info):
            guard let port = s.availableInputs?.first(where: { $0.uid == info.uid }) else { return }
            do { try s.setPreferredInput(port) } catch {
                set(\.problem, "Couldn't switch to \(info.name): \(error.localizedDescription)")
            }
        case .unavailable(let why):
            // The choice stays remembered and comes back when that microphone does.
            if s.preferredInput != nil { try? s.setPreferredInput(nil) }
            set(\.problem, why + " Using the default microphone meanwhile.")
        }
    }

    private func applyGain() {
        let s = AVAudioSession.sharedInstance()
        guard let g = prefs.gain, s.isInputGainSettable else { return }
        try? s.setInputGain(g)
    }

    private func applyStereo() {
        let builtIn = AVAudioSession.sharedInstance().availableInputs?.first { $0.portType == .builtInMic }
        let decision = StereoDecision.choose(
            want: prefs.stereo, inputKind: current?.kind,
            captureSupportsStereo: micInput?.isMultichannelAudioModeSupported(.stereo) ?? false,
            dataSourceSupportsStereo: builtIn.map(Self.info)?.supportsStereoPattern ?? false)
        switch decision {
        case .off:
            setCaptureMode(.none)
            setStereoPattern(false, on: builtIn)
            set(\.stereo, nil)
        case .unavailable(let why):
            setCaptureMode(.none)
            setStereoPattern(false, on: builtIn)
            set(\.stereo, nil)
            set(\.problem, why)
        case .on(.capture):
            let steps = StereoSteps.for(decision)   // see StereoSteps: all three are needed
            if steps.sessionStereoPattern { setStereoPattern(true, on: builtIn) }
            if steps.twoInputChannels {
                try? AVAudioSession.sharedInstance().setPreferredInputNumberOfChannels(
                    min(2, AVAudioSession.sharedInstance().maximumInputNumberOfChannels))
            }
            if steps.captureStereoMode { setCaptureMode(.stereo) }
            set(\.stereo, .capture)
        case .on(.audioSession):
            setCaptureMode(.none)
            set(\.stereo, setStereoPattern(true, on: builtIn) ? .audioSession : nil)
        }
    }

    private func setCaptureMode(_ mode: AVCaptureMultichannelAudioMode) {
        guard let mic = micInput, mic.multichannelAudioMode != mode,
              mode == .none || mic.isMultichannelAudioModeSupported(mode) else { return }
        switch MicReconfiguration.route(attaching: attaching, hasSessionQueue: session != nil && sessionQueue != nil) {
        case .inline:
            mic.multichannelAudioMode = mode
        case .onSessionQueue:
            guard let session, let sessionQueue, let gate else { return }
            sessionQueue.async {
                gate.beginConfiguring()
                session.beginConfiguration()
                mic.multichannelAudioMode = mode
                session.commitConfiguration()
                gate.endConfiguring()
            }
        case .skip:
            return
        }
    }

    /// The built-in mic's stereo polar pattern. Returns true if stereo is now selected.
    @discardableResult
    private func setStereoPattern(_ on: Bool, on port: AVAudioSessionPortDescription?) -> Bool {
        guard let port else { return false }
        let s = AVAudioSession.sharedInstance()
        guard on else {
            if let ds = port.selectedDataSource, ds.selectedPolarPattern == .stereo { try? ds.setPreferredPolarPattern(nil) }
            return false
        }
        let stereoSources = port.dataSources?.filter { $0.supportedPolarPatterns?.contains(.stereo) == true } ?? []
        guard let ds = stereoSources.first(where: { $0.orientation == .back }) ?? stereoSources.first else { return false }
        do {
            try port.setPreferredDataSource(ds)
            try ds.setPreferredPolarPattern(.stereo)
            try s.setPreferredInputOrientation(stereoOrientation())
            return true
        } catch {
            set(\.problem, "Couldn't switch the microphone to stereo: \(error.localizedDescription)")
            return false
        }
    }

    private func stereoOrientation() -> AVAudioSession.StereoOrientation {
        let a = angles()
        return StereoOrientation.from(captureAngle: a["capture"] ?? 90, previewAngle: a["preview"] ?? 90,
                                      interfaceAngle: a["interface"] ?? 0)
    }

    // MARK: - Route

    private func refreshRoute() {
        let s = AVAudioSession.sharedInstance()
        let now = (s.availableInputs ?? []).map(Self.info)
        if now != inputs { inputs = now }
        let routeInput = s.currentRoute.inputs.first
        let cur = routeInput.map(Self.info)
        if cur != current { current = cur }
        set(\.gain, s.isInputGainSettable ? (s.inputGain * 100).rounded() / 100 : nil)
        var hq = false
        if #available(iOS 26.0, *) { hq = routeInput?.bluetoothMicrophoneExtension?.highQualityRecording.isEnabled ?? false }
        set(\.highQualityBluetoothActive, hq)
    }

    public static func info(_ p: AVAudioSessionPortDescription) -> AudioInputInfo {
        var i = AudioInputInfo(uid: p.uid, name: p.portName, kind: AudioInputKind(port: p.portType))
        i.supportsStereoPattern = p.dataSources?.contains { $0.supportedPolarPatterns?.contains(.stereo) == true } ?? false
        if #available(iOS 26.0, *) {
            i.supportsHighQualityBluetooth = p.bluetoothMicrophoneExtension?.highQualityRecording.isSupported ?? false
        }
        return i
    }

    private func observeRoute() {
        guard routeObserver == nil else { return }
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated { self?.routeChanged(reason) }
        }
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        let before = current?.uid
        refreshRoute()
        if recording {
            // Never re-route mid-take; say what happened and fix it up afterwards.
            if current?.uid != before {
                set(\.problem, "The microphone changed during the recording (now \(current?.name ?? "none")).")
                pendingApply = true
            }
            return
        }
        // A remembered microphone came back (or the one in use went away): pick again.
        if reason == .newDeviceAvailable || reason == .oldDeviceUnavailable {
            set(\.problem, nil)
            applyInput()
            refreshRoute()
            applyStereo()
            refreshRoute()
        }
    }

    // MARK: - Capture session

    /// Adds the microphone to the capture session (inside its configuration block). `channels`
    /// reads the movie output's audio channels for the meters; `angles` gives the capture and
    /// preview rotation so a stereo image matches how the phone is held.
    @discardableResult
    func attachMicrophone(to session: AVCaptureSession, queue: DispatchQueue, gate: SessionGate,
                          channels: @escaping () -> [AVCaptureAudioChannel],
                          angles: @escaping () -> [String: Double]) -> AVCaptureDeviceInput? {
        self.session = session
        self.sessionQueue = queue
        self.gate = gate
        attaching = true
        defer { attaching = false }
        self.channels = channels
        self.angles = angles
        guard let mic = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) else {
            set(\.micProblem, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                ? "No microphone is available: videos will be silent."
                : "Microphone access is off, so videos will be silent. Turn it on in Settings → \(CameraHost.name) → Microphone.")
            return nil
        }
        session.addInput(input)
        micInput = input
        set(\.micProblem, nil)
        applyStereo()
        return input
    }

    // MARK: - Choices (hub and UI)

    /// "auto", "built_in", "wired", "bluetooth" or a port id. Refused while recording.
    public func setInput(_ text: String) throws {
        if let refusal = AudioRouteRules.check(.input, recording: recording) { throw refusal }
        refreshRoute()
        let wanted = try AudioInputPreference.parse(text, available: inputs)
        let old = prefs.input
        prefs.input = wanted
        applySession()   // a Bluetooth mic is only listed once the session allows Bluetooth input
        if case .unavailable(let why) = AudioInputResolution.resolve(wanted, available: inputs) {
            prefs.input = old
            applySession()
            throw CameraAudioError.inputUnavailable(why)
        }
        persist()
    }

    /// 0…1. Allowed while recording (it isn't a route change).
    public func setGain(_ value: Double) throws {
        if let refusal = AudioRouteRules.check(.gain, recording: recording) { throw refusal }
        guard value.isFinite, (0...1).contains(value) else { throw CameraAudioError.invalidGain }
        let s = AVAudioSession.sharedInstance()
        guard s.isInputGainSettable else { throw CameraAudioError.gainNotSettable(current?.name ?? "this microphone") }
        do { try s.setInputGain(Float(value)) } catch { throw CameraAudioError.failed("Couldn't set the gain: \(error.localizedDescription)") }
        prefs.gain = Float(value)
        persist()
        refreshRoute()
    }

    public func setStereo(_ on: Bool) throws {
        if let refusal = AudioRouteRules.check(.stereo, recording: recording) { throw refusal }
        let builtIn = AVAudioSession.sharedInstance().availableInputs?.first { $0.portType == .builtInMic }
        let decision = StereoDecision.choose(
            want: on, inputKind: current?.kind,
            captureSupportsStereo: micInput?.isMultichannelAudioModeSupported(.stereo) ?? false,
            dataSourceSupportsStereo: builtIn.map(Self.info)?.supportsStereoPattern ?? false)
        if case .unavailable(let why) = decision { throw CameraAudioError.stereoUnavailable(why) }
        prefs.stereo = on
        persist()
        applyStereo()
        refreshRoute()
    }

    public func setBluetoothHighQuality(_ on: Bool) throws {
        if let refusal = AudioRouteRules.check(.bluetoothQuality, recording: recording) { throw refusal }
        if on, !Self.highQualityBluetoothSupported {
            throw CameraAudioError.highQualityUnavailable("High-quality Bluetooth recording needs iOS 26 or later.")
        }
        prefs.bluetoothHighQuality = on
        persist()
        applySession()
    }

    private func persist() {
        let p = prefs
        store?.update { $0.audio = p }
    }

    // MARK: - Recording

    func recordingWillStart() {
        recording = true
        meter.resetClips()
        set(\.clippedThisTake, false)
        if stereo == .audioSession { try? AVAudioSession.sharedInstance().setPreferredInputOrientation(stereoOrientation()) }
        sampler?.cancel()
        // Clip detection over the whole take: a cheap read of the channel levels, 10 times a second.
        sampler = Task { [weak self] in
            while !Task.isCancelled {
                self?.sample()
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    func recordingDidStop() {
        recording = false
        sampler?.cancel()
        sampler = nil
        if pendingApply {
            pendingApply = false
            applySession()
        }
    }

    // MARK: - Meters

    private func sample() {
        let ch = channels()
        guard !ch.isEmpty else { return }
        meter.ingest(average: ch.map(\.averagePowerLevel), peak: ch.map(\.peakHoldLevel),
                     at: ProcessInfo.processInfo.systemUptime)
        if recording, meter.clipped { set(\.clippedThisTake, true) }
    }

    /// Use the running sampler during takes without constructing the remote JSON report.
    public func displayLevels() -> [Float] {
        if !recording { sample() }
        guard let t = meter.lastReadingAt, ProcessInfo.processInfo.systemUptime - t < 1 else { return [] }
        return meter.channels.prefix(2).map(\.average)
    }

    /// A fresh reading of the meters. Cheap: polls the movie output's audio channels.
    public func readLevels() throws -> [String: Any] {
        sample()
        guard let t = meter.lastReadingAt, !meter.channels.isEmpty else {
            if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                throw CameraAudioError.noAudio("Microphone access is off. Turn it on in Settings → \(CameraHost.name) → Microphone.")
            }
            if micInput == nil { throw CameraAudioError.noAudio(micProblem ?? "No microphone is attached to the camera.") }
            throw CameraAudioError.noAudio("No audio levels yet: the camera's audio hasn't started. Try again in a moment.")
        }
        return ["channels": meter.json(at: ProcessInfo.processInfo.systemUptime),
                "clipped": recording ? meter.clipped : false,
                "clip_count": recording ? meter.clipCount : 0,
                "clipped_this_take": clippedThisTake,
                "input": current?.name ?? NSNull(), "stereo": stereo != nil, "recording": recording,
                "seconds_since_reading": ((ProcessInfo.processInfo.systemUptime - t) * 100).rounded() / 100,
                "note": "dBFS, 0 = full scale. A peak at or above -0.5 dBFS counts as clipping; clips are counted per take while recording."]
    }

    // MARK: - Reporting

    public var stateJSON: [String: Any] {
        var s: [String: Any] = [
            "audio_input": current?.name ?? "none",
            "audio_input_choice": prefs.input.text,
            "audio_inputs": inputs.map(\.json),
            "audio_stereo": stereo != nil,
            "audio_clipped": clippedThisTake,
        ]
        if let k = current?.kind { s["audio_input_kind"] = k.rawValue }
        if let g = gain { s["audio_gain"] = Double(g) }
        if let m = stereo { s["audio_stereo_method"] = m.rawValue }
        if prefs.input.wantsBluetooth { s["audio_bluetooth_high_quality"] = highQualityBluetoothActive }
        if let p = micProblem ?? problem { s["audio_problem"] = p }
        return s
    }

    public var capabilities: [String: Any] {
        let builtInStereo = inputs.first { $0.kind == .builtIn }?.supportsStereoPattern ?? false
        let captureStereo = micInput?.isMultichannelAudioModeSupported(.stereo) ?? false
        let foa = micInput?.isMultichannelAudioModeSupported(.firstOrderAmbisonics) ?? false
        var hq: [String: Any] = ["available": Self.highQualityBluetoothSupported, "enabled": highQualityBluetoothActive]
        if !Self.highQualityBluetoothSupported { hq["reason"] = "Needs iOS 26 or later." }
        else { hq["connected_mic_supports"] = inputs.contains { $0.supportsHighQualityBluetooth } }
        return [
            "stereo": ["available": captureStereo || builtInStereo,
                       "method": StereoDecision.method(captureSupportsStereo: captureStereo, dataSourceSupportsStereo: builtInStereo)],
            "spatial_audio": ["available": false, "hardware_supports_foa": foa,
                              "reason": "Capability report only: first-order ambisonics recording isn't wired up yet."],
            "bluetooth_high_quality": hq,
            "input_gain": ["available": gain != nil],
        ]
    }

    /// Assigns only real changes, so observers (state announcements) don't fire for nothing.
    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<CameraAudio, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }
}
#endif
