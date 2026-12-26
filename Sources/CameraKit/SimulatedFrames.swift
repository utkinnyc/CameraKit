#if targetEnvironment(simulator)
import CoreGraphics
import CoreVideo
import Foundation
import UIKit

/// The Simulator has no camera, so this draws a moving test card into the frame tap. It lets
/// the whole live-picture path (snapshots, the browser's live view, MCP images) be tried
/// without a phone.
@MainActor
final class SimulatedFrames {
    private var timer: Timer?
    private var n = 0

    func start(into tap: FrameTap) {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let buffer = self.draw() else { return }
                tap.inject(buffer)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func draw() -> CVPixelBuffer? {
        let w = 720, h = 1280
        var out: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs, &out) == kCVReturnSuccess, let buffer = out else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        n += 1
        ctx.setFillColor(UIColor(red: 0.06, green: 0.08, blue: 0.12, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let colors: [UIColor] = [.white, .yellow, .cyan, .green, .magenta, .red, .blue]
        for (i, c) in colors.enumerated() {
            ctx.setFillColor(c.cgColor)
            ctx.fill(CGRect(x: i * w / colors.count, y: h - 260, width: w / colors.count + 1, height: 200))
        }
        let t = Double(n) / 10
        ctx.setFillColor(UIColor.orange.cgColor)
        ctx.fillEllipse(in: CGRect(x: Double(w) / 2 + cos(t) * 220 - 50, y: Double(h) / 2 + sin(t) * 220 - 50, width: 100, height: 100))
        UIGraphicsPushContext(ctx)
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)   // UIKit text draws top-down
        let text = "Simulated camera\nframe \(n)" as NSString
        text.draw(at: CGPoint(x: 40, y: 320), withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 44, weight: .semibold),
                                                               .foregroundColor: UIColor.white])
        UIGraphicsPopContext()
        return buffer
    }
}
#endif
