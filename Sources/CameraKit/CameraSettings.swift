#if os(iOS)
import Foundation
import Observation

// Sticky camera choices that survive a relaunch: a small versioned document. Only choices the
// photographer makes once (mode, camera side, lens, format, stabilization, white balance mode,
// audio) are kept. Exposure, ISO, shutter and focus depend on the scene, so they are never
// restored: an old manual exposure from last night would ruin this morning's first shot.

struct CameraSettingsDocument: Codable, Equatable, Sendable {
    static let currentVersion = 1
    /// Scene-dependent settings this document must never carry.
    static let excludedKeys: Set<String> = ["iso", "shutter", "shutter_seconds", "shutter_angle", "exposure_bias",
                                            "focus", "focus_position", "lens_position", "exposure"]

    struct WhiteBalance: Codable, Equatable, Sendable {
        /// "auto" or "manual" (Kelvin and tint).
        var mode: String
        var kelvin: Float?
        var tint: Float?
    }

    var version = Self.currentVersion
    /// "photo" or "video".
    var mode: String?
    /// "back" or "front".
    var facing: String?
    /// The zoom the Camera app would print (0.5, 1, 2…): which lens.
    var zoom: Double?
    /// As the format control names it, e.g. "4K 30". Stored as text so format changes don't break old documents.
    var videoFormat: String?
    var stabilization: Bool?
    var whiteBalance: WhiteBalance?
    var audio: AudioPrefs?

    enum CodingKeys: String, CodingKey {
        case version, mode, facing, zoom, stabilization, audio
        case videoFormat = "video_format"
        case whiteBalance = "white_balance"
    }

    init() {}

    /// Every field is optional, the version too (a document without one is version 0).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        mode = try c.decodeIfPresent(String.self, forKey: .mode)
        facing = try c.decodeIfPresent(String.self, forKey: .facing)
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom)
        videoFormat = try c.decodeIfPresent(String.self, forKey: .videoFormat)
        stabilization = try c.decodeIfPresent(Bool.self, forKey: .stabilization)
        whiteBalance = try c.decodeIfPresent(WhiteBalance.self, forKey: .whiteBalance)
        audio = try c.decodeIfPresent(AudioPrefs.self, forKey: .audio)
    }

    /// The order a restore applies the choices in: the camera side first (it resets the lens),
    /// then the format, the lens, and the rest.
    enum Step: Equatable, Sendable {
        case facing(String), videoFormat(String), zoom(Double), stabilization(Bool), mode(String), whiteBalance(WhiteBalance)
    }

    var restoreSteps: [Step] {
        var steps: [Step] = []
        if let facing { steps.append(.facing(facing)) }
        if let videoFormat { steps.append(.videoFormat(videoFormat)) }
        if let zoom, zoom.isFinite, zoom > 0 { steps.append(.zoom(zoom)) }
        if let stabilization { steps.append(.stabilization(stabilization)) }
        if let mode { steps.append(.mode(mode)) }
        if let whiteBalance { steps.append(.whiteBalance(whiteBalance)) }
        return steps
    }

    /// Reads a stored document. A document from a newer app version is ignored rather than
    /// half-understood; an unreadable one is ignored too. Older versions migrate here.
    static func decode(_ data: Data) -> CameraSettingsDocument? {
        struct Probe: Decodable { var version: Int? }
        guard let probe = try? JSONDecoder().decode(Probe.self, from: data) else { return nil }
        let version = probe.version ?? 0
        guard version <= currentVersion else { return nil }
        guard var doc = try? JSONDecoder().decode(CameraSettingsDocument.self, from: data) else { return nil }
        // Version 0 (no version field) had the same fields; nothing to convert yet.
        doc.version = currentVersion
        return doc
    }

    func encoded() -> Data? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return try? e.encode(self)
    }
}

/// Where the settings document lives (UserDefaults, one JSON blob).
final class CameraSettingsStore: @unchecked Sendable {
    static let standard = CameraSettingsStore(defaults: .standard)

    private let defaults: UserDefaults
    let key: String
    private let lock = NSLock()

    init(defaults: UserDefaults, key: String = "cameraSettings") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> CameraSettingsDocument? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return CameraSettingsDocument.decode(data)
    }

    func save(_ doc: CameraSettingsDocument) {
        guard let data = doc.encoded() else { return }
        defaults.set(data, forKey: key)
    }

    /// Changes part of the document, keeping the rest.
    func update(_ change: (inout CameraSettingsDocument) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var doc = load() ?? CameraSettingsDocument()
        change(&doc)
        save(doc)
    }
}

// MARK: - The engine's side: restore at start, save on change

/// Restores the document once per launch, then saves camera choices a second after they settle.
@MainActor
final class CameraSettingsKeeper {
    let store: CameraSettingsStore
    private(set) var restored = false
    private var saveTask: Task<Void, Never>?

    init(store: CameraSettingsStore = .standard) { self.store = store }

    func markRestored() { restored = true }

    func scheduleSave(_ make: @escaping @MainActor () -> CameraSettingsDocument?) {
        saveTask?.cancel()
        saveTask = Task { [store] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let fresh = make() else { return }
            store.update { doc in
                let audio = doc.audio   // the audio owner saves its own part
                doc = fresh
                doc.audio = audio
            }
        }
    }
}

extension CameraController {
    /// The sticky choices as they are now (audio is saved by `CameraAudio`).
    func settingsDocument() -> CameraSettingsDocument {
        var doc = CameraSettingsDocument()
        doc.mode = mode.rawValue.lowercased()
        doc.facing = position == .front ? "front" : "back"
        doc.zoom = (Double(displayZoom) * 100).rounded() / 100
        doc.videoFormat = videoFormat.rawValue
        doc.stabilization = digitalStabilization
        doc.whiteBalance = whiteBalanceManual
            ? .init(mode: "manual", kelvin: whiteBalanceKelvin, tint: whiteBalanceTint)
            : .init(mode: "auto")
        return doc
    }

    /// At engine start, once per launch: put the saved choices back through the same setters
    /// the camera screen uses, then start saving changes.
    func restoreSettingsOnce() {
        guard !settingsKeeper.restored else { return }
        settingsKeeper.markRestored()
        if let doc = settingsKeeper.store.load(), !isRecording {
            for step in doc.restoreSteps { apply(step) }
        }
        autosaveSettings()
    }

    private func apply(_ step: CameraSettingsDocument.Step) {
        switch step {
        case .facing(let side):
            if (side == "front") != (position == .front) { flipCamera() }
        case .videoFormat(let text):
            if let f = VideoFormat(rawValue: text), supportedFormats.contains(f), videoRequest.shorthand != f { applyVideoFormat(f) }
        case .zoom(let z):
            setZoom(CGFloat(z) / displayMultiplier)
        case .stabilization(let on):
            setDigitalStabilization(on)
        case .mode(let m):
            if let mode = Mode(rawValue: m.capitalized) { self.mode = mode }
        case .whiteBalance(let wb):
            if wb.mode == "manual", let k = wb.kelvin {
                setWhiteBalance(kelvin: k, tint: wb.tint ?? 0)
            }
        }
    }

    /// Saves the document a second after any sticky choice changes.
    private func autosaveSettings() {
        withObservationTracking {
            _ = settingsDocument()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.settingsKeeper.scheduleSave { [weak self] in self?.settingsDocument() }
                self.autosaveSettings()
            }
        }
    }
}
#endif
