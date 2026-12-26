import AVFoundation
import CameraKit
import CoreImage
import UniformTypeIdentifiers

/// Replay at a fixed sampling interval for visual comparison, respecting track rotation.
enum MediaInput {
    static func play(_ url: URL?, into tap: FrameTap) async throws {
        let context = CIContext()
        guard let url else {
            let card = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputWidth": 32])!
            let image = card.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 720, height: 480))
            try await repeatImage(image, in: context, into: tap)
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        if try url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .image) == true {
            guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try await repeatImage(image, in: context, into: tap)
            return
        }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        while !Task.isCancelled {
            for time in stride(from: 0.0, to: duration, by: 0.2) {
                try Task.checkCancellation()
                let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
                tap.inject(try buffer(CIImage(cgImage: frame.image), in: context))
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private static func repeatImage(_ image: CIImage, in context: CIContext, into tap: FrameTap) async throws {
        let frame = try buffer(image, in: context)
        while !Task.isCancelled {
            tap.inject(frame)
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private static func buffer(_ image: CIImage, in context: CIContext) throws -> CVPixelBuffer {
        let size = image.extent.size
        let scale = min(1, 1280 / max(size.width, size.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        var pixelBuffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        let status = CVPixelBufferCreate(nil, Int(scaled.extent.width), Int(scaled.extent.height),
                                         kCVPixelFormatType_32BGRA, attrs, &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { throw CocoaError(.fileReadCorruptFile) }
        context.render(scaled, to: pixelBuffer, bounds: scaled.extent, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return pixelBuffer
    }
}
