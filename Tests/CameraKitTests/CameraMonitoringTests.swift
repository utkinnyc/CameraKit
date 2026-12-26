import CoreImage
import CoreVideo
import XCTest
@testable import CameraKit

final class CameraMonitoringTests: XCTestCase {
    private let context = CIContext()
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Vertical gray bars with a precisely known display luma.
    private func bars(_ values: [UInt8]) throws -> CameraMonitoring {
        let pixels = (0..<(64 * 8)).flatMap { i -> [UInt8] in
            let v = values[(i % 64) * values.count / 64]
            return [v, v, v, 255]
        }
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: 64 * 4, size: CGSize(width: 64, height: 8),
                            format: .RGBA8, colorSpace: space)
        return try XCTUnwrap(CameraMonitoring(image: image, context: context, colorSpace: space, maxWidth: 64))
    }

    private func pixel(_ image: CIImage, _ x: Int, _ y: Int = 0) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let bounds = CGRect(x: x, y: Int(image.extent.height) - 1 - y, width: 1, height: 1)
        context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: bounds, format: .RGBA8, colorSpace: space)
        return Array(bytes.prefix(3))
    }

    func testZebrasRespectThresholdAndLeaveSourceIntact() throws {
        let sample = try bars([128, 255])
        let high = sample.render(.zebras, colorSpace: space, zebraThreshold: 0.95, peakingSensitivity: 0.5)
        let low = sample.render(.zebras, colorSpace: space, zebraThreshold: 0.4, peakingSensitivity: 0.5)
        XCTAssertEqual(pixel(high, 0), [128, 128, 128])
        XCTAssertEqual(pixel(high, 36), [255, 225, 0])
        XCTAssertEqual(pixel(high, 39), [0, 0, 0])
        XCTAssertEqual(pixel(low, 0), [255, 225, 0])
        XCTAssertEqual(sample.meter(bins: 2).highlights, 0.5)
    }

    func testPeakingMarksEdgesButNotFlatAreas() throws {
        let sample = try bars([120, 180])
        let strong = sample.render(.peaking, colorSpace: space, zebraThreshold: 1, peakingSensitivity: 1)
        let weak = sample.render(.peaking, colorSpace: space, zebraThreshold: 1, peakingSensitivity: 0)
        XCTAssertEqual(pixel(strong, 12, 3), [120, 120, 120])
        XCTAssertEqual(pixel(strong, 31, 3), [255, 24, 24])
        XCTAssertEqual(pixel(weak, 31, 3), [120, 120, 120])
    }

    func testFalseColorMarksExposureBands() throws {
        let sample = try bars([0, 18, 75, 110, 150, 185, 235, 255])
        let image = sample.render(.falseColor, colorSpace: space, zebraThreshold: 1, peakingSensitivity: 0)
        let expected: [[UInt8]] = [[124, 38, 204], [32, 94, 255], [75, 75, 75], [36, 215, 90],
                                   [255, 140, 192], [185, 185, 185], [255, 225, 0], [255, 35, 30]]
        for i in expected.indices { XCTAssertEqual(pixel(image, i * 8), expected[i]) }
    }

    func testWaveformPreservesFramePositionAndPlacesWhiteAtTheTop() throws {
        let sample = try bars([255, 0])
        let image = sample.render(.waveform, colorSpace: space, zebraThreshold: 1, peakingSensitivity: 0)
        XCTAssertEqual(pixel(image, 5, 0)[1], 255)
        XCTAssertLessThan(pixel(image, 5, 63)[1], 100)
        XCTAssertLessThan(pixel(image, 55, 0)[1], 100)
        XCTAssertEqual(pixel(image, 55, 63)[1], 255)
    }

    func testHistogramAndMeterAgreeOnBlackAndWhite() throws {
        let sample = try bars([255, 0])
        let image = sample.render(.histogram, colorSpace: space, zebraThreshold: 1, peakingSensitivity: 0)
        XCTAssertEqual(pixel(image, 0)[1], 247)
        XCTAssertEqual(pixel(image, 63)[1], 247)
        XCTAssertLessThan(pixel(image, 32)[1], 100)
        let meter = sample.meter(bins: 4)
        XCTAssertEqual(meter.mean, 0.5)
        XCTAssertEqual(meter.shadows, 0.5)
        XCTAssertEqual(meter.highlights, 0.5)
        XCTAssertEqual(meter.histogram, [0.5, 0, 0, 0.5])
        XCTAssertEqual(sample.meter(bins: .min).histogram, [1])
        XCTAssertEqual(sample.meter(bins: .max).histogram.count, 256)
    }

    private func videoBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 160, 80, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, plane))
            let count = CVPixelBufferGetBytesPerRowOfPlane(frame, plane) * CVPixelBufferGetHeightOfPlane(frame, plane)
            memset(base, plane == 0 ? 235 : 128, count)
        }
        return frame
    }

    func testEveryMonitorEncodesFromVideoRangeYUVWithoutChangingTheOriginal() async throws {
        let frame = try videoBuffer()
        let tap = FrameTap()
        for mode in CameraMonitorMode.allCases {
            tap.inject(frame)
            let shot = await tap.monitor(mode, maxWidth: 80, zebraThreshold: .nan, peakingSensitivity: .infinity)
            let jpeg = try XCTUnwrap(shot)
            let image = try XCTUnwrap(CIImage(data: jpeg.data))
            XCTAssertTrue(jpeg.data.starts(with: [0xff, 0xd8]))
            XCTAssertEqual(jpeg.width, 80)
            XCTAssertEqual(Int(image.extent.width), jpeg.width)
            XCTAssertEqual(Int(image.extent.height), jpeg.height)
        }
        tap.inject(frame)
        let meter = await tap.meter()
        XCTAssertEqual(meter?.highlights, 1)
    }

    func testSharingOffDiscardsPendingFramesUntilANewFrameArrives() async throws {
        let frame = try videoBuffer()
        let tap = FrameTap()
        tap.inject(frame)
        tap.allowSharing(false)
        tap.inject(frame)
        XCTAssertFalse(tap.isLive)
        let monitor = await tap.monitor(.peaking)
        let snapshot = await tap.jpeg(maxWidth: 80)
        let meter = await tap.meter()
        XCTAssertNil(monitor)
        XCTAssertNil(snapshot)
        XCTAssertNil(meter)
        tap.allowSharing(true)
        let stale = await tap.monitor(.zebras)
        XCTAssertNil(stale)
        tap.inject(frame)
        let fresh = await tap.monitor(.zebras, maxWidth: .min)
        XCTAssertEqual(fresh?.width, 64)
        tap.clear()
        let cleared = await tap.monitor(.peaking)
        XCTAssertNil(cleared)
    }

    @MainActor
    func testSavedSharingPreferenceAppliesBeforeHostConnects() throws {
        final class Sink: CameraFrameSink {
            var count = 0
            func push(_ buffer: CVPixelBuffer) { count += 1 }
        }
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: "liveView")
        defer { defaults.set(old, forKey: "liveView") }
        defaults.set(false, forKey: "liveView")
        let camera = CameraController()
        let frame = try videoBuffer()
        let sink = Sink()
        camera.frameTap.setFrameSink(sink)
        camera.frameTap.inject(frame)
        camera.monitorFrames.inject(frame)
        XCTAssertEqual(sink.count, 0)
        XCTAssertFalse(camera.frameTap.isLive)
        camera.setLiveViewEnabled(true)
        XCTAssertEqual(sink.count, 0)
        camera.frameTap.inject(frame)
        XCTAssertEqual(sink.count, 1)
        camera.frameTap.setFrameSink(nil)
        camera.frameTap.inject(frame)
        XCTAssertEqual(sink.count, 1)
    }

    @MainActor
    func testLocalMonitoringDoesNotEnableSharing() async throws {
        let camera = CameraController()
        let old = UserDefaults.standard.object(forKey: "liveView")
        defer { UserDefaults.standard.set(old, forKey: "liveView") }
        camera.setLiveViewEnabled(false)
        camera.setMonitoring(true)
        XCTAssertFalse(camera.liveViewEnabled)
        XCTAssertFalse(camera.monitorFrames === camera.frameTap)
        camera.monitorFrames.inject(try videoBuffer())
        let local = await camera.monitorFrames.monitor(.histogram)
        let remote = await camera.frameTap.jpeg(maxWidth: 80)
        XCTAssertNotNil(local)
        XCTAssertNil(remote)
        XCTAssertFalse(camera.frameTap.isLive)
        camera.stop()
        XCTAssertFalse(camera.monitorFrames.isLive)
    }
}
