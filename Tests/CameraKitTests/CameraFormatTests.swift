import AVFoundation
import XCTest
@testable import CameraKit

/// The format model and solver over made-up format tables (the Simulator has no camera): parsing,
/// choosing 10-bit for HDR and Log, refusals with reasons, 4:3, ProRes storage, stabilization,
/// photo sizes and the old "4K 30" names.
final class CameraFormatTests: XCTestCase {
    // MARK: Tables

    private static let sdr: Set<CaptureColorSpace> = [.sRGB, .p3]
    private static let allStab: Set<StabilizationMode> = [.off, .standard, .cinematic, .cinematicExtended, .cinematicExtendedEnhanced]

    private func fmt(_ index: Int, _ w: Int, _ h: Int, _ fps: ClosedRange<Double>, px: String = "420v",
                     cs: Set<CaptureColorSpace> = sdr, binned: Bool = false, photos: [PixelSize] = [],
                     stab: Set<StabilizationMode> = allStab, photoFormat: Bool = false) -> FormatInfo {
        FormatInfo(index: index, width: w, height: h, fpsRanges: [fps], pixelFormat: fourCCCode(px), colorSpaces: cs,
                   binned: binned, highestPhotoQuality: photoFormat, photoSizes: photos, stabilization: stab)
    }

    private let mp12 = PixelSize(width: 4032, height: 3024)
    private let mp24 = PixelSize(width: 5712, height: 4284)
    private let mp48 = PixelSize(width: 8064, height: 6048)

    /// Like an iPhone 16 Pro's main lens.
    private lazy var pro: [FormatInfo] = [
        fmt(0, 1920, 1080, 1...60, photos: [PixelSize(width: 1920, height: 1080)]),
        fmt(1, 1920, 1080, 1...240, binned: true, stab: [.off, .standard]),
        fmt(2, 1920, 1080, 1...60, px: "x420", cs: [.sRGB, .p3, .hlg]),
        fmt(3, 3840, 2160, 1...30, photos: [PixelSize(width: 4032, height: 2268), PixelSize(width: 8064, height: 4536)]),
        fmt(4, 3840, 2160, 1...60),
        fmt(5, 3840, 2160, 1...120, stab: [.off, .standard, .cinematic]),
        fmt(6, 3840, 2160, 1...60, px: "x420", cs: [.sRGB, .p3, .hlg]),
        fmt(7, 3840, 2160, 1...60, px: "x422", cs: [.hlg, .appleLog]),
        fmt(8, 3840, 2160, 1...120, px: "x420", cs: [.hlg, .appleLog]),
        fmt(9, 4032, 3024, 1...30, px: "420f", photos: [mp12, mp24, mp48], photoFormat: true),
        fmt(10, 1920, 1440, 1...30),
        fmt(11, 4032, 3024, 1...30),
        fmt(12, 4096, 3072, 1...30, px: "btp2", cs: []),
    ]

    /// Like a front camera or an older phone: 8-bit only, 4K tops out at 30.
    private lazy var basic: [FormatInfo] = [
        fmt(0, 1920, 1080, 1...60),
        fmt(1, 3840, 2160, 1...30),
        fmt(2, 4032, 3024, 1...30, px: "420f", photos: [mp12], photoFormat: true),
    ]

    private let env = FormatEnvironment(lens: "the main (1×) lens", appleLog2API: false, lowLatencyStabilizationAPI: false, systemVersion: "18.6")

    private func solve(_ r: VideoRequest, _ table: [FormatInfo]) -> Result<FormatChoice, FormatRefusal> {
        FormatSolver.solve(r, in: table, env: env)
    }

    private func refusal(_ r: VideoRequest, _ table: [FormatInfo], file: StaticString = #filePath, line: UInt = #line) -> String {
        switch solve(r, table) {
        case .success(let c):
            XCTFail("expected a refusal, got format \(c.format.index)", file: file, line: line)
            return ""
        case .failure(let why): return why.reason
        }
    }

    private func chosen(_ r: VideoRequest, _ table: [FormatInfo], file: StaticString = #filePath, line: UInt = #line) -> FormatChoice? {
        switch solve(r, table) {
        case .success(let c): return c
        case .failure(let why):
            XCTFail("refused: \(why.reason)", file: file, line: line)
            return nil
        }
    }

    // MARK: Parsing and the old names

    func testFrameRateIsParsedWholeSo4K120Is120() {
        XCTAssertEqual(CameraVideoFormat(rawValue: "4K 120")?.fps, 120, "the old parser read the last two characters: 20")
        XCTAssertEqual(CameraVideoFormat(rawValue: "4K 120")?.resolution, .uhd)
        XCTAssertEqual(CameraVideoFormat(rawValue: "4K 120")?.rawValue, "4K 120")
        XCTAssertEqual(CameraVideoFormat(rawValue: "HD 240")?.fps, 240)
        XCTAssertEqual(CameraVideoFormat(rawValue: "1080p60"), CameraVideoFormat(.hd, 60))
        XCTAssertEqual(CameraVideoFormat(rawValue: "4k120fps"), CameraVideoFormat(.uhd, 120))
        XCTAssertEqual(CameraVideoFormat(rawValue: "UHD 24"), CameraVideoFormat(.uhd, 24))
        XCTAssertEqual(CameraVideoFormat(rawValue: "720p 240"), CameraVideoFormat(.hd720, 240))
        XCTAssertNil(CameraVideoFormat(rawValue: "8K 30"))
        XCTAssertNil(CameraVideoFormat(rawValue: "4K"))
        XCTAssertNil(CameraVideoFormat(rawValue: ""))
    }

    func testOldNamesStillParseAndSolve() {
        XCTAssertEqual(CameraController.VideoFormat.allCases.map(\.rawValue),
                       ["4K 24", "4K 25", "4K 30", "4K 60", "HD 24", "HD 25", "HD 30", "HD 60"])
        XCTAssertEqual(CameraController.VideoFormat.uhd30.width, 3840)
        XCTAssertEqual(CameraController.VideoFormat.hd60.fps, 60)
        for old in CameraController.VideoFormat.allCases {
            XCTAssertEqual(CameraVideoFormat(rawValue: old.rawValue), old)
            var r = VideoRequest()
            r.resolution = old.resolution
            r.fps = Int(old.fps)
            let c = chosen(r, pro)
            XCTAssertEqual(c?.format.resolution, old.resolution)
            XCTAssertTrue(c?.format.supports(fps: Int(old.fps)) ?? false)
            XCTAssertEqual(c?.format.pixelFormatName, "420v", "SDR still prefers 8-bit 420v")
        }
    }

    func testChangesApplyOnTopOfTheCurrentRequest() throws {
        let start = VideoRequest()
        let first = try start.applying(.init(format: "HD 60"))
        var r = first.request
        XCTAssertEqual(r.shorthand.rawValue, "HD 60")
        XCTAssertTrue(first.notes.isEmpty)
        (r, _) = try r.applying(.init(fps: 120, aspect: "keep"))
        XCTAssertEqual(r.shorthand.rawValue, "HD 120")
        XCTAssertEqual(r.aspect, .wide)
        (r, _) = try r.applying(.init(format: "4K 30", fps: 24))
        XCTAssertEqual(r.shorthand.rawValue, "4K 24", "fields win over the shorthand")
        XCTAssertThrowsError(try start.applying(.init(format: "eight k")))
        XCTAssertThrowsError(try start.applying(.init(fps: 500)))
        XCTAssertThrowsError(try start.applying(.init(codec: "vp9")))
        XCTAssertThrowsError(try start.applying(.init(aspect: "21:9")))
    }

    // MARK: Slow motion (F02)

    func test4K120OnlyWhereTheLensHasIt() {
        let c = chosen(VideoRequest(resolution: .uhd, fps: 120), pro)
        XCTAssertEqual(c?.format.index, 5)
        XCTAssertTrue(c?.notes.contains { $0.contains("slow motion") && $0.contains("live view") } ?? false)
        let why = refusal(VideoRequest(resolution: .uhd, fps: 120), basic)
        XCTAssertTrue(why.contains("4K goes up to 30 fps"), why)
        XCTAssertTrue(why.contains("4K 120 needs the main lens on iPhone 16 Pro or later"), why)
        XCTAssertEqual(chosen(VideoRequest(resolution: .hd, fps: 240), pro)?.format.index, 1)
    }

    func testSolverPicksAFormatThatReallyRunsTheRate() {
        // A format whose range stops at 60 must never be picked for 120, whatever else it offers.
        let c = chosen(VideoRequest(resolution: .uhd, fps: 60), pro)
        XCTAssertEqual(c?.format.index, 4, "4K 60 prefers the plain 60 fps format to the 120 one")
        XCTAssertTrue(c?.format.supports(fps: 60) ?? false)
    }

    // MARK: Colour (F03, F04)

    func testHDRAndLogPickTenBitFormats() {
        let hdr = chosen(VideoRequest(resolution: .uhd, fps: 30, color: .hdr), pro)
        XCTAssertEqual(hdr?.format.pixelFormatName, "x420")
        XCTAssertEqual(hdr?.colorSpace, .hlg)
        XCTAssertEqual(hdr?.format.bitDepth, 10)
        let log = chosen(VideoRequest(resolution: .uhd, fps: 30, color: .log), pro)
        XCTAssertEqual(log?.colorSpace, .appleLog)
        XCTAssertEqual(log?.format.bitDepth, 10)
        let logProRes = chosen(VideoRequest(resolution: .uhd, fps: 30, color: .log, codec: .proRes422HQ), pro)
        XCTAssertEqual(logProRes?.format.pixelFormatName, "x422", "ProRes wants 4:2:2")
        let sdr = chosen(VideoRequest(resolution: .uhd, fps: 30), pro)
        XCTAssertEqual(sdr?.colorSpace, .p3)
        XCTAssertEqual(sdr?.format.bitDepth, 8)
    }

    func testHDRForcesHEVC() throws {
        var r = VideoRequest()
        r.codec = .h264
        let (hdr, notes) = try r.applying(.init(color: "hdr"))
        XCTAssertEqual(hdr.codec, .hevc, "H.264 is 8-bit only")
        XCTAssertTrue(notes.first?.contains("HEVC") ?? false)
        XCTAssertThrowsError(try VideoRequest().applying(.init(color: "hlg", codec: "h264"))) { e in
            XCTAssertTrue(e.localizedDescription.contains("8-bit"), e.localizedDescription)
        }
        XCTAssertTrue(refusal(VideoRequest(resolution: .uhd, fps: 30, color: .log, codec: .h264), pro).contains("8-bit"))
        // ProRes stays ProRes for HDR.
        r.codec = .proRes422
        XCTAssertEqual(try r.applying(.init(color: "hdr")).request.codec, .proRes422)
    }

    func testColourRefusalsSayWhy() {
        let noLog = refusal(VideoRequest(resolution: .uhd, fps: 30, color: .log), basic)
        XCTAssertTrue(noLog.contains("iPhone 15 Pro"), noLog)
        let noHDR = refusal(VideoRequest(resolution: .hd, fps: 30, color: .hdr), basic)
        XCTAssertTrue(noHDR.contains("10-bit"), noHDR)
        let log2 = refusal(VideoRequest(resolution: .uhd, fps: 30, color: .log2), pro)
        XCTAssertTrue(log2.contains("iOS 26"), log2)
        var newer = env
        newer.appleLog2API = true
        guard case .failure(let noLog2) = FormatSolver.solve(VideoRequest(resolution: .uhd, fps: 30, color: .log2), in: pro, env: newer) else {
            return XCTFail("no format here has Apple Log 2")
        }
        XCTAssertTrue(noLog2.reason.contains("iPhone 17 Pro"), noLog2.reason)
        let hdOnly = refusal(VideoRequest(resolution: .hd, fps: 30, color: .log), pro)
        XCTAssertTrue(hdOnly.contains("it is at: 4K 24–120"), hdOnly)
    }

    func testLogTurnsPhotosOff() {
        let log = CameraActivity(running: true, logVideo: true)
        XCTAssertEqual(CameraRules.check(.photo, log), .logBlocksPhotos)
        XCTAssertTrue(CameraOperationError.logBlocksPhotos.localizedDescription.contains("Apple Log"))
        XCTAssertNil(CameraRules.check(.startRecording, log), "recording in Log is the point")
        XCTAssertEqual(CameraRules.check(.photo, CameraActivity(running: false, logVideo: true)), .notRunning)
        XCTAssertNil(CameraRules.check(.photo, CameraActivity(running: true)))
        XCTAssertEqual(CaptureColorSpace.appleLog.color, .log)
        XCTAssertTrue(CaptureColorSpace.appleLog2.color.isLog)
        XCTAssertFalse(CaptureColorSpace.hlg.color.isLog)
    }

    // MARK: Refusals list what is offered (regression: these used to recurse until the stack overflowed)

    func testRefusalsListWhatIsOfferedWithoutRecursing() {
        // ProRes at a rate no 10-bit format runs: the message lists where ProRes does work.
        let proRes = refusal(VideoRequest(resolution: .hd, fps: 240, codec: .proRes422HQ), pro)
        XCTAssertTrue(proRes.contains("ProRes isn't offered at HD 240"), proRes)
        XCTAssertTrue(proRes.contains("4K 24–60"), proRes)   // the 120 fps 10-bit format is HLG/Log only
        XCTAssertTrue(proRes.contains("HD 24–60"), proRes)
        // HDR and Log at a rate their formats don't run.
        let hdr = refusal(VideoRequest(resolution: .hd, fps: 240, color: .hdr), pro)
        XCTAssertTrue(hdr.contains("HDR (HLG) isn't offered at HD 240") && hdr.contains("HD 24–60"), hdr)
        let log = refusal(VideoRequest(resolution: .hd, fps: 240, color: .log, codec: .proRes422), pro)
        XCTAssertTrue(log.contains("4K 24–120"), log)
        // ProRes + Log in 4:3, which no 10-bit format offers.
        let gate = refusal(VideoRequest(resolution: .uhd, fps: 30, color: .log, codec: .proRes422HQ, aspect: .standard), pro)
        XCTAssertTrue(gate.contains("Apple Log"), gate)
        // And the lens-change fallback, which tries many requests that are refused.
        XCTAssertNotNil(FormatSolver.nearest(VideoRequest(resolution: .uhd, fps: 240, color: .log2, codec: .proRes422HQ, aspect: .standard),
                                             in: pro, env: env))
    }

    func testSolveAndCandidatesAgreeEverywhere() {
        for table in [pro, basic] {
            for res in VideoResolution.allCases {
                for aspect in VideoAspect.allCases {
                    for fps in FormatSolver.standardFPS {
                        for color in VideoColor.allCases {
                            for codec in VideoCodec.allCases {
                                let r = VideoRequest(resolution: res, fps: fps, color: color, codec: codec, aspect: aspect)
                                let solved: Bool
                                if case .success = solve(r, table) { solved = true } else { solved = false }
                                XCTAssertEqual(solved, !FormatSolver.candidates(r, in: table, env: env).isEmpty, r.label + " " + codec.rawValue)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: ProRes (F05, F06)

    func testProResNeedsATenBitFormat() {
        let c = chosen(VideoRequest(resolution: .uhd, fps: 30, codec: .proRes422HQ), pro)
        XCTAssertEqual(c?.format.bitDepth, 10)
        let why = refusal(VideoRequest(resolution: .uhd, fps: 30, codec: .proRes422), basic)
        XCTAssertTrue(why.contains("iPhone 13 Pro"), why)
    }

    func testProResIsRefusedOnLowStorage() {
        let gb: Int64 = 1_000_000_000
        let low = RecordingBudget.refusal(.proRes422HQ, width: 3840, height: 2160, fps: 30, freeBytes: 2 * gb)
        XCTAssertNotNil(low)
        XCTAssertTrue(low?.contains("5.3 GB a minute") ?? false, low ?? "")
        XCTAssertTrue(low?.contains("2.0 GB is free") ?? false, low ?? "")
        XCTAssertNil(RecordingBudget.refusal(.proRes422HQ, width: 3840, height: 2160, fps: 30, freeBytes: 100 * gb))
        XCTAssertNil(RecordingBudget.refusal(.hevc, width: 3840, height: 2160, fps: 30, freeBytes: 1), "HEVC has no fixed rate")
        XCTAssertNil(RecordingBudget.refusal(.proRes422HQ, width: 3840, height: 2160, fps: 30, freeBytes: nil))
        // Proxy at HD needs far less.
        XCTAssertNil(RecordingBudget.refusal(.proRes422Proxy, width: 1920, height: 1080, fps: 30, freeBytes: 2 * gb))
        let minutes = RecordingBudget.minutesLeft(.proRes422HQ, width: 3840, height: 2160, fps: 60, freeBytes: 100 * gb) ?? 0
        XCTAssertEqual(minutes, 9.4, accuracy: 0.2)
    }

    func testProResRAWFormatsAreNeverPickedAsVideo() {
        XCTAssertTrue(pro[12].isBayerRAW)
        XCTAssertFalse(pro[12].isVideo)
        let c = chosen(VideoRequest(resolution: .uhd, fps: 30, aspect: .standard), pro)
        XCTAssertNotEqual(c?.format.index, 12)
        let catalog = FormatCatalog.describe(pro, env: env, photo: PhotoCapabilities(), photoSizes: [mp12])
        let unavailable = catalog["unavailable"] as? [String: String] ?? [:]
        XCTAssertTrue(unavailable["prores_raw"]?.contains("doesn't record ProRes RAW yet") ?? false)
    }

    // MARK: 4:3 (F07)

    func testFourByThreeIsAFormatChoice() {
        let hd = chosen(VideoRequest(resolution: .hd, fps: 30, aspect: .standard), pro)
        XCTAssertEqual(hd.map { "\($0.format.width)x\($0.format.height)" }, "1920x1440")
        let uhd = chosen(VideoRequest(resolution: .uhd, fps: 30, aspect: .standard), pro)
        XCTAssertEqual(uhd?.format.index, 11, "SDR video prefers the video-range 4:3 format")
        let why = refusal(VideoRequest(resolution: .hd, fps: 30, aspect: .standard), basic)
        XCTAssertTrue(why.contains("no HD 4:3 format"), why)
        XCTAssertTrue(why.contains("4K 4:3"), why)
        XCTAssertEqual(VideoAspect(parsing: "open gate"), .standard)
        XCTAssertEqual(VideoRequest(resolution: .uhd, fps: 30, aspect: .standard).label, "4K 30 4:3")
    }

    // MARK: Lens changes

    func testALensThatCantDoTheRequestGetsTheClosestFormat() {
        let r = VideoRequest(resolution: .uhd, fps: 120, color: .log)
        let c = FormatSolver.nearest(r, in: basic, env: env)
        XCTAssertEqual(c?.request.shorthand.rawValue, "4K 30")
        XCTAssertEqual(c?.request.color, .sdr)
        XCTAssertTrue(c?.fallback?.contains("using 4K 30 instead") ?? false, c?.fallback ?? "")
        XCTAssertNil(FormatSolver.nearest(VideoRequest(), in: pro, env: env)?.fallback, "no note when the request fits")
        let hdr240 = FormatSolver.nearest(VideoRequest(resolution: .hd, fps: 240, color: .hdr), in: pro, env: env)
        XCTAssertEqual(hdr240?.request.shorthand.rawValue, "HD 60", "keeps HDR and drops the rate first")
        XCTAssertEqual(hdr240?.request.color, .hdr)
    }

    func testOfferedShorthandsFollowTheLens() {
        let pro = FormatSolver.offered(VideoRequest(), in: self.pro, env: env).map(\.rawValue)
        XCTAssertTrue(pro.contains("4K 120"))
        XCTAssertTrue(pro.contains("HD 240"))
        XCTAssertTrue(pro.contains("4K 30"))
        let basic = FormatSolver.offered(VideoRequest(), in: self.basic, env: env).map(\.rawValue)
        XCTAssertFalse(basic.contains("4K 60"))
        XCTAssertTrue(basic.contains("HD 60"))
        let hdr = FormatSolver.offered(VideoRequest(color: .hdr), in: self.pro, env: env).map(\.rawValue)
        XCTAssertFalse(hdr.contains("HD 240"), "the 240 fps format is 8-bit")
    }

    // MARK: Stabilization (F11)

    func testStabilizationDependsOnTheFormat() {
        let at120 = pro[5].stabilization
        guard case .failure(let why) = StabilizationSolver.resolve(.cinematicExtended, available: at120, env: env, formatLabel: "4K 120") else {
            return XCTFail("cinematic_extended isn't in the 4K 120 format")
        }
        XCTAssertTrue(why.reason.contains("Available: standard, cinematic"), why.reason)
        XCTAssertEqual(try StabilizationSolver.resolve(.standard, available: at120, env: env).get(), .standard)
        XCTAssertEqual(try StabilizationSolver.resolve(.off, available: [.off], env: env).get(), .off)
        guard case .failure(let ios) = StabilizationSolver.resolve(.lowLatency, available: nil, env: env) else { return XCTFail() }
        XCTAssertTrue(ios.reason.contains("iOS 26"))
        // The old on/off switch.
        XCTAssertEqual(StabilizationSolver.legacy(on: true, available: at120), .standard)
        XCTAssertEqual(StabilizationSolver.legacy(on: true, available: [.off, .cinematic]), .cinematic)
        XCTAssertEqual(StabilizationSolver.legacy(on: false, available: at120), .off)
        XCTAssertEqual(StabilizationSolver.legacy(on: true, available: nil), .standard)
        XCTAssertEqual(StabilizationMode(parsing: "extended"), .cinematicExtended)
        XCTAssertEqual(StabilizationMode(parsing: "cinematic-extended-enhanced"), .cinematicExtendedEnhanced)
    }

    // MARK: Photos (F08, F09)

    func testPhotoModeUsesAPhotoFormatWithTheSizeAskedFor() {
        XCTAssertEqual(PhotoSolver.photoModeFormat(in: pro, megapixels: 48)?.index, 9)
        XCTAssertEqual(PhotoSolver.photoModeFormat(in: pro, megapixels: nil)?.index, 9)
        XCTAssertEqual(try PhotoSolver.size(megapixels: 24, among: [mp12, mp24, mp48]).get(), mp24)
        XCTAssertEqual(try PhotoSolver.size(megapixels: 12, among: [mp12, mp24, mp48]).get(), mp12)
        XCTAssertEqual(try PhotoSolver.size(megapixels: nil, among: [mp12, mp24, mp48]).get(), mp48)
        guard case .failure(let why) = PhotoSolver.size(megapixels: 48, among: [mp12], lens: "the telephoto lens") else { return XCTFail() }
        XCTAssertTrue(why.reason.contains("goes up to 12 MP"), why.reason)
        // During video the size is capped by the video format.
        XCTAssertEqual(PhotoSolver.sizeAtMost(megapixels: 24, among: [mp12, mp48]), mp12)
        XCTAssertEqual(PhotoSolver.sizeAtMost(megapixels: nil, among: [mp12, mp48]), mp48)
        XCTAssertEqual(mp48.megapixelsLabel, 48, "named the way Apple does, not rounded to 49")
    }

    func testPhotoResolutionChoicesRequireAnExactDeliverableSize() {
        XCTAssertEqual(PhotoSolver.offeredMegapixels(in: []), [])
        XCTAssertEqual(PhotoSolver.offeredMegapixels(in: basic), [12])
        XCTAssertEqual(PhotoSolver.offeredMegapixels(in: pro), [12, 24, 48])
        let table = [
            fmt(0, 4032, 3024, 1...30, photos: [mp48, mp12], photoFormat: true),
            fmt(1, 3840, 2160, 1...60, photos: [mp12, mp24])
        ]
        XCTAssertEqual(PhotoSolver.offeredMegapixels(in: table), [12, 48])
    }

    func testQualityPriorityRespectsManualExposure() {
        let manual = PhotoSolver.quality(.quality, format: .heif, manualExposure: true)
        XCTAssertEqual(manual.0, .balanced)
        XCTAssertTrue(manual.1?.contains("manual") ?? false)
        XCTAssertEqual(PhotoSolver.quality(.quality, format: .heif, manualExposure: false).0, .quality)
        XCTAssertNil(PhotoSolver.quality(.balanced, format: .jpeg, manualExposure: true).1)
        XCTAssertEqual(PhotoSolver.quality(.quality, format: .raw, manualExposure: false).0, .speed, "Bayer RAW is speed only")
    }

    func testPhotoFormatsSayWhyTheyAreUnavailable() {
        let none = PhotoCapabilities(heif: true, proRAW: false, bayerRAW: false, virtualDevice: true)
        XCTAssertNil(PhotoSolver.unavailable(.jpeg, none))
        XCTAssertNil(PhotoSolver.unavailable(.heif, none))
        XCTAssertTrue(PhotoSolver.unavailable(.proRAW, none)?.contains("iPhone 12 Pro") ?? false)
        XCTAssertTrue(PhotoSolver.unavailable(.raw, none)?.contains("single lens") ?? false)
        let all = PhotoCapabilities(heif: true, proRAW: true, bayerRAW: true, virtualDevice: false)
        XCTAssertTrue(PhotoFileFormat.allCases.allSatisfy { PhotoSolver.unavailable($0, all) == nil })
        XCTAssertEqual(PhotoFileFormat(parsing: "DNG"), .raw)
        XCTAssertEqual(PhotoFileFormat(parsing: "heic"), .heif)
    }

    // MARK: list_formats

    func testCatalogIsCompactAndExplainsGaps() {
        let pro = FormatCatalog.describe(self.pro, env: env, photo: PhotoCapabilities(heif: true, proRAW: true), photoSizes: [mp12, mp24, mp48])
        let rows = pro["video"] as? [[String: Any]] ?? []
        let uhd = rows.first { $0["size"] as? String == "4K 16:9" }
        XCTAssertEqual(uhd?["sdr"] as? [Int], [24, 25, 30, 50, 60, 100, 120])
        XCTAssertEqual(uhd?["hdr"] as? [Int], [24, 25, 30, 50, 60, 100, 120])
        XCTAssertEqual(rows.first { $0["size"] as? String == "HD 16:9" }?["hdr"] as? [Int], [24, 25, 30, 50, 60])
        XCTAssertEqual(uhd?["log"] as? [Int], [24, 25, 30, 50, 60, 100, 120])
        XCTAssertNotNil(rows.first { $0["size"] as? String == "HD 4:3" })
        XCTAssertEqual((pro["photo"] as? [String: Any])?["megapixels"] as? [Int], [12, 24, 48])
        let gaps = pro["unavailable"] as? [String: String] ?? [:]
        XCTAssertNil(gaps["log"])
        XCTAssertNotNil(gaps["log2"])
        XCTAssertNotNil(gaps["photo_raw"])
        let basic = FormatCatalog.describe(self.basic, env: env, photo: PhotoCapabilities(), photoSizes: [mp12])
        let basicGaps = basic["unavailable"] as? [String: String] ?? [:]
        XCTAssertTrue(basicGaps["log"]?.contains("iPhone 15 Pro") ?? false)
        XCTAssertTrue(basicGaps["4K 120"]?.contains("iPhone 16 Pro") ?? false)
        XCTAssertNotNil(basicGaps["prores"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(pro))
    }

#if os(iOS)
    // MARK: Plain values match AVFoundation's

    func testPlainValuesMatchAVFoundation() {
        XCTAssertEqual(VideoCodec.hevc.av, .hevc)
        XCTAssertEqual(VideoCodec.h264.av, .h264)
        XCTAssertEqual(VideoCodec.proRes422HQ.av, .proRes422HQ)
        XCTAssertEqual(VideoCodec.proRes422.av, .proRes422)
        XCTAssertEqual(VideoCodec.proRes422LT.av, .proRes422LT)
        XCTAssertEqual(VideoCodec.proRes422Proxy.av, .proRes422Proxy)
        XCTAssertEqual(VideoCodec(fourCC: AVVideoCodecType.proRes422HQ.rawValue), .proRes422HQ)
        XCTAssertEqual(CaptureColorSpace(rawValue: AVCaptureColorSpace.HLG_BT2020.rawValue), .hlg)
        XCTAssertEqual(CaptureColorSpace(rawValue: AVCaptureColorSpace.appleLog.rawValue), .appleLog)
        XCTAssertEqual(CaptureColorSpace.p3.av, .P3_D65)
        for m in StabilizationMode.allCases where m != .lowLatency {
            XCTAssertEqual(m.av?.rawValue, m.avRawValue, m.rawValue)
        }
        XCTAssertEqual(StabilizationMode.cinematicExtendedEnhanced.av, .cinematicExtendedEnhanced)
        XCTAssertEqual(PhotoQuality.balanced.av, .balanced)
        XCTAssertEqual(PhotoQuality.quality.av.rawValue, PhotoQuality.quality.avRawValue)
        XCTAssertEqual(fourCCString(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), "420v")
        XCTAssertEqual(fourCCString(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), "x420")
        XCTAssertEqual(fourCCString(kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange), "x422")
        XCTAssertEqual(fourCCString(kCVPixelFormatType_96VersatileBayerPacked12), "btp2")
        XCTAssertEqual(fourCCCode("420v"), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }

#endif
    // Device finding (iPhone 17 Pro): 24 MP is never delivered, so list_formats says why.
    func testCatalogExplainsWhy24MegapixelsIsMissing() {
        let catalog = FormatCatalog.describe(self.pro, env: env, photo: PhotoCapabilities(), photoSizes: [mp12])
        let gaps = catalog["unavailable"] as? [String: String] ?? [:]
        XCTAssertTrue(gaps["photo_24mp"]?.contains("deferred") ?? false)
    }
}
