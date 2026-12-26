import AVFoundation
import Observation

// Slate, markers and a JSON sidecar for each take. The slate (title, scene, take, notes) is
// set before recording and written into the movie's common metadata; markers are time offsets
// added during the recording. Photos may drop custom movie metadata, so every take also gets
// a sidecar JSON file in the app's Documents/Takes folder, named after the movie.

public struct TakeSlate: Codable, Equatable, Sendable {
    public var title = ""
    public var scene = ""
    public var take = 1
    public var notes = ""

    /// "Title · Scene 4 · Take 2", leaving out what isn't set.
    public var heading: String {
        var parts: [String] = []
        if !title.isEmpty { parts.append(title) }
        if !scene.isEmpty { parts.append("Scene \(scene)") }
        parts.append("Take \(take)")
        return parts.joined(separator: " · ")
    }

    /// The movie's embedded metadata. QuickTime keys, since the movie file output writes a
    /// QuickTime file (players show them under their common names: title, description, software).
    public var movieMetadata: [(AVMetadataIdentifier, String)] {
        var items: [(AVMetadataIdentifier, String)] = [(.quickTimeMetadataTitle, heading), (.quickTimeMetadataSoftware, CameraHost.name)]
        if !notes.isEmpty { items.append((.quickTimeMetadataDescription, notes)) }
        var tags: [String] = []
        if !title.isEmpty { tags.append("title=\(title)") }
        if !scene.isEmpty { tags.append("scene=\(scene)") }
        tags.append("take=\(take)")
        items.append((.quickTimeMetadataComment, tags.joined(separator: "; ")))
        return items
    }

    public var json: [String: Any] { ["title": title, "scene": scene, "take": take, "notes": notes] }
}

public struct TakeMarker: Codable, Equatable, Sendable {
    /// Seconds from the start of the recording.
    public var seconds: Double
    public var label: String
}

/// The sidecar written next to each take.
public struct TakeSidecar: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = Self.currentVersion
    /// The movie's file name as recorded (Photos renames it on import).
    public var file: String
    public var startedAt: Date
    public var durationSeconds: Double?
    public var slate: TakeSlate
    public var markers: [TakeMarker]
    public var videoFormat: String?
    public var audioInput: String?
    public var audioStereo: Bool?
    public var audioClipped: Bool?
    public var savedToPhotos: Bool?
    public var endedEarly: String?
    /// Channels really recorded (1 mono, 2 stereo), from the file itself.
    public var audioChannels: Int?

    enum CodingKeys: String, CodingKey {
        case version, file, slate, markers
        case startedAt = "started_at", durationSeconds = "duration_seconds", videoFormat = "video_format"
        case audioInput = "audio_input", audioStereo = "audio_stereo", audioClipped = "audio_clipped"
        case savedToPhotos = "saved_to_photos", endedEarly = "ended_early", audioChannels = "audio_channels"
    }

    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public func encoded() throws -> Data { try Self.encoder.encode(self) }

    /// The sidecar's name for a movie: "Capture-….mov" → "Capture-….json".
    public static func fileName(forMovie movie: String) -> String {
        ((movie as NSString).deletingPathExtension) + ".json"
    }

    public var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: encoded())) as? [String: Any] ?? [:]
    }
}

public enum TakeError: LocalizedError, Equatable {
    case notRecording
    case badTake
    case tooManyMarkers

    public var errorDescription: String? {
        switch self {
        case .notRecording: return "Markers can only be added while recording. Start a recording first."
        case .badTake: return "take must be a whole number from 1 to 9999."
        case .tooManyMarkers: return "This take already has \(TakeLog.maxMarkers) markers."
        }
    }
}

/// The slate and the take in progress, as plain values.
public struct TakeLog: Equatable, Sendable {
    public struct Active: Equatable, Sendable {
        public var file: String
        public var startedAt: Date
        /// When AVFoundation confirmed the file started; marker times count from here.
        var confirmedAt: Date?
        public var slate: TakeSlate
        public var markers: [TakeMarker] = []
        var videoFormat: String?
        var audioInput: String?
        var audioStereo: Bool?
    }

    public static let maxMarkers = 500

    public var slate = TakeSlate()
    public private(set) var active: Active?
    public private(set) var last: TakeSidecar?

    public var isRecording: Bool { active != nil }

    /// Updates the slate. Values left nil stay as they are.
    mutating func setSlate(title: String? = nil, scene: String? = nil, take: Int? = nil, notes: String? = nil) throws {
        if let take, !(1...9999).contains(take) { throw TakeError.badTake }
        if let title { slate.title = String(title.prefix(200)) }
        if let scene { slate.scene = String(scene.prefix(50)) }
        if let take { slate.take = take }
        if let notes { slate.notes = String(notes.prefix(2000)) }
        // During a take, the sidecar follows the new slate (the movie's own metadata was set at its start).
        if active != nil { active?.slate = slate }
    }

    mutating func begin(file: String, at date: Date, videoFormat: String?, audioInput: String?, audioStereo: Bool?) {
        active = Active(file: file, startedAt: date, slate: slate, videoFormat: videoFormat,
                        audioInput: audioInput, audioStereo: audioStereo)
    }

    mutating func confirmStart(at date: Date) {
        if active?.confirmedAt == nil { active?.confirmedAt = date }
    }

    @discardableResult
    mutating func addMarker(_ label: String, at date: Date) throws -> TakeMarker {
        guard let a = active else { throw TakeError.notRecording }
        guard a.markers.count < Self.maxMarkers else { throw TakeError.tooManyMarkers }
        let origin = a.confirmedAt ?? a.startedAt
        let seconds = (max(0, date.timeIntervalSince(origin)) * 1000).rounded() / 1000
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = TakeMarker(seconds: seconds, label: text.isEmpty ? "Marker \(a.markers.count + 1)" : String(text.prefix(200)))
        active?.markers.append(marker)
        return marker
    }

    /// Ends the take. A take that produced a file gets a sidecar and moves the slate to the
    /// next take number; a failed one is dropped and keeps the number.
    mutating func finish(duration: Double?, savedToPhotos: Bool?, endedEarly: String?, audioClipped: Bool?, produced: Bool,
                         audioChannels: Int? = nil) -> TakeSidecar? {
        guard let a = active else { return nil }
        active = nil
        guard produced else { return nil }
        let sidecar = TakeSidecar(file: a.file, startedAt: a.confirmedAt ?? a.startedAt, durationSeconds: duration,
                                  slate: a.slate, markers: a.markers, videoFormat: a.videoFormat,
                                  audioInput: a.audioInput, audioStereo: a.audioStereo, audioClipped: audioClipped,
                                  savedToPhotos: savedToPhotos, endedEarly: endedEarly, audioChannels: audioChannels)
        last = sidecar
        if slate.take < 9999 { slate.take += 1 }
        return sidecar
    }
}

/// The engine's take bookkeeping: the slate, markers, the movie metadata and the sidecar file.
@MainActor
@Observable
public final class CameraTakes {
    public private(set) var log = TakeLog()
    /// Where the last sidecar was written, or why it couldn't be.
    public private(set) var lastSidecarPath: String?
    public private(set) var lastSidecarError: String?

    @ObservationIgnored public let folder: URL

    init(folder: URL = CameraTakes.defaultFolder) { self.folder = folder }

    public nonisolated static var defaultFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Takes", isDirectory: true)
    }

    public var slate: TakeSlate { log.slate }

    public func setSlate(title: String? = nil, scene: String? = nil, take: Int? = nil, notes: String? = nil) throws {
        try log.setSlate(title: title, scene: scene, take: take, notes: notes)
    }

    public func addMarker(_ label: String) throws -> TakeMarker { try log.addMarker(label, at: Date()) }

    /// Starts a take and returns the movie's embedded metadata.
    func begin(file: String, videoFormat: String?, audioInput: String?, audioStereo: Bool?) -> [AVMetadataItem] {
        log.begin(file: file, at: Date(), videoFormat: videoFormat, audioInput: audioInput, audioStereo: audioStereo)
        return log.slate.movieMetadata.map { id, value in
            let item = AVMutableMetadataItem()
            item.identifier = id
            item.value = value as NSString
            item.extendedLanguageTag = "und"
            return item
        }
    }

    func confirmStart() { log.confirmStart(at: Date()) }

    func finish(_ result: Result<RecordingResult, CameraOperationError>, audioClipped: Bool?) {
        let video = try? result.get()
        guard let sidecar = log.finish(duration: video?.seconds, savedToPhotos: video?.save.isSaved,
                                       endedEarly: video?.endedEarly, audioClipped: audioClipped, produced: video != nil,
                                       audioChannels: video?.audioChannels) else { return }
        write(sidecar)
    }

    private func write(_ sidecar: TakeSidecar) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(TakeSidecar.fileName(forMovie: sidecar.file))
            try sidecar.encoded().write(to: url, options: .atomic)
            lastSidecarPath = url.path
            lastSidecarError = nil
        } catch {
            lastSidecarPath = nil
            lastSidecarError = "Couldn't write the take's sidecar: \(error.localizedDescription)"
        }
    }

    public var stateJSON: [String: Any] {
        var s: [String: Any] = ["slate": log.slate.json]
        if let a = log.active { s["markers"] = a.markers.count }
        if let last = log.last {
            var t = last.json
            if let path = lastSidecarPath { t["sidecar"] = (path as NSString).lastPathComponent }
            s["last_take"] = t
        }
        if let e = lastSidecarError { s["sidecar_problem"] = e }
        return s
    }
}

#if os(iOS)
// MARK: - Recording hooks (called from CameraController's recording path)

extension CameraController {
    /// Just before AVFoundation starts recording to `url`: freezes the audio route, starts the
    /// take, and returns the metadata to embed in the movie.
    func takeWillStart(url: URL) -> [AVMetadataItem] {
        audio.recordingWillStart()
        return takes.begin(file: url.lastPathComponent, videoFormat: videoFormat.rawValue,
                           audioInput: audio.current?.name, audioStereo: audio.stereo != nil)
    }

    /// AVFoundation confirmed the file started: markers count from now.
    func takeDidStart() { takes.confirmStart() }

    /// The recording ended (or failed): writes the sidecar and unfreezes the audio route.
    func takeDidFinish(_ result: Result<RecordingResult, CameraOperationError>) {
        takes.finish(result, audioClipped: audio.clippedThisTake)
        audio.recordingDidStop()
    }
}
#endif
