import AVFoundation
import CoreGraphics

/// Camera Engine operations that read the live picture (loupe, sharpness) and convert points
/// between the picture everyone else sees and the sensor. The hardware-facing optics (exposure,
/// focus, white balance, points of interest) are in CameraController's "Focus, exposure, white
/// balance" section.
extension CameraController {
#if os(iOS)
    // MARK: - Coordinates

    /// The clockwise angle that turns the sensor image upright in snapshots, the live view and
    /// the browser (the shared-frame connection's rotation, or the capture rotation it follows).
    public var frameRotation: Double {
        let angles = rotationAngles
        return angles["frames"] ?? angles["capture"] ?? 90
    }

    /// A point of the upright picture (0…1 from its top-left corner, as in a snapshot) as a
    /// capture-device point of interest. Shared frames are never mirrored.
    public func devicePoint(fromFrame p: CGPoint) -> CGPoint {
        OpticsGeometry.devicePoint(fromFrame: p, rotation: frameRotation)
    }

    public func framePoint(fromDevice p: CGPoint) -> CGPoint {
        OpticsGeometry.framePoint(fromDevice: p, rotation: frameRotation)
    }

    /// A point of the phone's own preview (0…1 across the view). The preview is cropped to fill
    /// the screen, may be mirrored and is turned for the current interface; AVFoundation's
    /// converter accounts for all three.
    public func devicePoint(fromPreview p: CGPoint) throws -> CGPoint {
        guard let layer = previewLayer, layer.bounds.width > 0, layer.bounds.height > 0 else {
            throw OpticsError.manual("The phone's preview isn't on screen, so preview coordinates can't be used. Use frame coordinates (the picture snapshots and the live view show).")
        }
        return layer.captureDevicePointConverted(fromLayerPoint: CGPoint(x: layer.bounds.width * p.x, y: layer.bounds.height * p.y))
    }

    /// The part of the picture (frame coordinates: x, y, width, height) that the phone's own
    /// screen shows, since its preview is cropped to fill the screen. Nil while the preview
    /// isn't on screen or is turned differently from the shared picture.
    public var previewVisibleRect: CGRect? {
        guard let layer = previewLayer, layer.bounds.width > 0, layer.bounds.height > 0, let d = formatDimensions else { return nil }
        let angles = rotationAngles
        guard let preview = angles["preview"],
              OpticsGeometry.quarterTurns(preview) == OpticsGeometry.quarterTurns(frameRotation) else { return nil }
        let sideways = OpticsGeometry.quarterTurns(frameRotation) % 2 == 1
        let image = sideways ? CGSize(width: Int(d.height), height: Int(d.width)) : CGSize(width: Int(d.width), height: Int(d.height))
        return OpticsGeometry.aspectFillVisibleRect(view: layer.bounds.size, image: image)
    }

    /// Where focus and exposure are pointed, in frame coordinates; nil while automatic over the whole picture.
    public var focusFramePoint: CGPoint? { activeFocusDevicePoint.map(framePoint(fromDevice:)) }
    public var exposureFramePoint: CGPoint? { activeExposureDevicePoint.map(framePoint(fromDevice:)) }

#endif
    // MARK: - Live-picture reads

    private func requireLivePicture() throws {
        guard liveViewEnabled else { throw OpticsError.liveViewOff }
    }

    /// A magnified crop of the live picture around `center` (frame coordinates), with the
    /// sharpness score of that crop. Optionally outlines in-focus edges (peaking).
    public func focusLoupe(at center: CGPoint, zoom: Double = 4, width: Int = 512,
                    peaking: Bool = false) async throws -> (jpeg: FrameTap.JPEG, sharpness: Double) {
        try requireLivePicture()
        guard center.x.isFinite, center.y.isFinite else { throw OpticsError.invalid("loupe position") }
        guard zoom.isFinite, (1...20).contains(zoom) else { throw OpticsError.invalid("loupe zoom (1 to 20)") }
        let p = CGPoint(x: min(max(center.x, 0), 1), y: min(max(center.y, 0), 1))
        guard let result = await frameTap.loupe(center: p, zoom: zoom, width: width, peaking: peaking) else {
            throw liveViewProblem.map(OpticsError.manual) ?? .noFrame
        }
        return result
    }

    /// The focus score of a square region (`size` × the picture's shorter side) around `center`.
    public func sharpness(at center: CGPoint, size: Double = 0.25) async throws -> Double {
        try requireLivePicture()
        guard center.x.isFinite, center.y.isFinite else { throw OpticsError.invalid("region position") }
        guard size.isFinite, (0.02...1).contains(size) else { throw OpticsError.invalid("region size (0.02 to 1)") }
        let p = CGPoint(x: min(max(center.x, 0), 1), y: min(max(center.y, 0), 1))
        guard let score = await frameTap.sharpness(center: p, size: size) else {
            throw liveViewProblem.map(OpticsError.manual) ?? .noFrame
        }
        return score
    }
}
