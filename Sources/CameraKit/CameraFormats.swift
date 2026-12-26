import Foundation

// The camera's formats as plain values: what a lens can record (a table built from
// `AVCaptureDevice.formats`), what a caller asks for, and the solver that picks the format for a
// request or says why there is none. Nothing here touches AVFoundation, so the solver is
// tested over made-up format tables (see CameraFormatTests). CameraFormats+AVFoundation.swift
// builds the table from a real device.

// MARK: - Vocabulary

/// Frame size class. A 4:3 format of the same class is wider than tall in the same way
/// (HD 4:3 is 1920×1440, 4K 4:3 is about 4032×3024).
public enum VideoResolution: String, CaseIterable, Sendable, Comparable {
    case hd720 = "720p", hd = "HD", uhd = "4K"

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }

    /// The 16:9 frame of this class.
    public var width: Int { switch self { case .hd720: 1280; case .hd: 1920; case .uhd: 3840 } }
    public var height: Int { switch self { case .hd720: 720; case .hd: 1080; case .uhd: 2160 } }

    /// "4k", "UHD", "2160p", "HD", "1080p", "FHD", "720p"…
    public init?(parsing text: String) {
        switch text.lowercased().filter({ !$0.isWhitespace }) {
        case "4k", "uhd", "2160", "2160p", "4kuhd": self = .uhd
        case "hd", "fhd", "fullhd", "1080", "1080p": self = .hd
        case "720", "720p", "hd720": self = .hd720
        default: return nil
        }
    }

    /// The class a frame size belongs to, by its long edge.
    public static func of(width: Int, height: Int) -> VideoResolution? {
        switch max(width, height) {
        case 1200...1350: return .hd720
        case 1800...2100: return .hd
        case 3700...4300: return .uhd
        default: return nil
        }
    }
}

public enum VideoAspect: String, CaseIterable, Sendable {
    case wide = "16:9"
    /// 4:3, the sensor's full area ("open gate").
    case standard = "4:3"

    public init?(parsing text: String) {
        switch text.lowercased().filter({ !$0.isWhitespace }) {
        case "16:9", "16x9", "wide": self = .wide
        case "4:3", "4x3", "opengate", "open_gate", "fullsensor": self = .standard
        default: return nil
        }
    }

    public static func of(width: Int, height: Int) -> VideoAspect? {
        guard width > 0, height > 0 else { return nil }
        let r = Double(max(width, height)) / Double(min(width, height))
        if abs(r - 16.0 / 9) < 0.06 { return .wide }
        if abs(r - 4.0 / 3) < 0.06 { return .standard }
        return nil
    }
}

/// The picture's colour: standard range, 10-bit HDR (HLG), or Apple Log for grading.
public enum VideoColor: String, CaseIterable, Sendable {
    case sdr, hdr, log, log2

    public var label: String {
        switch self {
        case .sdr: "SDR"
        case .hdr: "HDR (HLG)"
        case .log: "Apple Log"
        case .log2: "Apple Log 2"
        }
    }

    public var isLog: Bool { self == .log || self == .log2 }

    public init?(parsing text: String) {
        switch text.lowercased().replacingOccurrences(of: " ", with: "_") {
        case "sdr", "rec709", "standard": self = .sdr
        case "hdr", "hlg", "dolby_vision", "hdr10": self = .hdr
        case "log", "apple_log", "applelog": self = .log
        case "log2", "log_2", "apple_log_2", "apple_log2", "applelog2": self = .log2
        default: return nil
        }
    }
}

/// How the movie is compressed. HDR and Log are 10-bit, which H.264 can't carry.
public enum VideoCodec: String, CaseIterable, Sendable {
    case hevc, h264
    case proRes422HQ = "prores_422_hq", proRes422 = "prores_422", proRes422LT = "prores_422_lt", proRes422Proxy = "prores_422_proxy"

    public var isProRes: Bool { ![.hevc, .h264].contains(self) }
    public var tenBit: Bool { self != .h264 }

    public var label: String {
        switch self {
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .proRes422HQ: "ProRes 422 HQ"
        case .proRes422: "ProRes 422"
        case .proRes422LT: "ProRes 422 LT"
        case .proRes422Proxy: "ProRes 422 Proxy"
        }
    }

    /// The codec's four-character code (AVVideoCodecType's value).
    public var fourCC: String {
        switch self {
        case .hevc: "hvc1"
        case .h264: "avc1"
        case .proRes422HQ: "apch"
        case .proRes422: "apcn"
        case .proRes422LT: "apcs"
        case .proRes422Proxy: "apco"
        }
    }

    public init?(fourCC: String) {
        guard let c = Self.allCases.first(where: { $0.fourCC == fourCC }) else { return nil }
        self = c
    }

    /// Megabits a second at 3840×2160, 29.97 fps (Apple ProRes white paper). Scales with pixels × fps.
    public var uhdMegabits: Double? {
        switch self {
        case .proRes422HQ: 707
        case .proRes422: 471
        case .proRes422LT: 328
        case .proRes422Proxy: 145
        case .hevc, .h264: nil
        }
    }

    public init?(parsing text: String) {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ".", with: "")
        switch t {
        case "hevc", "h265", "hvc1": self = .hevc
        case "h264", "avc", "avc1": self = .h264
        case "prores", "prores_hq", "prores_422_hq", "prores422hq": self = .proRes422HQ
        case "prores_422", "prores422": self = .proRes422
        case "prores_lt", "prores_422_lt", "prores422lt": self = .proRes422LT
        case "prores_proxy", "prores_422_proxy", "prores422proxy": self = .proRes422Proxy
        default: return nil
        }
    }
}

/// AVCaptureColorSpace, by its raw value.
public enum CaptureColorSpace: Int, CaseIterable, Sendable, Comparable {
    case sRGB = 0, p3 = 1, hlg = 2, appleLog = 3, appleLog2 = 4

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var name: String {
        switch self {
        case .sRGB: "sRGB"
        case .p3: "P3_D65"
        case .hlg: "HLG_BT2020"
        case .appleLog: "AppleLog"
        case .appleLog2: "AppleLog2"
        }
    }

    public var color: VideoColor {
        switch self {
        case .sRGB, .p3: .sdr
        case .hlg: .hdr
        case .appleLog: .log
        case .appleLog2: .log2
        }
    }
}

/// Video stabilization modes callers can ask for (AVCaptureVideoStabilizationMode).
public enum StabilizationMode: String, CaseIterable, Sendable {
    case off, standard, cinematic
    case cinematicExtended = "cinematic_extended"
    case cinematicExtendedEnhanced = "cinematic_extended_enhanced"
    /// iOS 26 and later.
    case lowLatency = "low_latency"

    /// AVCaptureVideoStabilizationMode's raw value.
    public var avRawValue: Int {
        switch self {
        case .off: 0
        case .standard: 1
        case .cinematic: 2
        case .cinematicExtended: 3
        case .cinematicExtendedEnhanced: 5
        case .lowLatency: 6
        }
    }

    public init?(avRawValue: Int) {
        guard let m = Self.allCases.first(where: { $0.avRawValue == avRawValue }) else { return nil }
        self = m
    }

    public init?(parsing text: String) {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
        if let m = StabilizationMode(rawValue: t) { self = m; return }
        switch t {
        case "on", "true", "standard_on": self = .standard
        case "false", "none": self = .off
        case "extended": self = .cinematicExtended
        case "enhanced", "extended_enhanced", "action": self = .cinematicExtendedEnhanced
        default: return nil
        }
    }
}

public struct PixelSize: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var pixels: Int { width * height }
    public var megapixels: Double { Double(pixels) / 1_000_000 }
    /// Whole megapixels, the way Apple names them: 12, 24, 48 (8064×6048 is 48.8).
    public var megapixelsLabel: Int { Int(megapixels) }
    /// The 24 MP class (e.g. 5712×4284): iOS delivers it only through deferred photo processing.
    public var needsDeferredDelivery: Bool { megapixels > 16 && megapixels < 36 }
}

/// Four-character code of a pixel format, e.g. "420v".
public func fourCCString(_ code: UInt32) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> UInt32($0)) }
    let printable = bytes.allSatisfy { $0 >= 32 && $0 < 127 }
    return printable ? String(decoding: bytes, as: UTF8.self) : String(code)
}

public func fourCCCode(_ text: String) -> UInt32 {
    text.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
}

// MARK: - One lens's formats

/// One `AVCaptureDevice.Format`, reduced to what choosing a format needs.
public struct FormatInfo: Equatable, Sendable {
    /// Position in the device's `formats`.
    public var index: Int
    public var width: Int
    public var height: Int
    public var fpsRanges: [ClosedRange<Double>]
    public var pixelFormat: UInt32
    public var colorSpaces: Set<CaptureColorSpace> = [.sRGB]
    public var videoHDR = false
    public var binned = false
    public var highPhotoQuality = false
    public var highestPhotoQuality = false
    public var photoSizes: [PixelSize] = []
    public var stabilization: Set<StabilizationMode> = [.off]

    public var pixelFormatName: String { fourCCString(pixelFormat) }

    /// Bayer sensor data (ProRes RAW), not a picture that can be encoded as HEVC or ProRes 422.
    public var isBayerRAW: Bool { ["btp2", "bp16", "bp64", "rgg4", "grb4", "bgg4", "gbr4"].contains(pixelFormatName) }

    public var bitDepth: Int {
        if isBayerRAW { return 12 }
        return ["x420", "xf20", "x422", "xf22", "x444", "xf44", "&xv0", "&xf0", "&xv2"].contains(pixelFormatName) ? 10 : 8
    }

    public var resolution: VideoResolution? { VideoResolution.of(width: width, height: height) }
    public var aspect: VideoAspect? { VideoAspect.of(width: width, height: height) }
    public var maxFPS: Double { fpsRanges.map(\.upperBound).max() ?? 0 }
    public var largestPhoto: PixelSize? { photoSizes.max { $0.pixels < $1.pixels } }

    public func supports(fps: Int) -> Bool {
        fpsRanges.contains { $0.lowerBound <= Double(fps) + 0.1 && $0.upperBound >= Double(fps) - 0.1 }
    }

    public func supports(_ color: VideoColor) -> Bool {
        switch color {
        case .sdr: return colorSpaces.isEmpty || colorSpaces.contains(.sRGB) || colorSpaces.contains(.p3)
        case .hdr: return bitDepth == 10 && colorSpaces.contains(.hlg)
        case .log: return colorSpaces.contains(.appleLog)
        case .log2: return colorSpaces.contains(.appleLog2)
        }
    }

    /// The colour space to set for `color` on this format.
    public func colorSpace(for color: VideoColor) -> CaptureColorSpace {
        switch color {
        case .sdr: return colorSpaces.contains(.p3) ? .p3 : .sRGB
        case .hdr: return .hlg
        case .log: return .appleLog
        case .log2: return .appleLog2
        }
    }

    /// Recordable as ordinary video (not RAW sensor data, a known size and shape).
    public var isVideo: Bool { !isBayerRAW && resolution != nil && aspect != nil }
}

/// What isn't in the format table but changes the answer.
public struct FormatEnvironment: Equatable, Sendable {
    /// "the main lens", "the front camera"… used in messages.
    public var lens = "this lens"
    /// Apple Log 2 is an iOS 26 colour space.
    public var appleLog2API = false
    /// The low-latency stabilization mode is iOS 26.
    public var lowLatencyStabilizationAPI = false
    public var systemVersion = ""
}

// MARK: - Requests

/// The legacy shorthand "4K 30": a resolution and a frame rate. Any rate parses ("4K 120",
/// "1080p60"), and the eight old names are still the `allCases` the settings picker falls back to.
public struct CameraVideoFormat: RawRepresentable, Hashable, Identifiable, Sendable {
    public let resolution: VideoResolution
    private let rate: Int

    public init(_ resolution: VideoResolution, _ fps: Int) {
        self.resolution = resolution
        self.rate = fps
    }

    public init?(rawValue: String) {
        guard let parsed = Self.parse(rawValue) else { return nil }
        self = parsed
    }

    public var rawValue: String { "\(resolution.rawValue) \(rate)" }
    public var id: String { rawValue }
    public var fps: Int32 { Int32(rate) }
    /// 16:9 width of the resolution (kept for older callers).
    public var width: Int32 { Int32(resolution.width) }

    public static let uhd24 = Self(.uhd, 24), uhd25 = Self(.uhd, 25), uhd30 = Self(.uhd, 30), uhd60 = Self(.uhd, 60)
    public static let hd24 = Self(.hd, 24), hd25 = Self(.hd, 25), hd30 = Self(.hd, 30), hd60 = Self(.hd, 60)
    public static let allCases: [Self] = [.uhd24, .uhd25, .uhd30, .uhd60, .hd24, .hd25, .hd30, .hd60]

    /// "4K 30", "4K120", "4k 120fps", "1080p60", "HD 24", "UHD 30", "720p 240".
    public static func parse(_ text: String) -> CameraVideoFormat? {
        var t = text.lowercased().trimmingCharacters(in: .whitespaces)
        if t.hasSuffix("fps") { t = String(t.dropLast(3)).trimmingCharacters(in: .whitespaces) }
        let digits = t.reversed().prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3, let fps = Int(String(digits.reversed())), fps > 0 else { return nil }
        var head = String(t.dropLast(digits.count)).trimmingCharacters(in: .whitespaces)
        if head.hasSuffix("@") || head.hasSuffix("/") { head = String(head.dropLast()).trimmingCharacters(in: .whitespaces) }
        guard let res = VideoResolution(parsing: head) else { return nil }
        return CameraVideoFormat(res, fps)
    }
}

/// Everything a video format is chosen by.
public struct VideoRequest: Equatable, Sendable {
    public var resolution: VideoResolution = .uhd
    public var fps = 30
    public var color: VideoColor = .sdr
    public var codec: VideoCodec = .hevc
    public var aspect: VideoAspect = .wide

    public var shorthand: CameraVideoFormat { CameraVideoFormat(resolution, fps) }
    /// "4K 120", "4K 30 4:3 Apple Log".
    public var label: String {
        var s = shorthand.rawValue
        if aspect != .wide { s += " \(aspect.rawValue)" }
        if color != .sdr { s += " \(color.label)" }
        return s
    }

    /// The parts of a `set_video_format` call, as text, each optional.
    public struct Changes: Equatable, Sendable {
        public init(format: String? = nil, resolution: String? = nil, fps: Int? = nil,
                    color: String? = nil, codec: String? = nil, aspect: String? = nil) {
            self.format = format
            self.resolution = resolution
            self.fps = fps
            self.color = color
            self.codec = codec
            self.aspect = aspect
        }

        public var format: String?
        public var resolution: String?
        public var fps: Int?
        public var color: String?
        public var codec: String?
        public var aspect: String?
    }

    /// `self` with `changes` applied: shorthand first, then the separate fields. Throws when a
    /// value isn't understood or contradicts another. Notes say what changed by itself.
    public func applying(_ changes: Changes) throws -> (request: VideoRequest, notes: [String]) {
        var r = self
        var notes: [String] = []
        func given(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s.lowercased() != "keep" else { return nil }
            return s
        }
        if let f = given(changes.format) {
            guard let parsed = CameraVideoFormat.parse(f) else {
                throw FormatRefusal("format \"\(f)\" isn't understood. Use a resolution and a frame rate, like \"4K 30\", \"HD 120\" or \"4K 120\".")
            }
            r.resolution = parsed.resolution
            r.fps = Int(parsed.fps)
        }
        if let s = given(changes.resolution) {
            guard let v = VideoResolution(parsing: s) else { throw FormatRefusal("resolution must be one of: 720p, HD, 4K.") }
            r.resolution = v
        }
        if let fps = changes.fps {
            guard (1...240).contains(fps) else { throw FormatRefusal("fps must be between 1 and 240.") }
            r.fps = fps
        }
        if let s = given(changes.aspect) {
            guard let v = VideoAspect(parsing: s) else { throw FormatRefusal("aspect must be 16:9 or 4:3.") }
            r.aspect = v
        }
        let codecGiven = given(changes.codec)
        if let s = codecGiven {
            guard let v = VideoCodec(parsing: s) else {
                throw FormatRefusal("codec must be one of: \(VideoCodec.allCases.map(\.rawValue).joined(separator: ", ")).")
            }
            r.codec = v
        }
        if let s = given(changes.color) {
            guard let v = VideoColor(parsing: s) else { throw FormatRefusal("color must be sdr, hdr, log or log2.") }
            r.color = v
        }
        if r.color != .sdr, r.codec == .h264 {
            if codecGiven != nil {
                throw FormatRefusal("H.264 is 8-bit only, so \(r.color.label) needs hevc or a ProRes codec.")
            }
            r.codec = .hevc
            notes.append("\(r.color.label) is 10-bit, which H.264 can't carry: the codec is now HEVC.")
        }
        return (r, notes)
    }
}

/// Why a request can't be met. The text goes to the caller as-is.
public struct FormatRefusal: LocalizedError, Equatable, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

/// The format picked for a request, and how to set it.
struct FormatChoice: Equatable, Sendable {
    var format: FormatInfo
    var request: VideoRequest
    var colorSpace: CaptureColorSpace
    var notes: [String] = []
    /// Set when this is a stand-in for a request the lens can't do: says what was taken instead.
    var fallback: String?
}

/// The format the camera is really running, read back from the device.
public struct ActiveFormat: Equatable, Sendable {
    public var info: FormatInfo
    public var fps: Int
    public var colorSpace: CaptureColorSpace
    /// Photo mode's format (a photo format), not the video one.
    public var forPhotos: Bool
    public var lens: String

    public var shorthand: CameraVideoFormat? { info.resolution.map { CameraVideoFormat($0, fps) } }
}

// MARK: - Solver

public enum FormatSolver {
    /// Frame rates worth offering by name.
    public static let standardFPS = [24, 25, 30, 50, 60, 100, 120, 240]
    /// Above this, frames are for slow motion; the live view should not try to keep up.
    public static let highFrameRate = 61

    /// The best format for `request`, or why there is none on this lens.
    static func solve(_ request: VideoRequest, in table: [FormatInfo], env: FormatEnvironment = .init(),
                      stabilization: StabilizationMode = .off) -> Result<FormatChoice, FormatRefusal> {
        let r = request
        if r.color == .log2, !env.appleLog2API {
            return .failure(FormatRefusal("Apple Log 2 needs iOS 26 or later\(env.systemVersion.isEmpty ? "" : "; this iPhone runs iOS \(env.systemVersion)")."))
        }
        if r.color != .sdr, r.codec == .h264 {
            return .failure(FormatRefusal("H.264 is 8-bit only, so \(r.color.label) needs hevc or a ProRes codec."))
        }
        let video = table.filter(\.isVideo)
        guard !video.isEmpty else { return .failure(FormatRefusal("\(env.lens.capitalizedFirst) reports no video formats.")) }

        let sized = video.filter { $0.resolution == r.resolution && $0.aspect == r.aspect }
        guard !sized.isEmpty else {
            return .failure(FormatRefusal("\(env.lens.capitalizedFirst) has no \(r.resolution.rawValue) \(r.aspect.rawValue) format. It offers: \(sizesOffered(video))."))
        }
        let timed = sized.filter { $0.supports(fps: r.fps) }
        guard !timed.isEmpty else {
            let top = Int(sized.map(\.maxFPS).max() ?? 0)
            var why = "\(r.shorthand.rawValue)\(r.aspect == .wide ? "" : " \(r.aspect.rawValue)") isn't available on \(env.lens): "
            why += Double(r.fps) > Double(top) ? "\(r.resolution.rawValue) goes up to \(top) fps here." : "\(r.resolution.rawValue) runs at \(rates(sized, color: nil)) fps here."
            if let hint = hint(for: r) { why += " " + hint }
            return .failure(FormatRefusal(why))
        }
        let colored = timed.filter { $0.supports(r.color) }
        guard !colored.isEmpty else { return .failure(colorRefusal(r, video: video, env: env)) }
        let coded = r.codec.isProRes ? colored.filter { $0.bitDepth == 10 } : colored
        guard !coded.isEmpty else {
            if !video.contains(where: { $0.bitDepth == 10 }) {
                return .failure(FormatRefusal("ProRes isn't available on \(env.lens): it needs a 10-bit format (iPhone 13 Pro or later)."))
            }
            let offered = offeredLabels(video, color: r.color, codec: r.codec, aspect: r.aspect, env: env)
            return .failure(FormatRefusal("ProRes isn't offered at \(r.label) on \(env.lens)" + (offered.isEmpty ? "." : "; it is at: \(offered.joined(separator: ", "))." )))
        }
        guard let best = coded.max(by: { score($0, r, stabilization) < score($1, r, stabilization) }) else {
            return .failure(FormatRefusal("No format fits."))
        }
        var notes: [String] = []
        if r.fps >= highFrameRate {
            notes.append("\(r.fps) fps is for slow motion: the file plays at \(r.fps) fps unless an editor slows it down. The live view still sends every frame it can, so expect more heat and battery use.")
        }
        if best.binned { notes.append("At \(r.shorthand.rawValue) the sensor bins pixels: a little less detail, better in low light.") }
        return .success(FormatChoice(format: best, request: r, colorSpace: best.colorSpace(for: r.color), notes: notes))
    }

    /// The closest thing to `request` this lens can do: the request itself, else a lower frame
    /// rate, then SDR, then 16:9, then a smaller size. For lens changes, which must not fail.
    static func nearest(_ request: VideoRequest, in table: [FormatInfo], env: FormatEnvironment = .init(),
                        stabilization: StabilizationMode = .off) -> FormatChoice? {
        if case .success(let c) = solve(request, in: table, env: env, stabilization: stabilization) { return c }
        let codecs = request.codec.isProRes ? [request.codec, .hevc] : [request.codec]
        let colors = request.color == .sdr ? [VideoColor.sdr] : [request.color, .sdr]
        let aspects = request.aspect == .wide ? [VideoAspect.wide] : [request.aspect, .wide]
        let sizes = [request.resolution] + VideoResolution.allCases.filter { $0 < request.resolution }.reversed()
        let rates = [request.fps] + standardFPS.filter { $0 < request.fps }.reversed()
        for codec in codecs {
            for color in colors {
                for aspect in aspects {
                    for size in sizes {
                        for fps in rates {
                            var r = request
                            (r.codec, r.color, r.aspect, r.resolution, r.fps) = (codec, color, aspect, size, fps)
                            if r.color != .sdr, r.codec == .h264 { r.codec = .hevc }
                            guard !candidates(r, in: table, env: env).isEmpty else { continue }   // skip the refusal text
                            if case .success(var c) = solve(r, in: table, env: env, stabilization: stabilization) {
                                c.fallback = "\(env.lens.capitalizedFirst) can't do \(request.label)\(request.codec.isProRes ? " in \(request.codec.label)" : ""): using \(r.label)\(r.codec != request.codec ? " in \(r.codec.label)" : "") instead."
                                return c
                            }
                        }
                    }
                }
            }
        }
        return nil
    }

    /// The formats that can record `r`, with no messages: what refusals use to list what *is*
    /// offered. It must never call `solve` (whose refusals call this), or the two recurse forever.
    static func candidates(_ r: VideoRequest, in table: [FormatInfo], env: FormatEnvironment = .init()) -> [FormatInfo] {
        if r.color == .log2, !env.appleLog2API { return [] }
        if r.color != .sdr, r.codec == .h264 { return [] }
        return table.filter {
            $0.isVideo && $0.resolution == r.resolution && $0.aspect == r.aspect && $0.supports(fps: r.fps)
                && $0.supports(r.color) && (!r.codec.isProRes || $0.bitDepth == 10)
        }
    }

    /// Higher is better. Picks the pixel format the colour and codec want, then full sensor
    /// readout, then the exact frame size.
    static func score(_ f: FormatInfo, _ r: VideoRequest, _ stabilization: StabilizationMode = .off) -> Int {
        var s = 0
        let px = f.pixelFormatName
        if r.codec.isProRes {
            s += px == "x422" ? 40 : f.bitDepth == 10 ? 20 : 0
        } else {
            switch r.color {
            case .sdr: s += px == "420v" ? 40 : px == "420f" ? 30 : f.bitDepth == 8 ? 20 : 0
            case .hdr: s += px == "x420" ? 40 : f.bitDepth == 10 ? 20 : 0
            case .log, .log2: s += px == "x420" ? 40 : px == "x422" ? 30 : 0
            }
        }
        if !f.binned { s += 8 }
        if r.aspect == .wide, f.width == r.resolution.width, f.height == r.resolution.height { s += 4 }
        if stabilization != .off, f.stabilization.contains(stabilization) { s += 3 }
        if f.videoHDR, r.color == .sdr { s += 2 }
        if f.highestPhotoQuality { s += 1 }
        s += min((f.largestPhoto?.megapixelsLabel ?? 0) / 12, 4)
        if f.maxFPS > Double(r.fps) * 1.5 { s -= 1 }   // prefer the format made for this rate
        return s
    }

    /// Shorthand names ("4K 30", "HD 120") that work with the rest of `request` kept as is.
    /// `lens` is the single lens the multi-lens camera is zoomed to: what only it can record is
    /// offered too (see `needsSingleLens`).
    static func offered(_ request: VideoRequest, in table: [FormatInfo], alsoOn lens: [FormatInfo] = [],
                        env: FormatEnvironment = .init()) -> [CameraVideoFormat] {
        var out: [CameraVideoFormat] = []
        for res in [VideoResolution.uhd, .hd] {
            for fps in standardFPS {
                var r = request
                r.resolution = res
                r.fps = fps
                if !candidates(r, in: table, env: env).isEmpty || !candidates(r, in: lens, env: env).isEmpty {
                    out.append(r.shorthand)
                }
            }
        }
        return out
    }

    /// The multi-lens camera can offer less than its lenses. On an iPhone 13 it stops at 4K 30
    /// and HD 60 while the main lens alone records 4K 60 and HD 240 (found 2026-12-13), so those
    /// rates must move the session onto that one lens instead of being refused.
    static func needsSingleLens(_ r: VideoRequest, multiLens: [FormatInfo], lens: [FormatInfo],
                                env: FormatEnvironment = .init()) -> Bool {
        candidates(r, in: multiLens, env: env).isEmpty && !candidates(r, in: lens, env: env).isEmpty
    }

    // MARK: Messages

    private static func hint(for r: VideoRequest) -> String? {
        if r.resolution == .uhd, r.fps >= 100 { return "4K 120 needs the main lens on iPhone 16 Pro or later." }
        if r.fps >= 200 { return "240 fps is HD only, on the main or ultra wide lens." }
        if r.fps >= 100 { return "120 fps needs the main or ultra wide lens; the front and telephoto cameras usually stop at 60." }
        return nil
    }

    private static func colorRefusal(_ r: VideoRequest, video: [FormatInfo], env: FormatEnvironment) -> FormatRefusal {
        let anywhere = video.contains { $0.supports(r.color) }
        let device: String
        switch r.color {
        case .sdr: device = ""
        case .hdr: device = "It needs a 10-bit format (iPhone 12 or later)."
        case .log: device = "It needs iPhone 15 Pro or later, on the back camera."
        case .log2: device = "It needs iPhone 17 Pro or later."
        }
        guard anywhere else {
            return FormatRefusal("\(r.color.label) isn't available on \(env.lens). \(device)".trimmingCharacters(in: .whitespaces))
        }
        let offered = offeredLabels(video, color: r.color, codec: r.codec, aspect: r.aspect, env: env)
        return FormatRefusal("\(r.color.label) isn't offered at \(r.shorthand.rawValue)\(r.aspect == .wide ? "" : " \(r.aspect.rawValue)") on \(env.lens)"
                             + (offered.isEmpty ? "." : "; it is at: \(offered.joined(separator: ", ")).") )
    }

    /// "4K 24–60, HD 24–120" for a colour and codec.
    private static func offeredLabels(_ video: [FormatInfo], color: VideoColor, codec: VideoCodec, aspect: VideoAspect,
                                      env: FormatEnvironment) -> [String] {
        var out: [String] = []
        for res in VideoResolution.allCases.reversed() {
            let fpsList = standardFPS.filter { fps in
                !candidates(VideoRequest(resolution: res, fps: fps, color: color, codec: codec, aspect: aspect), in: video, env: env).isEmpty
            }
            guard let lo = fpsList.first, let hi = fpsList.last else { continue }
            out.append(lo == hi ? "\(res.rawValue) \(lo)" : "\(res.rawValue) \(lo)–\(hi)")
        }
        return out
    }

    private static func sizesOffered(_ video: [FormatInfo]) -> String {
        var seen: [String] = []
        for res in VideoResolution.allCases.reversed() {
            for aspect in VideoAspect.allCases where video.contains(where: { $0.resolution == res && $0.aspect == aspect }) {
                seen.append("\(res.rawValue) \(aspect.rawValue)")
            }
        }
        return seen.joined(separator: ", ")
    }

    private static func rates(_ formats: [FormatInfo], color: VideoColor?) -> String {
        let fps = standardFPS.filter { f in formats.contains { $0.supports(fps: f) && (color.map($0.supports) ?? true) } }
        return fps.map(String.init).joined(separator: ", ")
    }
}

// MARK: - Stabilization

public enum StabilizationSolver {
    /// What `mode` resolves to on a format, or why it can't. `nil` modes means the format is unknown.
    static func resolve(_ mode: StabilizationMode, available: Set<StabilizationMode>?, env: FormatEnvironment = .init(),
                        formatLabel: String = "this format") -> Result<StabilizationMode, FormatRefusal> {
        if mode == .lowLatency, !env.lowLatencyStabilizationAPI {
            return .failure(FormatRefusal("Low-latency stabilization needs iOS 26 or later."))
        }
        guard mode != .off, let available else { return .success(mode) }
        if available.contains(mode) { return .success(mode) }
        let modes = StabilizationMode.allCases.filter { $0 != .off && available.contains($0) }.map(\.rawValue)
        return .failure(FormatRefusal("\(mode.rawValue) stabilization isn't available at \(formatLabel)"
                                      + (modes.isEmpty ? "; no stabilization is." : ". Available: \(modes.joined(separator: ", ")).")))
    }

    /// The old on/off switch: on is standard, or the first mode the format has.
    public static func legacy(on: Bool, available: Set<StabilizationMode>?) -> StabilizationMode {
        guard on else { return .off }
        guard let available, !available.contains(.standard) else { return .standard }
        return [StabilizationMode.cinematic, .cinematicExtended, .cinematicExtendedEnhanced].first { available.contains($0) } ?? .standard
    }
}

// MARK: - Photos

public enum PhotoFileFormat: String, CaseIterable, Sendable {
    case heif, jpeg
    /// Apple ProRAW (linear DNG).
    case proRAW = "proraw"
    /// Bayer RAW straight from the sensor (DNG).
    case raw

    public var label: String {
        switch self {
        case .heif: "HEIF"
        case .jpeg: "JPEG"
        case .proRAW: "Apple ProRAW"
        case .raw: "Bayer RAW"
        }
    }

    public var isRAW: Bool { self == .proRAW || self == .raw }

    public init?(parsing text: String) {
        switch text.lowercased().replacingOccurrences(of: " ", with: "_") {
        case "heif", "heic", "hevc": self = .heif
        case "jpeg", "jpg": self = .jpeg
        case "proraw", "apple_proraw", "pro_raw": self = .proRAW
        case "raw", "bayer", "bayer_raw", "dng": self = .raw
        default: return nil
        }
    }
}

/// AVCapturePhotoOutput.QualityPrioritization, by raw value.
public enum PhotoQuality: String, CaseIterable, Sendable {
    case speed, balanced, quality
    public var avRawValue: Int { switch self { case .speed: 1; case .balanced: 2; case .quality: 3 } }
}

public struct PhotoRequest: Equatable, Sendable {
    public var format: PhotoFileFormat = .heif
    /// 12, 24 or 48; nil is the largest the lens offers.
    public var megapixels: Int?
    public var quality: PhotoQuality = .balanced
}

/// What the photo output can do right now.
public struct PhotoCapabilities: Equatable, Sendable {
    public var heif = true
    public var proRAW = false
    public var bayerRAW = false
    /// The multi-lens camera (no Bayer RAW there).
    public var virtualDevice = false
    /// Photo mode on the back camera: where ProRAW is offered if the phone has it at all.
    public var photoModeOnBack = false
}

public enum PhotoSolver {
    /// The format used in photo mode: a photo format (highest quality, 4:3) with the size asked for.
    public static func photoModeFormat(in table: [FormatInfo], megapixels: Int?) -> FormatInfo? {
        let candidates = table.filter { !$0.isBayerRAW && $0.bitDepth == 8 && $0.supports(fps: 30) && !$0.photoSizes.isEmpty }
        func score(_ f: FormatInfo) -> Int {
            var s = 0
            let top = f.largestPhoto?.megapixels ?? 0
            if let mp = megapixels, top >= Double(mp) * 0.9 { s += 40 }
            if f.highestPhotoQuality { s += 20 }
            if f.aspect == .standard { s += 10 }
            if !f.binned { s += 4 }
            if f.pixelFormatName == "420f" { s += 2 }
            s += min(Int(top / 12), 4)
            return s
        }
        return candidates.max { score($0) < score($1) }
    }

    /// Only offer sizes the photo pipeline can select exactly. A successful request
    /// alone isn't enough because the solver may substitute a larger size.
    public static func offeredMegapixels(in table: [FormatInfo]) -> [Int] {
        let labels = Set(table.flatMap { $0.photoSizes.map(\.megapixelsLabel) })
        return labels.filter { mp in
            guard let format = photoModeFormat(in: table, megapixels: mp),
                  let selected = try? size(megapixels: mp, among: format.photoSizes).get() else { return false }
            return selected.megapixelsLabel == mp
        }.sorted()
    }

    /// The photo size for a request among a format's sizes.
    public static func size(megapixels: Int?, among sizes: [PixelSize], lens: String = "this lens") -> Result<PixelSize, FormatRefusal> {
        guard let largest = sizes.max(by: { $0.pixels < $1.pixels }) else {
            return .failure(FormatRefusal("\(lens.capitalizedFirst) reports no photo sizes."))
        }
        guard let mp = megapixels else { return .success(largest) }
        guard mp > 0 else { return .failure(FormatRefusal("megapixels must be 12, 24 or 48 (0 = the largest).")) }
        if let fit = sizes.filter({ $0.megapixels >= Double(mp) * 0.9 }).min(by: { $0.pixels < $1.pixels }) { return .success(fit) }
        return .failure(FormatRefusal("\(mp) MP photos aren't available on \(lens) right now; it goes up to \(largest.megapixelsLabel) MP."))
    }

    /// The largest size not above the request: for photos taken during video, where the video
    /// format limits the size.
    public static func sizeAtMost(megapixels: Int?, among sizes: [PixelSize]) -> PixelSize? {
        guard let mp = megapixels else { return sizes.max { $0.pixels < $1.pixels } }
        let under = sizes.filter { $0.megapixels <= Double(mp) * 1.1 }
        return under.max { $0.pixels < $1.pixels } ?? sizes.min { $0.pixels < $1.pixels }
    }

    /// The priority to really use. `.quality` fuses several frames and can override a manual
    /// ISO or shutter, so it falls back to balanced while exposure is manual; Bayer RAW must be
    /// captured at speed.
    public static func quality(_ requested: PhotoQuality, format: PhotoFileFormat, manualExposure: Bool) -> (PhotoQuality, String?) {
        if format == .raw, requested != .speed {
            return (.speed, "Bayer RAW is always captured at speed priority.")
        }
        if requested == .quality, manualExposure {
            return (.balanced, "Quality priority can override a manual ISO and shutter, so photos use balanced while exposure is manual.")
        }
        return (requested, nil)
    }

    /// The file type a still is really taken as. HEIF needs the hardware HEVC encoder, which an
    /// HEVC or H.264 recording is already using. On an iPhone 13 (A15) a HEIF still during a 4K
    /// recording sometimes never finished when anything else also encoded video (no callback, no
    /// file; 4 of 4 with screen recording on, found 2026-12-13). JPEG has an encoder of its own.
    public static func stillFormat(_ requested: PhotoFileFormat, recording codec: VideoCodec?) -> PhotoFileFormat {
        guard requested == .heif, let codec, !codec.isProRes else { return requested }
        return .jpeg
    }

    /// Nil if `format` can be captured now, else why not.
    public static func unavailable(_ format: PhotoFileFormat, _ caps: PhotoCapabilities) -> String? {
        switch format {
        case .jpeg: return nil
        case .heif: return caps.heif ? nil : "HEIF isn't available with this format; use jpeg."
        case .proRAW:
            if caps.proRAW { return nil }
            // Found on an iPhone 13 (2026-12-13): "needs photo mode" while already in photo mode.
            return caps.photoModeOnBack
                ? "This iPhone doesn't offer Apple ProRAW: it needs an iPhone 12 Pro or later. Use heif or jpeg."
                : "Apple ProRAW isn't available with the current camera format: it needs photo mode, on the back camera of an iPhone 12 Pro or later."
        case .raw:
            if caps.bayerRAW { return nil }
            return caps.virtualDevice
                ? "Bayer RAW needs a single lens: the multi-lens camera doesn't offer it. Use proraw, or turn on manual focus or exposure first."
                : "Bayer RAW isn't offered by this lens and format."
        }
    }
}

// MARK: - Recording codec

extension FormatSolver {
    /// The codec to record with when the movie output doesn't offer the one asked for, or nil to
    /// keep it. On iPhone, Apple Log records only as ProRes: then the best ProRes that is
    /// offered and fits in the free space. (Found on an iPhone 17 Pro: Log offered no HEVC.)
    static func recordingCodec(for r: VideoRequest, offered: Set<VideoCodec>,
                               fits: (VideoCodec) -> Bool) -> (codec: VideoCodec, note: String)? {
        guard !offered.contains(r.codec), r.color == .log || r.color == .log2, !r.codec.isProRes,
              let prores = [VideoCodec.proRes422HQ, .proRes422, .proRes422LT, .proRes422Proxy]
                .first(where: { offered.contains($0) && fits($0) }) else { return nil }
        return (prores, "\(r.color.label) records only as ProRes on this iPhone, so the codec is \(prores.label).")
    }
}

// MARK: - Storage

public enum RecordingBudget {
    /// Refuse ProRes with less than this many minutes of space.
    public static let minimumMinutes = 5.0

    /// Bytes a second a codec writes, for the codecs whose rate is fixed (ProRes).
    public static func bytesPerSecond(_ codec: VideoCodec, width: Int, height: Int, fps: Int) -> Double? {
        guard let mbps = codec.uhdMegabits else { return nil }
        let scale = Double(width * height) * Double(fps) / (3840.0 * 2160 * 29.97)
        return mbps * scale * 1_000_000 / 8
    }

    /// Why a recording shouldn't start with this much free space, or nil.
    public static func refusal(_ codec: VideoCodec, width: Int, height: Int, fps: Int, freeBytes: Int64?) -> String? {
        guard let rate = bytesPerSecond(codec, width: width, height: height, fps: fps), let free = freeBytes else { return nil }
        let minutes = Double(free) / rate / 60
        guard minutes < minimumMinutes else { return nil }
        let perMinute = rate * 60 / 1_000_000_000
        let size = VideoResolution.of(width: width, height: height)?.rawValue ?? "\(width)×\(height)"
        return String(format: "%@ at %@ %d writes about %.1f GB a minute, and only %.1f GB is free (under %d minutes). Free up space or use hevc.",
                      codec.label, size, fps, perMinute, Double(max(free, 0)) / 1_000_000_000, Int(minimumMinutes))
    }

    public static func minutesLeft(_ codec: VideoCodec, width: Int, height: Int, fps: Int, freeBytes: Int64?) -> Double? {
        guard let rate = bytesPerSecond(codec, width: width, height: height, fps: fps), let free = freeBytes else { return nil }
        return Double(free) / rate / 60
    }
}

// MARK: - Catalog (list_formats)

public enum FormatCatalog {
    /// A compact description of what a lens can do: per size, the frame rates in each colour,
    /// and what is greyed out and why.
    static func describe(_ table: [FormatInfo], env: FormatEnvironment, photo: PhotoCapabilities,
                         photoSizes: [PixelSize]) -> [String: Any] {
        let video = table.filter(\.isVideo)
        var sizes: [[String: Any]] = []
        for res in VideoResolution.allCases.reversed() {
            for aspect in VideoAspect.allCases where video.contains(where: { $0.resolution == res && $0.aspect == aspect }) {
                var row: [String: Any] = ["size": "\(res.rawValue) \(aspect.rawValue)"]
                if let f = video.first(where: { $0.resolution == res && $0.aspect == aspect }) { row["pixels"] = "\(f.width)×\(f.height)" }
                for (key, color, codec) in [("sdr", VideoColor.sdr, VideoCodec.hevc), ("hdr", .hdr, .hevc), ("log", .log, .hevc),
                                            ("log2", .log2, .hevc), ("prores", .sdr, .proRes422HQ)] {
                    let fps = FormatSolver.standardFPS.filter { fps in
                        let r = VideoRequest(resolution: res, fps: fps, color: color, codec: codec, aspect: aspect)
                        return !FormatSolver.candidates(r, in: table, env: env).isEmpty
                    }
                    if !fps.isEmpty { row[key] = fps }
                }
                sizes.append(row)
            }
        }
        var unavailable: [String: String] = [:]
        for color in [VideoColor.hdr, .log, .log2] where !sizes.contains(where: { $0[color.rawValue] != nil }) {
            let probe = VideoRequest(resolution: .uhd, fps: 30, color: color, codec: .hevc)
            if case .failure(let why) = FormatSolver.solve(probe, in: table, env: env) { unavailable[color.rawValue] = why.reason }
        }
        if !sizes.contains(where: { $0["prores"] != nil }) {
            unavailable["prores"] = "ProRes needs a 10-bit format, which \(env.lens) doesn't offer (iPhone 13 Pro or later)."
        }
        unavailable["prores_raw"] = table.contains(where: \.isBayerRAW)
            ? "\(env.lens.capitalizedFirst) has ProRes RAW formats, but \(CameraHost.name) doesn't record ProRes RAW yet."
            : "ProRes RAW needs iPhone 17 Pro or later on iOS 26, and isn't supported by \(CameraHost.name) yet."
        let uhd120 = VideoRequest(resolution: .uhd, fps: 120, color: .sdr, codec: .hevc)
        if case .failure(let why) = FormatSolver.solve(uhd120, in: table, env: env) { unavailable["4K 120"] = why.reason }
        for f in PhotoFileFormat.allCases {
            if let why = PhotoSolver.unavailable(f, photo) { unavailable["photo_\(f.rawValue)"] = why }
        }
        unavailable["photo_24mp"] = twentyFourMegapixelNote(offered: PhotoSolver.offeredMegapixels(in: table))
        let mp = Array(Set(photoSizes.map(\.megapixelsLabel))).sorted()
        return [
            "lens": env.lens,
            "video": sizes,
            "codecs": VideoCodec.allCases.map(\.rawValue),
            "photo": ["formats": PhotoFileFormat.allCases.filter { PhotoSolver.unavailable($0, photo) == nil }.map(\.rawValue),
                      "megapixels": mp, "quality": PhotoQuality.allCases.map(\.rawValue)],
            "unavailable": unavailable,
            "note": "Each list is the frame rates that work in that colour (hevc) or in ProRes. Log turns photos off in video mode.",
        ]
    }
}

extension FormatCatalog {
    /// Why there is no 24 MP. A 48 MP sensor could make it with deferred processing; a 12 MP one
    /// (iPhone 13, found 2026-12-13) never can, and pointing it to 48 MP was wrong there.
    public static func twentyFourMegapixelNote(offered megapixels: [Int]) -> String {
        guard let top = megapixels.max(), top < 24 else {
            return "24 MP photos need iOS's deferred photo processing, which \(CameraHost.name) doesn't use yet. Use 12, or 48 on a single lens."
        }
        return "This camera takes photos up to \(top) MP."
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
