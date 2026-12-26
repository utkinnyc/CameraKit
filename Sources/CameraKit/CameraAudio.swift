import AVFoundation

// The camera's audio vocabulary as plain values: levels in dBFS, the inputs iOS offers, the
// user's sticky audio choices, the audio-session plan derived from them, and the rule that
// freezes the route while recording. `CameraAudio` (CameraAudioSession.swift) applies these to
// AVAudioSession and the capture session; everything here is testable without a microphone.

// MARK: - Levels

enum AudioLevel {
    /// Quietest level reported. AVFoundation says -160 (or -inf) for silence; JSON can't carry -inf.
    static let floor: Float = -120
    /// A peak at or above this counts as clipping (digital full scale is 0 dBFS).
    static let clipThreshold: Float = -0.5

    /// Linear amplitude (1 = full scale) to dBFS.
    static func dbfs(linear: Float) -> Float {
        guard linear.isFinite, linear > 0 else { return floor }
        return clamp(20 * log10(linear))
    }

    /// dBFS to linear amplitude.
    static func linear(dbfs: Float) -> Float {
        guard dbfs.isFinite, dbfs > floor else { return 0 }
        return powf(10, dbfs / 20)
    }

    /// A reading from AVFoundation made safe to report: NaN and -inf become the floor, and
    /// nothing reads above full scale.
    static func clamp(_ db: Float) -> Float {
        guard !db.isNaN else { return floor }
        return min(max(db, floor), 0)
    }

    /// One decimal is plenty for a meter.
    static func rounded(_ db: Float) -> Double { (Double(db) * 10).rounded() / 10 }
}

/// A meter's peak marker: holds the highest peak for `holdSeconds`, then falls at
/// `decayPerSecond` dB/s until a new peak catches it.
struct PeakHold: Equatable, Sendable {
    var holdSeconds: Double = 1.5
    var decayPerSecond: Float = 20
    private(set) var level: Float = AudioLevel.floor
    private var heldAt: Double = -.infinity

    init(holdSeconds: Double = 1.5, decayPerSecond: Float = 20) {
        self.holdSeconds = holdSeconds
        self.decayPerSecond = decayPerSecond
    }

    /// Feeds a peak reading taken at time `t` (seconds), returns the held level.
    @discardableResult
    mutating func update(peak: Float, at t: Double) -> Float {
        let p = AudioLevel.clamp(peak)
        let decayed = level(at: t)
        if p >= decayed {
            level = p
            heldAt = t
        } else {
            // Re-anchor the decay so later reads keep falling from here.
            level = decayed
            if t - heldAt > holdSeconds { heldAt = t - holdSeconds }
        }
        return level
    }

    /// The held level as it would read at `t`, without feeding a new peak.
    func level(at t: Double) -> Float {
        let since = t - heldAt
        guard since > holdSeconds else { return level }
        return max(AudioLevel.floor, level - Float(since - holdSeconds) * decayPerSecond)
    }
}

/// Per-channel average, peak and held peak, plus clip counting over a take.
public struct AudioMeter: Equatable, Sendable {
    public struct Channel: Equatable, Sendable {
        var average: Float = AudioLevel.floor
        public var peak: Float = AudioLevel.floor
        var hold = PeakHold()
    }

    public private(set) var channels: [Channel] = []
    private(set) var clipCount = 0
    private(set) var lastClipAt: Double?
    private(set) var lastReadingAt: Double?
    /// A reading that is clipping, counted once until the level drops below the threshold.
    private var clipping = false

    /// Feeds one reading per channel (dBFS as AVCaptureAudioChannel reports them).
    mutating func ingest(average: [Float], peak: [Float], at t: Double) {
        let n = min(average.count, peak.count)
        if channels.count != n { channels = Array(repeating: Channel(), count: n) }
        var anyClip = false
        for i in 0..<n {
            channels[i].average = AudioLevel.clamp(average[i])
            channels[i].peak = AudioLevel.clamp(peak[i])
            channels[i].hold.update(peak: peak[i], at: t)
            if channels[i].peak >= AudioLevel.clipThreshold { anyClip = true }
        }
        if anyClip, !clipping {
            clipCount += 1
            lastClipAt = t
        }
        clipping = anyClip
        lastReadingAt = t
    }

    /// Starts clip counting afresh (at the start of a take).
    mutating func resetClips() {
        clipCount = 0
        lastClipAt = nil
        clipping = false
    }

    public var clipped: Bool { clipCount > 0 }

    func json(at t: Double) -> [[String: Any]] {
        channels.map { c in
            ["average_dbfs": AudioLevel.rounded(c.average), "peak_dbfs": AudioLevel.rounded(c.peak),
             "peak_hold_dbfs": AudioLevel.rounded(c.hold.level(at: t))]
        }
    }
}

#if os(iOS)
// MARK: - Inputs

public enum AudioInputKind: String, Codable, CaseIterable, Sendable {
    case builtIn = "built_in", wired, bluetooth, continuity, other

    public init(port: AVAudioSession.Port) {
        switch port {
        case .builtInMic: self = .builtIn
        case .headsetMic, .usbAudio, .lineIn: self = .wired
        case .bluetoothHFP, .bluetoothLE: self = .bluetooth
        case .continuityMicrophone: self = .continuity
        default: self = .other
        }
    }

    public var label: String {
        switch self {
        case .builtIn: return "iPhone microphone"
        case .wired: return "wired or USB microphone"
        case .bluetooth: return "Bluetooth microphone"
        case .continuity: return "Continuity microphone"
        case .other: return "microphone"
        }
    }
}

/// One microphone iOS offers right now.
public struct AudioInputInfo: Equatable, Sendable {
    public var uid: String
    public var name: String
    public var kind: AudioInputKind
    /// The built-in mic has data sources (front, back, bottom) with polar patterns.
    public var supportsStereoPattern = false
    /// iOS 26+: AirPods-class high-quality Bluetooth recording.
    public var supportsHighQualityBluetooth = false

    public var json: [String: Any] {
        var j: [String: Any] = ["id": uid, "name": name, "kind": kind.rawValue]
        if kind == .builtIn { j["stereo_capable"] = supportsStereoPattern }
        if kind == .bluetooth { j["high_quality_capable"] = supportsHighQualityBluetooth }
        return j
    }
}

/// Which microphone the user wants. `kind == nil` leaves the choice to iOS.
public struct AudioInputPreference: Codable, Equatable, Sendable {
    public var kind: AudioInputKind?
    /// A specific port, when the user picked one by id.
    public var uid: String?

    public static let automatic = AudioInputPreference()

    public var wantsBluetooth: Bool { kind == .bluetooth }

    /// What a caller typed: "auto", a kind ("built_in", "wired", "bluetooth"), or a port id.
    public static func parse(_ text: String, available: [AudioInputInfo]) throws -> AudioInputPreference {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.lowercased() == "auto" || t.lowercased() == "automatic" { return .automatic }
        if let port = available.first(where: { $0.uid == t }) { return AudioInputPreference(kind: port.kind, uid: port.uid) }
        let aliases: [String: AudioInputKind] = ["built_in": .builtIn, "builtin": .builtIn, "iphone": .builtIn, "internal": .builtIn,
                                                 "wired": .wired, "usb": .wired, "headset": .wired, "external": .wired,
                                                 "bluetooth": .bluetooth, "airpods": .bluetooth, "continuity": .continuity]
        if let kind = aliases[t.lowercased()] { return AudioInputPreference(kind: kind) }
        let ids = available.map(\.uid)
        throw CameraAudioError.unknownInput(t, ids)
    }

    public var text: String {
        if let uid { return uid }
        return kind?.rawValue ?? "auto"
    }
}

/// How a preference maps onto the inputs connected now.
enum AudioInputResolution: Equatable, Sendable {
    /// Let iOS pick (setPreferredInput(nil)).
    case system
    case port(AudioInputInfo)
    case unavailable(String)

    static func resolve(_ pref: AudioInputPreference, available: [AudioInputInfo]) -> AudioInputResolution {
        guard let kind = pref.kind else { return .system }
        if let uid = pref.uid, let exact = available.first(where: { $0.uid == uid }) { return .port(exact) }
        if let any = available.first(where: { $0.kind == kind }) { return .port(any) }
        switch kind {
        case .bluetooth:
            return .unavailable("No Bluetooth microphone is connected. Connect AirPods or a Bluetooth headset, then choose input bluetooth again.")
        case .wired:
            return .unavailable("No wired or USB microphone is connected. Plug one in, then choose input wired again.")
        case .builtIn:
            return .unavailable("The iPhone's microphone isn't available right now.")
        case .continuity, .other:
            return .unavailable("That microphone isn't connected any more.")
        }
    }
}

// MARK: - Sticky choices

/// The audio choices that persist across launches (part of `CameraSettingsDocument`).
public struct AudioPrefs: Codable, Equatable, Sendable {
    public var input: AudioInputPreference = .automatic
    /// 0…1, applied only when iOS reports the input's gain as settable.
    public var gain: Float?
    public var stereo = false
    /// iOS 26+: record AirPods-class Bluetooth mics at full bandwidth when the input is Bluetooth.
    public var bluetoothHighQuality = true
}

extension AudioPrefs {
    /// Missing fields keep their defaults, so a document saved before a field existed still loads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        input = try c.decodeIfPresent(AudioInputPreference.self, forKey: .input) ?? .automatic
        gain = try c.decodeIfPresent(Float.self, forKey: .gain)
        stereo = try c.decodeIfPresent(Bool.self, forKey: .stereo) ?? false
        bluetoothHighQuality = try c.decodeIfPresent(Bool.self, forKey: .bluetoothHighQuality) ?? true
    }
}

// MARK: - Session plan (the audio owner's one decision)

/// Category, mode and options for the app's single audio session, derived from the prefs.
/// The keep-alive player and the camera both apply this, so they never fight.
struct AudioSessionPlan: Equatable, Sendable {
    /// Always play-and-record: the keep-alive plays silence; the camera records.
    let category: AVAudioSession.Category = .playAndRecord
    var mode: AVAudioSession.Mode
    /// Bluetooth HFP input (the only way a Bluetooth mic shows up as an input).
    var allowBluetoothInput: Bool
    /// iOS 26 full-bandwidth Bluetooth recording; requires mode `.default`.
    var bluetoothHighQuality: Bool

    static func derive(_ prefs: AudioPrefs, highQualityBluetoothSupported: Bool) -> AudioSessionPlan {
        let bt = prefs.input.wantsBluetooth
        let hq = bt && prefs.bluetoothHighQuality && highQualityBluetoothSupported
        // `.videoRecording` tunes the built-in mics for video; full-bandwidth Bluetooth only works with `.default`.
        return AudioSessionPlan(mode: hq ? .default : .videoRecording, allowBluetoothInput: bt, bluetoothHighQuality: hq)
    }

    var options: AVAudioSession.CategoryOptions {
        // Never interrupt music or calls; play through the speaker; A2DP for listening.
        var o: AVAudioSession.CategoryOptions = [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
        if allowBluetoothInput { o.insert(.allowBluetoothHFP) }
        if bluetoothHighQuality, #available(iOS 26.0, *) { o.insert(.bluetoothHighQualityRecording) }
        return o
    }
}

// MARK: - Stereo

public enum StereoMethod: String, Sendable {
    /// The built-in mic data source's stereo polar pattern (iOS 14+). Fallback: a capture
    /// session's mic input stayed mono with it on a real iPhone 17 Pro.
    case audioSession = "audio_session"
    /// iOS 18 `AVCaptureDeviceInput.multichannelAudioMode = .stereo` (built-in mics only). Preferred.
    case capture
}

/// What each stereo method changes. The capture input's mode alone recorded mono on an iPhone
/// 17 Pro: because the app owns its audio session, the session must also select the stereo
/// pattern and ask for two input channels.
struct StereoSteps: Equatable, Sendable {
    var sessionStereoPattern: Bool
    var twoInputChannels: Bool
    var captureStereoMode: Bool

    static func `for`(_ decision: StereoDecision) -> StereoSteps {
        switch decision {
        case .on(.capture): StereoSteps(sessionStereoPattern: true, twoInputChannels: true, captureStereoMode: true)
        case .on(.audioSession): StereoSteps(sessionStereoPattern: true, twoInputChannels: false, captureStereoMode: false)
        case .off, .unavailable: StereoSteps(sessionStereoPattern: false, twoInputChannels: false, captureStereoMode: false)
        }
    }
}

/// Where a change to the mic input's capture mode may run. A running session must only be
/// reconfigured on its own queue: a route change once did it from the main thread while that
/// queue was inside startRunning(), which raised and crashed the app at launch.
enum MicReconfiguration: Equatable, Sendable {
    /// The camera is adding the mic and holds the configuration open: set it directly.
    case inline
    case onSessionQueue
    /// No session to reconfigure yet.
    case skip

    static func route(attaching: Bool, hasSessionQueue: Bool) -> MicReconfiguration {
        attaching ? .inline : hasSessionQueue ? .onSessionQueue : .skip
    }
}

enum StereoDecision: Equatable, Sendable {
    case off
    case on(StereoMethod)
    case unavailable(String)

    static func choose(want: Bool, inputKind: AudioInputKind?, captureSupportsStereo: Bool,
                       dataSourceSupportsStereo: Bool) -> StereoDecision {
        guard want else { return .off }
        if let kind = inputKind, kind != .builtIn {
            return .unavailable("Stereo uses the iPhone's built-in microphones; the current input is a \(kind.label), which records its own channels.")
        }
        // The capture input's multichannel mode is what reaches the recording; the session's
        // stereo polar pattern alone left the capture connection mono on device.
        if captureSupportsStereo { return .on(.capture) }
        if dataSourceSupportsStereo { return .on(.audioSession) }
        return .unavailable("This iPhone's built-in microphones can't record stereo.")
    }

    /// The method `choose` would use on the built-in mic, for the capability report, so the
    /// report and the recording agree ("none" if neither works).
    static func method(captureSupportsStereo: Bool, dataSourceSupportsStereo: Bool) -> String {
        if case .on(let m) = choose(want: true, inputKind: .builtIn, captureSupportsStereo: captureSupportsStereo,
                                    dataSourceSupportsStereo: dataSourceSupportsStereo) { return m.rawValue }
        return "none"
    }
}

/// The preview rotates with the interface. Add its turn from portrait to the
/// remaining difference between gravity and the preview for the built-in mic.
enum StereoOrientation {
    static func from(captureAngle: Double, previewAngle: Double, interfaceAngle: Double = 0) -> AVAudioSession.StereoOrientation {
        var turn = Int((interfaceAngle + captureAngle - previewAngle).rounded()) % 360
        if turn < 0 { turn += 360 }
        switch turn {
        case 45..<135: return .landscapeLeft
        case 135..<225: return .portraitUpsideDown
        case 225..<315: return .landscapeRight
        default: return .portrait
        }
    }
}

// MARK: - Route freeze

enum AudioChange: Sendable {
    case input, stereo, bluetoothQuality, gain
}

/// The route (input, stereo, Bluetooth quality) is frozen while recording: switching mics mid-take
/// drops samples or changes the channel layout of the file. Gain may change any time.
enum AudioRouteRules {
    static func check(_ change: AudioChange, recording: Bool) -> CameraAudioError? {
        guard recording else { return nil }
        switch change {
        case .gain: return nil
        case .input, .stereo, .bluetoothQuality: return .routeFrozen
        }
    }
}

public enum CameraAudioError: LocalizedError, Equatable, Sendable {
    case routeFrozen
    case unknownInput(String, [String])
    case inputUnavailable(String)
    case gainNotSettable(String)
    case invalidGain
    case stereoUnavailable(String)
    case highQualityUnavailable(String)
    case failed(String)
    case noAudio(String)

    public var errorDescription: String? {
        switch self {
        case .routeFrozen:
            return "Stop the recording before changing the microphone, stereo or Bluetooth quality. Gain can still change while recording."
        case .unknownInput(let what, let ids):
            let list = ids.isEmpty ? "" : " Connected input ids: \(ids.joined(separator: ", "))."
            return "Unknown input \"\(what)\". Use auto, built_in, wired, bluetooth, or an id from audio_inputs.\(list)"
        case .inputUnavailable(let why): return why
        case .gainNotSettable(let name): return "iOS doesn't allow setting the gain of \(name); its level is fixed."
        case .invalidGain: return "gain must be a number from 0 to 1."
        case .stereoUnavailable(let why): return why
        case .highQualityUnavailable(let why): return why
        case .failed(let why): return why
        case .noAudio(let why): return why
        }
    }
}
#endif
