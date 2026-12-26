import AVFoundation
import CoreImage
import QuartzCore

/// Receives shared frames on the capture queue. Return promptly to avoid dropping frames.
public protocol CameraFrameSink: AnyObject {
    func push(_ buffer: CVPixelBuffer)
}

/// The live picture, for everything that isn't the on-screen preview: snapshots for agents,
/// the live view in the browser, and on-demand monitoring tools such as peaking and zebras.
///
/// A video-data output hands every frame to `captureOutput` on `queue`. Only the newest frame
/// is kept, and it is turned into a JPEG only when someone asks, so an idle tap costs almost
/// nothing. The output is set to preview-sized buffers, not full 4K ones.
public final class FrameTap: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "camerakit.frames", qos: .userInitiated)
    private let work = DispatchQueue(label: "camerakit.jpeg", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var latestAt: CFTimeInterval = 0
    private var frames = 0
    private var sink: (any CameraFrameSink)?
    private var sharingAllowed = true
    /// Invalidate pending exports when live view is turned off or the session changes.
    private var generation = 0

    public func setFrameSink(_ video: (any CameraFrameSink)?) {
        lock.lock()
        sink = video
        lock.unlock()
    }

    func allowSharing(_ allowed: Bool) {
        lock.lock()
        sharingAllowed = allowed
        if !allowed {
            latest = nil
            generation &+= 1
        }
        lock.unlock()
    }
    private lazy var context = CIContext()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        inject(buffer)
    }

    /// A frame from somewhere other than the capture session (the Simulator's test card).
    public func inject(_ buffer: CVPixelBuffer) {
        lock.lock()
        guard sharingAllowed else { lock.unlock(); return }
        latest = buffer
        latestAt = CACurrentMediaTime()
        frames += 1
        let recipient = sink
        lock.unlock()
        recipient?.push(buffer)
    }

    /// Frames arrived within the last second.
    public var isLive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest != nil && CACurrentMediaTime() - latestAt < 1
    }

    public var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    private func freshFrame() -> (CVPixelBuffer, Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard sharingAllowed, let latest, CACurrentMediaTime() - latestAt < 1 else { return nil }
        return (latest, generation)
    }

    private func stillAllowed(_ version: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sharingAllowed && version == generation
    }

    /// Fetch the latest buffer on the worker, avoiding a queue of retained camera buffers
    /// when several clients ask at once. Recheck privacy after processing, before returning.
    private func process<Result: Sendable>(_ operation: @escaping @Sendable (CIImage) -> Result?) async -> Result? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { cont in
            work.async { [self] in
                guard let (frame, version) = freshFrame() else { cont.resume(returning: nil); return }
                let result = operation(CIImage(cvPixelBuffer: frame))
                cont.resume(returning: stillAllowed(version) ? result : nil)
            }
        }
    }

    /// Forget the last frame (the camera stopped, or switched lens).
    func clear() {
        lock.lock()
        latest = nil
        generation &+= 1
        lock.unlock()
    }

    /// How bright the picture is: a luma histogram plus the numbers exposure decisions need.
    public struct Meter: Sendable {
        /// Share of pixels per brightness band, darkest first. Sums to 1.
        public var histogram: [Float]
        /// Average brightness, 0 (black) … 1 (white).
        public var mean: Float
        /// Share of pixels that are nearly black / nearly white (clipped).
        public var shadows: Float
        public var highlights: Float
    }

    /// Measure the newest frame (on a small copy of it), or nil if no frame is fresh.
    public func meter(bins: Int = 64) async -> Meter? {
        await process { [self] image in
            CameraMonitoring(image: image, context: context, colorSpace: colorSpace, maxWidth: 96, maxHeight: 192)?
                .meter(bins: bins)
        }
    }

    public typealias JPEG = (data: Data, width: Int, height: Int)

    /// Produce a single monitor image on demand. Threshold and sensitivity use 0...1.
    /// Higher sensitivity marks weaker edges. Scopes have their own plot aspect ratio.
    public func monitor(_ mode: CameraMonitorMode, maxWidth: Int = 720, zebraThreshold: Double = 0.95,
                 peakingSensitivity: Double = 0.5) async -> JPEG? {
        await process { [self] image in
            guard let sample = CameraMonitoring(image: image, context: context, colorSpace: colorSpace,
                                                maxWidth: maxWidth) else { return nil }
            let rendered = sample.render(mode, colorSpace: colorSpace, zebraThreshold: zebraThreshold,
                                         peakingSensitivity: peakingSensitivity)
            return encode(rendered, quality: 0.9)
        }
    }

    /// The newest frame as a JPEG no wider than `maxWidth` (and no taller than `maxHeight`, if
    /// given), or nil if no frame is fresh.
    public func jpeg(maxWidth: Int, maxHeight: Int? = nil, quality: Double = 0.7) async -> JPEG? {
        await process { [self] frame in
            var scale = min(1, CGFloat(max(64, maxWidth)) / frame.extent.width)
            if let maxHeight { scale = min(scale, CGFloat(max(64, maxHeight)) / frame.extent.height) }
            let image = scale < 1 ? frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : frame
            return encode(image, quality: quality)
        }
    }

    private func encode(_ image: CIImage, quality: Double) -> JPEG? {
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        guard let data = context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options) else { return nil }
        return (data, Int(image.extent.width.rounded()), Int(image.extent.height.rounded()))
    }
}

// MARK: - Optics reads (loupe, sharpness, grey card)
//
// Regions are given in frame coordinates: 0…1 from the top-left corner of the upright picture
// that snapshots and the live view show. See `OpticsGeometry`.

extension FrameTap {
    /// A magnified square crop around `center`, `zoom` times closer than the whole picture's
    /// shorter side, scaled to `width` pixels without smoothing so real detail (or its absence)
    /// stays visible. Also scores the crop's sharpness.
    public func loupe(center: CGPoint, zoom: Double, width: Int, peaking: Bool) async -> (jpeg: JPEG, sharpness: Double)? {
        await process { [self] frame in
            let side = min(frame.extent.width, frame.extent.height) / CGFloat(min(max(zoom, 1), 50))
            let rect = OpticsGeometry.region(center: center, width: side, height: side, in: frame.extent)
            var crop = frame.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            let score = sharpness(of: crop)
            if peaking, let sample = CameraMonitoring(image: crop, context: context, colorSpace: colorSpace,
                                                      maxWidth: Int(rect.width), maxHeight: Int(rect.height)) {
                crop = sample.render(.peaking, colorSpace: colorSpace, zebraThreshold: 1, peakingSensitivity: 0.5)
            }
            let scale = CGFloat(min(max(width, 64), 2048)) / crop.extent.width
            let big = crop.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return encode(big, quality: 0.85).map { ($0, score) }
        }
    }

    /// The sharpness score (see `SharpnessMeter`) of a square region `size` × the shorter side.
    public func sharpness(center: CGPoint, size: Double) async -> Double? {
        await process { [self] frame in
            let side = min(frame.extent.width, frame.extent.height) * CGFloat(min(max(size, 0.01), 1))
            let rect = OpticsGeometry.region(center: center, width: side, height: side, in: frame.extent)
            return sharpness(of: frame.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY)))
        }
    }

    /// The mean colour of a square region `size` × the shorter side, in linear sRGB (0…1).
    public func averageLinearRGB(center: CGPoint, size: Double) async -> SIMD3<Float>? {
        await process { [self] frame in
            let side = min(frame.extent.width, frame.extent.height) * CGFloat(min(max(size, 0.01), 1))
            let rect = OpticsGeometry.region(center: center, width: side, height: side, in: frame.extent)
            guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB),
                  let average = CIFilter(name: "CIAreaAverage",
                                         parameters: [kCIInputImageKey: frame, kCIInputExtentKey: CIVector(cgRect: rect)])?.outputImage
            else { return nil }
            var px = [Float](repeating: 0, count: 4)
            context.render(average, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: linear)
            return SIMD3(px[0], px[1], px[2])
        }
    }

    /// Scores a crop whose origin is (0, 0), on a copy at most 384 pixels across so scores
    /// from different frame sizes stay comparable.
    private func sharpness(of crop: CIImage) -> Double {
        let scale = min(1, 384 / max(crop.extent.width, crop.extent.height))
        let image = scale < 1 ? crop.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : crop
        let w = max(1, Int(image.extent.width.rounded(.down))), h = max(1, Int(image.extent.height.rounded(.down)))
        var luma = [UInt8](repeating: 0, count: w * h)
        context.render(image, toBitmap: &luma, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        return SharpnessMeter.laplacianVariance(luma, width: w, height: h)
    }
}
