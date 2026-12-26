import CoreImage
import Foundation

/// These are views of one preview frame. They never change the capture, saved file or preview.
public enum CameraMonitorMode: String, CaseIterable, Sendable {
    case zebras, peaking, falseColor = "false_color", waveform, histogram
}

/// A bounded, display-referred copy. Core Image handles BGRA test cards, bi-planar camera
/// frames and their color attachments. Measure sRGB luma, independent of the source's bit depth.
struct CameraMonitoring {
    let width: Int
    let height: Int
    private let pixels: [UInt8]
    private let luma: [UInt8]

    init?(image: CIImage, context: CIContext, colorSpace: CGColorSpace, maxWidth: Int, maxHeight: Int = 1280) {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(1, CGFloat(min(1280, max(64, maxWidth))) / extent.width,
                        CGFloat(min(1280, max(64, maxHeight))) / extent.height)
        width = max(1, Int((extent.width * scale).rounded()))
        height = max(1, Int((extent.height * scale).rounded()))
        let resized = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        context.render(resized, toBitmap: &rgba, rowBytes: width * 4,
                       bounds: CGRect(origin: resized.extent.origin, size: CGSize(width: width, height: height)),
                       format: .RGBA8, colorSpace: colorSpace)
        pixels = rgba
        var values = [UInt8](repeating: 0, count: width * height)
        for i in values.indices {
            let offset = i * 4
            // Rec. 709 weights on display RGB, rounded to the nearest code value.
            let y = 2126 * Int(rgba[offset]) + 7152 * Int(rgba[offset + 1]) + 722 * Int(rgba[offset + 2])
            values[i] = UInt8((y + 5000) / 10000)
        }
        luma = values
    }

    /// Numeric histogram for the phone and the meter control.
    func meter(bins: Int) -> FrameTap.Meter {
        let bins = min(256, max(1, bins))
        var counts = [Float](repeating: 0, count: bins)
        var sum = 0, dark = 0, bright = 0
        for y in luma {
            counts[Int(y) * bins / 256] += 1
            sum += Int(y)
            if y <= 5 { dark += 1 }
            if y >= 250 { bright += 1 }
        }
        let n = Float(luma.count)
        return FrameTap.Meter(histogram: counts.map { $0 / n }, mean: Float(sum) / (255 * n),
                              shadows: Float(dark) / n, highlights: Float(bright) / n)
    }

    func render(_ mode: CameraMonitorMode, colorSpace: CGColorSpace,
                zebraThreshold: Double, peakingSensitivity: Double) -> CIImage {
        func unit(_ value: Double, fallback: Double) -> Double {
            value.isFinite ? min(1, max(0, value)) : fallback
        }
        var rgba = pixels
        var w = width, h = height
        switch mode {
        case .zebras:
            let threshold = Int(ceil(unit(zebraThreshold, fallback: 0.95) * 255))
            let stripe = max(3, width / 100)
            for i in luma.indices where Int(luma[i]) >= threshold {
                let yellow = ((i % width + i / width) / stripe).isMultiple(of: 2)
                paint(&rgba, i, yellow ? (255, 225, 0) : (0, 0, 0))
            }
        case .peaking:
            peak(&rgba, sensitivity: unit(peakingSensitivity, fallback: 0.5))
        case .falseColor:
            for i in luma.indices { paint(&rgba, i, Self.falseColor(luma[i])) }
        case .waveform, .histogram:
            // A scope needs room for all possible code values even on a small input.
            w = max(64, width)
            h = max(64, min(256, w / 2))
            rgba = scope(width: w, height: h, waveform: mode == .waveform)
        }
        return CIImage(bitmapData: Data(rgba), bytesPerRow: w * 4, size: CGSize(width: w, height: h),
                       format: .RGBA8, colorSpace: colorSpace)
    }

    private typealias RGB = (UInt8, UInt8, UInt8)

    private func paint(_ rgba: inout [UInt8], _ i: Int, _ color: RGB) {
        let p = i * 4
        rgba[p] = color.0
        rgba[p + 1] = color.1
        rgba[p + 2] = color.2
        rgba[p + 3] = 255
    }

    /// High-contrast contours on the actual image. The Sobel operator rejects flat areas
    /// and weights the row/column through the sample twice as much as the two beside it.
    private func peak(_ rgba: inout [UInt8], sensitivity: Double) {
        guard width >= 3, height >= 3 else { return }
        let threshold = Int(4 * (160 - 150 * sensitivity))
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x, up = i - width, down = i + width
                let tl = Int(luma[up - 1]), tr = Int(luma[up + 1])
                let bl = Int(luma[down - 1]), br = Int(luma[down + 1])
                let dx = tr - tl + br - bl + 2 * (Int(luma[i + 1]) - Int(luma[i - 1]))
                let dy = bl - tl + br - tr + 2 * (Int(luma[down]) - Int(luma[up]))
                if dx * dx + dy * dy >= threshold * threshold { paint(&rgba, i, (255, 24, 24)) }
            }
        }
    }

    /// Highlight deep shadows, middle gray, brighter midtones and near clipping.
    private static func falseColor(_ value: UInt8) -> RGB {
        switch Int(value) * 100 / 255 {
        case 0..<2: return (124, 38, 204)
        case 2..<10: return (32, 94, 255)
        case 40..<46: return (36, 215, 90)
        case 55..<65: return (255, 140, 192)
        case 90..<98: return (255, 225, 0)
        case 98...: return (255, 35, 30)
        default: return (value, value, value)
        }
    }

    /// For a waveform, X follows the frame and Y is brightness (white at the top).
    /// For a histogram, X is brightness and Y is the square root of relative frequency.
    private func scope(width w: Int, height h: Int, waveform: Bool) -> [UInt8] {
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let guide = (waveform ? y * 4 % (h - 1) : x * 4 % (w - 1)) < 4
                paint(&rgba, y * w + x, guide ? (64, 78, 85) : (9, 17, 22))
            }
        }
        if waveform {
            var density = [Int](repeating: 0, count: w * h)
            for i in luma.indices {
                let x = (i % width) * w / width
                let y = (255 - Int(luma[i])) * (h - 1) / 255
                density[y * w + x] += 1
            }
            let peak = Double(density.max() ?? 1)
            for i in density.indices where density[i] > 0 {
                let v = UInt8(112 + 143 * (Double(density[i]) / peak).squareRoot())
                paint(&rgba, i, (v / 2, v, v - v / 4))
            }
        } else {
            let bins = meter(bins: w).histogram
            let peak = bins.max() ?? 1
            for x in 0..<w {
                let count = bins[x * bins.count / w]
                let n = Int(ceil((count / peak).squareRoot() * Float(h)))
                for y in (h - n)..<h { paint(&rgba, y * w + x, (120, 247, 200)) }
            }
        }
        return rgba
    }
}
