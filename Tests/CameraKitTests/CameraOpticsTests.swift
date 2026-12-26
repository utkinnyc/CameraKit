import AVFoundation
import CoreImage
import XCTest
@testable import CameraKit

/// Exposure, colour and focus rules without a camera: the shutter-angle solver, the priority
/// loop, white balance presets and grey-card maths, point conversion, focus ramps, the
/// sharpness measure, and the live-picture reads.
@MainActor
final class CameraOpticsTests: XCTestCase {
#if os(iOS)
    func testZoomButtonsIncludeOnlyAvailableSensorCropsInDisplayUnits() {
        let stops = [1, 2, 4, 8].map { factor in
            CameraController.Lens(factor: CGFloat(factor), label: CameraController.zoomLabel(CGFloat(factor) / 2))
        }
        let buttons = CameraController.zoomButtons(lenses: stops, secondary: [16, 4, 16, 60],
                                                   multiplier: 0.5, range: 1...50)
        XCTAssertEqual(buttons.map(\.label), ["0.5", "1", "2", "4", "8"])
        XCTAssertEqual(buttons.last?.factor, 16)
        XCTAssertEqual(CameraController.zoomButtons(lenses: stops, secondary: [4], multiplier: 0.5, range: 1...50), stops)
        XCTAssertEqual(CameraController.zoomButtons(lenses: stops, secondary: [16], multiplier: 0.5, range: 1...12), stops)
    }
#endif

    // MARK: Shutter angle

    func testShutterAngleMapsToTheFrameDurationAndFollowsTheFrameRate() throws {
        XCTAssertEqual(try CameraShutter.angle(180).seconds(at: 24), 1.0 / 48, accuracy: 1e-12)
        XCTAssertEqual(try CameraShutter.angle(180).seconds(at: 60), 1.0 / 120, accuracy: 1e-12)
        XCTAssertEqual(try CameraShutter.angle(360).seconds(at: 30), 1.0 / 30, accuracy: 1e-12)
        XCTAssertEqual(CameraShutter.angle(seconds: 1.0 / 50, fps: 25), 180, accuracy: 1e-9)
        XCTAssertTrue(CameraShutter.angle(180).followsFrameRate)
        XCTAssertFalse(CameraShutter.seconds(0.01).followsFrameRate)
        XCTAssertThrowsError(try CameraShutter.angle(0).seconds(at: 30))
        XCTAssertThrowsError(try CameraShutter.angle(400).seconds(at: 30))
        XCTAssertThrowsError(try CameraShutter.seconds(.nan).seconds(at: 30))
    }

    func testManualExposureClampsToOneFrameInVideoOnly() throws {
        let time = (1.0 / 8000)...0.5, iso: ClosedRange<Float> = 32...3200
        let video = try ManualExposure(iso: 100, shutter: .seconds(0.1), fps: 30, video: true, isoRange: iso, timeRange: time)
        XCTAssertEqual(video.seconds, 1.0 / 30, accuracy: 1e-12, "a shutter longer than a frame would lower the frame rate")
        let photo = try ManualExposure(iso: 100, shutter: .seconds(0.1), fps: 30, video: false, isoRange: iso, timeRange: time)
        XCTAssertEqual(photo.seconds, 0.1, accuracy: 1e-12)
        let clamped = try ManualExposure(iso: 99_999, shutter: .angle(180), fps: 24, video: true, isoRange: iso, timeRange: time)
        XCTAssertEqual(clamped.iso, 3200)
        XCTAssertEqual(clamped.seconds, 1.0 / 48, accuracy: 1e-12)
        XCTAssertEqual(ManualExposure.longest(fps: 60, video: true, timeRange: time), 1.0 / 60, accuracy: 1e-12)
        XCTAssertThrowsError(try ManualExposure(iso: 100, shutter: .seconds(0.01), fps: 1000, video: true,
                                                isoRange: iso, timeRange: 0.01...0.5)) {
            XCTAssertEqual($0 as? OpticsError, .unsupported("Exposure at this frame rate"))
        }
    }

    // MARK: Priority loop

    func testPriorityLoopIgnoresSmallOffsetsAndStepsAtMostHalfAStop() throws {
        let iso: ClosedRange<Float> = 32...3200, time = (1.0 / 8000)...(1.0 / 30)
        XCTAssertNil(ExposureLoop.step(offset: 0.1, iso: 400, seconds: 1.0 / 60, hold: .shutter, isoRange: iso, timeRange: time))
        XCTAssertNil(ExposureLoop.step(offset: .nan, iso: 400, seconds: 1.0 / 60, hold: .shutter, isoRange: iso, timeRange: time))
        let over = try XCTUnwrap(ExposureLoop.step(offset: 2, iso: 400, seconds: 1.0 / 60, hold: .shutter, isoRange: iso, timeRange: time))
        XCTAssertEqual(over.iso, 400 * powf(2, -0.5), accuracy: 0.01, "capped at half a stop")
        XCTAssertEqual(over.seconds, 1.0 / 60, "shutter priority never moves the shutter")
        XCTAssertNil(over.limit)
        let under = try XCTUnwrap(ExposureLoop.step(offset: -0.5, iso: 400, seconds: 1.0 / 60, hold: .iso, isoRange: iso, timeRange: time))
        XCTAssertEqual(under.seconds, 1.0 / 60 * pow(2, 0.3), accuracy: 1e-9, "damped: 0.6 × the offset")
        XCTAssertEqual(under.iso, 400, "ISO priority never moves ISO")
    }

    func testPriorityLoopReportsWhenTheFreeParameterRunsOut() throws {
        let iso: ClosedRange<Float> = 32...3200, time = (1.0 / 8000)...(1.0 / 30)
        let dark = try XCTUnwrap(ExposureLoop.step(offset: -3, iso: 3200, seconds: 1.0 / 48, hold: .shutter, isoRange: iso, timeRange: time))
        XCTAssertEqual(dark.iso, 3200)
        guard case .tooDark(let ev)? = dark.limit else { return XCTFail("expected tooDark") }
        XCTAssertEqual(ev, 3, accuracy: 0.01)
        XCTAssertTrue(ExposureLoop.message(.tooDark(3), hold: .shutter).contains("ISO is at its limit"))
        XCTAssertTrue(ExposureLoop.message(.tooDark(3), hold: .shutter).contains("larger shutter angle"))
        XCTAssertTrue(ExposureLoop.message(.tooBright(1), hold: .iso).contains("lower the ISO"))
        XCTAssertTrue(ExposurePriorityEngine.loop.note.contains("iOS 27"), "says why the native mode isn't used")
        // ISO priority in video: the shutter stops at one frame.
        let long = try XCTUnwrap(ExposureLoop.step(offset: -1, iso: 100, seconds: 1.0 / 31, hold: .iso, isoRange: iso, timeRange: time))
        XCTAssertEqual(long.seconds, 1.0 / 30, accuracy: 1e-12)
        guard case .tooDark? = long.limit else { return XCTFail("expected tooDark") }
        let bright = try XCTUnwrap(ExposureLoop.step(offset: 2, iso: 32, seconds: 0.01, hold: .shutter, isoRange: iso, timeRange: time))
        guard case .tooBright? = bright.limit else { return XCTFail("expected tooBright") }
    }

    func testPriorityLoopConvergesWithoutHunting() {
        // A scene that needs ISO 1600 at this shutter: the metered offset is log2(iso / 1600).
        var iso: Float = 100
        var steps = 0, previousOffset = Float.infinity
        while let step = ExposureLoop.step(offset: log2f(iso / 1600), iso: iso, seconds: 1.0 / 48, hold: .shutter,
                                            isoRange: 32...3200, timeRange: (1.0 / 8000)...(1.0 / 24)) {
            let offset = abs(log2f(step.iso / 1600))
            XCTAssertLessThan(offset, previousOffset, "each step gets closer")
            previousOffset = offset
            iso = step.iso
            steps += 1
            XCTAssertLessThan(steps, 30)
        }
        XCTAssertLessThan(abs(log2f(iso / 1600)), ExposureLoop.deadband)
    }

    // MARK: White balance

#if os(iOS)
    func testWhiteBalancePresetTableIsOrderedAndInRange() {
        func k(_ p: WhiteBalancePreset) -> Float { p.fallback.kelvin }
        XCTAssertLessThan(k(.tungsten), k(.fluorescent))
        XCTAssertLessThan(k(.fluorescent), k(.daylight))
        XCTAssertLessThan(k(.daylight), k(.cloudy))
        XCTAssertLessThan(k(.cloudy), k(.shade))
        for preset in WhiteBalancePreset.allCases {
            XCTAssertTrue(CameraController.kelvinRange.contains(preset.fallback.kelvin), preset.rawValue)
            XCTAssertTrue(CameraController.tintRange.contains(preset.fallback.tint), preset.rawValue)
            let v = CameraController.whiteBalanceValues(preset)
            XCTAssertTrue(v.kelvin.isFinite && v.kelvin > 1000 && v.kelvin < 15000, preset.rawValue)
            if #available(iOS 26.0, *) {
                XCTAssertEqual(v.apple, preset != .flash, "Apple has every preset but flash")
            } else {
                XCTAssertFalse(v.apple)
            }
        }
        XCTAssertEqual(CameraController.whiteBalanceValues(.flash).kelvin, WhiteBalancePreset.flash.fallback.kelvin)
    }
#endif

    func testGreyCardNeutralisesTheMeasuredPatch() throws {
        let gains = WhiteBalanceGains(red: 2, green: 1, blue: 1.5)
        let warm = try GreyCard.correct(average: SIMD3(0.5, 0.4, 0.3), gains: gains, maxGain: 4)
        XCTAssertEqual(warm.gains.red, 1.6, accuracy: 1e-5)
        XCTAssertEqual(warm.gains.green, 1, accuracy: 1e-5)
        XCTAssertEqual(warm.gains.blue, 2, accuracy: 1e-5)
        XCTAssertEqual(warm.error, 0.25, accuracy: 1e-5)
        // In a linear model (picture = raw × gains) one correction makes the patch neutral.
        let raw = SIMD3<Float>(0.5 / 2, 0.4 / 1, 0.3 / 1.5)
        let after = raw * SIMD3(warm.gains.red, warm.gains.green, warm.gains.blue)
        XCTAssertEqual(after.x / after.y, 1, accuracy: 1e-5)
        XCTAssertEqual(after.z / after.y, 1, accuracy: 1e-5)
        // Gains stay ≥ 1: a green cast lowers green relative to the others by raising them.
        let green = try GreyCard.correct(average: SIMD3(0.3, 0.45, 0.3), gains: .init(red: 1.5, green: 1, blue: 1.5), maxGain: 4)
        XCTAssertEqual(min(green.gains.red, green.gains.green, green.gains.blue), 1, accuracy: 1e-5)
        let neutral = try GreyCard.correct(average: SIMD3(0.4, 0.4, 0.4), gains: gains, maxGain: 4)
        XCTAssertLessThan(neutral.error, GreyCard.tolerance)
        XCTAssertEqual(neutral.gains, gains)
    }

    func testGreyCardRefusesPatchesItCantRead() {
        let gains = WhiteBalanceGains(red: 2, green: 1, blue: 1.5)
        func reason(_ rgb: SIMD3<Float>, max: Float = 4) -> String? {
            do { _ = try GreyCard.correct(average: rgb, gains: gains, maxGain: max); return nil } catch { return error.localizedDescription }
        }
        XCTAssertTrue(reason(SIMD3(0.005, 0.005, 0.005))?.contains("too dark") == true)
        XCTAssertTrue(reason(SIMD3(0.99, 0.9, 0.9))?.contains("overexposed") == true)
        XCTAssertTrue(reason(SIMD3(0.6, 0.1, 0.1))?.contains("doesn't look grey") == true)
        XCTAssertTrue(reason(SIMD3(0.2, 0.5, 0.5), max: 2)?.contains("too strongly coloured") == true)
    }

    // MARK: Points

    func testFramePointsMapToTheSensorForEveryRotation() {
        // Portrait back camera (90°): the classic tap formula, device = (y, 1 − x).
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0, y: 0), rotation: 90), CGPoint(x: 0, y: 1))
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 1, y: 0), rotation: 90), CGPoint(x: 0, y: 0))
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0.25, y: 0.75), rotation: 90), CGPoint(x: 0.75, y: 0.75))
        // Landscape, home button on the right: the sensor's own orientation.
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0.2, y: 0.3), rotation: 0), CGPoint(x: 0.2, y: 0.3))
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0.2, y: 0.3), rotation: 180), CGPoint(x: 0.8, y: 0.7))
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0.2, y: 0.3), rotation: 270), CGPoint(x: 0.7, y: 0.2))
        XCTAssertEqual(OpticsGeometry.quarterTurns(-90), 3)
        XCTAssertEqual(OpticsGeometry.quarterTurns(450), 1)
        XCTAssertEqual(OpticsGeometry.quarterTurns(.nan), 0)
        let p = CGPoint(x: 0.13, y: 0.71)
        for angle in [0.0, 90, 180, 270] {
            for mirrored in [false, true] {
                let back = OpticsGeometry.framePoint(fromDevice: OpticsGeometry.devicePoint(fromFrame: p, rotation: angle, mirrored: mirrored),
                                                     rotation: angle, mirrored: mirrored)
                XCTAssertEqual(back.x, p.x, accuracy: 1e-12)
                XCTAssertEqual(back.y, p.y, accuracy: 1e-12)
            }
        }
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0.2, y: 0.3), rotation: 0, mirrored: true), CGPoint(x: 0.8, y: 0.3))
    }

    func testPhonePreviewCropIsAccountedForButHubPointsAreNotCropped() {
        // A 16:9 portrait picture (1080 × 1920) on a taller 9:19.5 screen: aspect fill crops the sides.
        let view = CGSize(width: 390, height: 845), image = CGSize(width: 1080, height: 1920)
        let visible = OpticsGeometry.aspectFillVisibleRect(view: view, image: image)
        XCTAssertEqual(visible.minY, 0, accuracy: 1e-9)
        XCTAssertEqual(visible.height, 1, accuracy: 1e-9)
        XCTAssertEqual(visible.width, (390.0 / 845) / (1080.0 / 1920), accuracy: 1e-9)
        XCTAssertEqual(visible.midX, 0.5, accuracy: 1e-9)
        // The screen's left edge is well inside the picture; its centre is the picture's centre.
        let left = OpticsGeometry.framePoint(fromAspectFillView: CGPoint(x: 0, y: 0.5), view: view, image: image)
        XCTAssertEqual(left.x, visible.minX, accuracy: 1e-9)
        XCTAssertGreaterThan(left.x, 0.05)
        XCTAssertEqual(OpticsGeometry.framePoint(fromAspectFillView: CGPoint(x: 0.5, y: 0.5), view: view, image: image),
                       CGPoint(x: 0.5, y: 0.5))
        // A wide screen crops top and bottom instead; a matching one shows everything.
        let wide = OpticsGeometry.aspectFillVisibleRect(view: CGSize(width: 1000, height: 300), image: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(wide.width, 1, accuracy: 1e-9)
        XCTAssertLessThan(wide.height, 1)
        XCTAssertEqual(OpticsGeometry.aspectFillVisibleRect(view: CGSize(width: 160, height: 90), image: CGSize(width: 1920, height: 1080)),
                       CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertEqual(OpticsGeometry.aspectFillVisibleRect(view: .zero, image: image), CGRect(x: 0, y: 0, width: 1, height: 1))
        // Hub points are in the whole picture (what snapshot shows): its edges reach the sensor's
        // edges, with no preview crop in between (audit CAM-07).
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 0, y: 0.5), rotation: 90), CGPoint(x: 0.5, y: 1))
        XCTAssertEqual(OpticsGeometry.devicePoint(fromFrame: CGPoint(x: 1, y: 0.5), rotation: 90), CGPoint(x: 0.5, y: 0))
    }

    func testRegionsUseCoreImageCoordinatesAndStayInsideThePicture() {
        let extent = CGRect(x: 0, y: 0, width: 100, height: 50)
        XCTAssertEqual(OpticsGeometry.region(center: CGPoint(x: 0.5, y: 0.5), width: 20, height: 10, in: extent),
                       CGRect(x: 40, y: 20, width: 20, height: 10))
        // Top-left in frame coordinates is the top of a bottom-left-origin image.
        XCTAssertEqual(OpticsGeometry.region(center: CGPoint(x: 0, y: 0), width: 20, height: 10, in: extent),
                       CGRect(x: 0, y: 40, width: 20, height: 10))
        XCTAssertEqual(OpticsGeometry.region(center: CGPoint(x: 1, y: 1), width: 20, height: 10, in: extent),
                       CGRect(x: 80, y: 0, width: 20, height: 10))
        XCTAssertEqual(OpticsGeometry.region(center: CGPoint(x: 0.5, y: 0.5), width: 500, height: 500, in: extent), extent)
    }

    // MARK: Focus ramp

    func testFocusRampInterpolatesAndValidates() throws {
        let linear = try FocusRamp(from: 0.2, to: 0.8, seconds: 2, curve: .linear)
        XCTAssertEqual(linear.position(at: 0), 0.2, accuracy: 1e-6)
        XCTAssertEqual(linear.position(at: 1), 0.5, accuracy: 1e-6)
        XCTAssertEqual(linear.position(at: 0.5), 0.35, accuracy: 1e-6)
        XCTAssertEqual(linear.position(at: 5), 0.8, accuracy: 1e-6)
        XCTAssertEqual(linear.position(at: -1), 0.2, accuracy: 1e-6)
        let smooth = try FocusRamp(from: 1, to: 0, seconds: 1)
        XCTAssertEqual(smooth.position(at: 0.5), 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(smooth.position(at: 0.1), 0.9, "eases out of the start (linear would be at 0.9)")
        var last: Float = 2
        for i in 0...20 {
            let p = smooth.position(at: Double(i) / 20)
            XCTAssertLessThanOrEqual(p, last)
            last = p
        }
        XCTAssertEqual(try FocusRamp(from: 0.3, to: 0.9, seconds: 0).position(at: 0), 0.9)
        XCTAssertEqual(try FocusRamp(from: -1, to: 3, seconds: 1).to, 1, "clamped to the lens range")
        XCTAssertThrowsError(try FocusRamp(from: 0, to: 1, seconds: 31))
        XCTAssertThrowsError(try FocusRamp(from: 0, to: .nan, seconds: 1))
    }

    // MARK: Sharpness and the live picture

    private let context = CIContext()

    /// A BGRA camera-like frame rendered from a Core Image picture.
    private func frame(_ image: CIImage, width: Int = 320, height: Int = 240) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer), kCVReturnSuccess)
        let out = try XCTUnwrap(buffer)
        context.render(image.cropped(to: CGRect(x: 0, y: 0, width: width, height: height)), to: out,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return out
    }

    private var checkerboard: CIImage {
        CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 6, "inputColor0": CIColor.white, "inputColor1": CIColor.black,
                                                               "inputCenter": CIVector(x: 0, y: 0), "inputSharpness": 1])!.outputImage!
    }

    func testLaplacianVarianceIsZeroOnFlatAndHighOnEdges() {
        XCTAssertEqual(SharpnessMeter.laplacianVariance([UInt8](repeating: 128, count: 100), width: 10, height: 10), 0)
        XCTAssertEqual(SharpnessMeter.laplacianVariance([1, 2], width: 1, height: 2), 0)
        let stripes = (0..<100).map { UInt8($0 % 2 == 0 ? 0 : 255) }
        XCTAssertGreaterThan(SharpnessMeter.laplacianVariance(stripes, width: 10, height: 10), 1000)
    }

    func testSharpFramesScoreHigherThanBlurredOnes() async throws {
        let sharp = try frame(checkerboard)
        let blurred = try frame(checkerboard.clampedToExtent().applyingGaussianBlur(sigma: 4))
        let tap = FrameTap()
        tap.inject(sharp)
        let sharpScore = try await XCTUnwrapAsync(await tap.sharpness(center: CGPoint(x: 0.5, y: 0.5), size: 0.5))
        tap.inject(blurred)
        let blurredScore = try await XCTUnwrapAsync(await tap.sharpness(center: CGPoint(x: 0.5, y: 0.5), size: 0.5))
        XCTAssertGreaterThan(sharpScore, blurredScore * 5, "sharp \(sharpScore) vs blurred \(blurredScore)")
        // A focus sweep: blur decreasing towards the in-focus position scores monotonically.
        var previous = -1.0
        for sigma in [6.0, 3, 1.5, 0] {
            let image = sigma > 0 ? checkerboard.clampedToExtent().applyingGaussianBlur(sigma: sigma) : checkerboard
            tap.inject(try frame(image))
            let score = try await XCTUnwrapAsync(await tap.sharpness(center: CGPoint(x: 0.3, y: 0.3), size: 0.3))
            XCTAssertGreaterThan(score, previous)
            previous = score
        }
    }

    func testLoupeMagnifiesAroundThePoint() async throws {
        let tap = FrameTap()
        tap.inject(try frame(checkerboard))
        let loupe = try await XCTUnwrapAsync(await tap.loupe(center: CGPoint(x: 0.1, y: 0.9), zoom: 4, width: 400, peaking: false))
        XCTAssertTrue(loupe.jpeg.data.starts(with: [0xff, 0xd8]))
        XCTAssertEqual(loupe.jpeg.width, 400)
        XCTAssertEqual(loupe.jpeg.height, 400, "a square crop")
        XCTAssertGreaterThan(loupe.sharpness, 0)
        tap.inject(try frame(checkerboard))
        let peaking = try await XCTUnwrapAsync(await tap.loupe(center: CGPoint(x: 0.5, y: 0.5), zoom: 2, width: 256, peaking: true))
        let decoded = try XCTUnwrap(CIImage(data: peaking.jpeg.data))
        XCTAssertEqual(Int(decoded.extent.width), 256)
    }

    func testAverageColourIsLinear() async throws {
        let tap = FrameTap()
        tap.inject(try frame(CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!)))
        let grey = try await XCTUnwrapAsync(await tap.averageLinearRGB(center: CGPoint(x: 0.5, y: 0.5), size: 0.2))
        XCTAssertEqual(grey.x, 0.214, accuracy: 0.01, "sRGB 0.5 is about 21% linear")
        XCTAssertEqual(grey.x, grey.y, accuracy: 0.005)
        XCTAssertEqual(grey.z, grey.y, accuracy: 0.005)
        tap.inject(try frame(CIImage(color: CIColor(red: 0.6, green: 0.5, blue: 0.4, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!)))
        let warm = try await XCTUnwrapAsync(await tap.averageLinearRGB(center: CGPoint(x: 0.5, y: 0.5), size: 0.2))
        XCTAssertGreaterThan(warm.x, warm.y)
        XCTAssertGreaterThan(warm.y, warm.z)
        let fix = try GreyCard.correct(average: warm, gains: .init(red: 1, green: 1, blue: 1), maxGain: 8)
        XCTAssertGreaterThan(fix.gains.blue, fix.gains.green, "a warm patch needs more blue")
    }

#if os(iOS)
    // MARK: Engine without a camera (the Simulator)

    func testEngineRefusesHardwareChangesWithoutACameraAndSaysWhy() async throws {
        let camera = CameraController()
        XCTAssertEqual(camera.exposureMode, .auto)
        XCTAssertThrowsError(try camera.setExposure(.shutterPriority, shutter: .angle(180))) {
            XCTAssertEqual($0 as? OpticsError, .noCamera)
        }
        XCTAssertThrowsError(try camera.setPointOfInterest(CGPoint(x: 0.5, y: 0.5), target: .focus)) {
            XCTAssertEqual($0 as? OpticsError, .noCamera)
        }
        XCTAssertThrowsError(try camera.setWhiteBalance(preset: .tungsten)) { XCTAssertEqual($0 as? OpticsError, .noCamera) }
        XCTAssertThrowsError(try camera.setFacePriority(.on)) { XCTAssertEqual($0 as? OpticsError, .noCamera) }
        do {
            try await camera.rampFocus(to: 0.4, seconds: 1)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? OpticsError, .noCamera)
        }
        do {
            try await camera.rampFocus(to: 0.4, seconds: 99)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? OpticsError, .invalid("ramp duration (0 to 30 seconds)"), "validated before touching the lens")
        }
        XCTAssertTrue(OpticsError.recording("switching to manual exposure").localizedDescription.contains("physical lens"))
        camera.cancelOpticsTasks()   // nothing running: harmless
    }

#endif
    func testEngineReadsTheLivePictureEvenWithoutACamera() async throws {
        let camera = CameraController()
        guard camera.liveViewEnabled else { throw XCTSkip("Live view is turned off in this Simulator's settings.") }
        camera.frameTap.inject(try frame(checkerboard))
        let loupe = try await camera.focusLoupe(at: CGPoint(x: 0.5, y: 0.5), zoom: 3, width: 300)
        XCTAssertEqual(loupe.jpeg.width, 300)
        camera.frameTap.inject(try frame(checkerboard))   // frames over a second old count as stale
        let score = try await camera.sharpness(at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertGreaterThan(score, 0)
        do {
            _ = try await camera.focusLoupe(at: CGPoint(x: 0.5, y: 0.5), zoom: 100)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? OpticsError, .invalid("loupe zoom (1 to 20)"))
        }
    }
}

/// `XCTUnwrap` for a value produced by an `await`.
private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    try XCTUnwrap(value, file: file, line: line)
}
