import CoreGraphics
import AVFoundation
import Foundation

// The Camera Engine's optics vocabulary: exposure, white balance and focus as plain values and
// pure functions, so every rule can be tested without a camera. `CameraController` applies them
// to the hardware (see its "Focus, exposure, white balance" section and CameraOpticsEngine.swift);
// `CameraOpticsControls` offers them to the hub.
//
// Cinematic video (rack focus on detected subjects, depth effect) is deliberately not here: it
// needs its own session setup (`isCinematicVideoCaptureEnabled`, iOS 26) and is out of scope.

// MARK: - Shutter

/// Engine inputs in capture units. Callers never have to convert a shutter angle
/// to a duration, or remember which parameter to send again after an FPS change.
public enum CameraShutter: Equatable, Sendable {
    case seconds(Double)
    case angle(Double)

    public func seconds(at fps: Double) throws -> Double {
        switch self {
        case .seconds(let time):
            guard time.isFinite, time > 0 else { throw OpticsError.invalid("shutter time") }
            return time
        case .angle(let degrees):
            guard fps.isFinite, fps > 0, degrees.isFinite, (1...360).contains(degrees) else {
                throw OpticsError.invalid("shutter angle or frame rate")
            }
            return degrees / (360 * fps)
        }
    }

    /// The angle a shutter time makes at a frame rate: 1/48 s at 24 fps is 180°.
    public static func angle(seconds: Double, fps: Double) -> Double { seconds * fps * 360 }

    public var followsFrameRate: Bool {
        if case .angle = self { return true }
        return false
    }
}

/// Resolve both parts of a manual exposure together before touching the hardware.
/// AVFoundation will silently reduce the frame rate for a shutter longer than
/// a video frame, so the video limit can be tighter than the lens limit.
public struct ManualExposure: Equatable, Sendable {
    let iso: Float
    let seconds: Double

    init(iso: Float, shutter: CameraShutter, fps: Double, video: Bool,
         isoRange: ClosedRange<Float>, timeRange: ClosedRange<Double>) throws {
        guard iso.isFinite, iso > 0 else { throw OpticsError.invalid("ISO") }
        guard fps.isFinite, fps > 0, timeRange.lowerBound > 0 else { throw OpticsError.invalid("camera format") }
        let upper = Self.longest(fps: fps, video: video, timeRange: timeRange)
        guard upper >= timeRange.lowerBound else { throw OpticsError.unsupported("Exposure at this frame rate") }
        self.iso = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        self.seconds = min(max(try shutter.seconds(at: fps), timeRange.lowerBound), upper)
    }

    /// The longest shutter that keeps the frame rate: one frame in video, the lens limit otherwise.
    public static func longest(fps: Double, video: Bool, timeRange: ClosedRange<Double>) -> Double {
        video ? min(timeRange.upperBound, 1 / fps) : timeRange.upperBound
    }
}

// MARK: - Errors

public enum OpticsError: LocalizedError, Equatable {
    case invalid(String)
    case unsupported(String)
    case physicalLens
    case configuration
    case superseded
    /// No camera is open (the camera screen isn't showing, or the Simulator has none).
    case noCamera
    /// Changing this would switch lens, which would interrupt the recording.
    case recording(String)
    /// The live picture is needed (loupe, sharpness, grey card) but isn't available.
    case liveViewOff
    case noFrame
    /// Focus or exposure is manual, so there is no automatic point to move.
    case manual(String)
    case greyCard(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let field): return "Invalid \(field)."
        case .unsupported(let control): return "\(control) isn't available on this lens."
        case .physicalLens: return "Stop recording before switching to a physical lens for manual control."
        case .configuration: return "Couldn't lock the camera for configuration."
        case .superseded: return "Another camera command interrupted this adjustment."
        case .noCamera: return "The camera isn't running. Open the \(CameraHost.name) app on the iPhone and leave it on the camera screen."
        case .recording(let what):
            return "Stop the recording before \(what): manual control runs on one physical lens, and switching lens would interrupt the recording."
        case .liveViewOff: return "Live view is turned off in the \(CameraHost.name) app's settings (Connection → Live view). This reads the live picture."
        case .noFrame: return "No live frame arrived from the camera."
        case .manual(let what): return what
        case .greyCard(let why): return why
        }
    }
}

// MARK: - Exposure modes

/// What exposure does. Every mode other than `auto` runs the camera in custom exposure on one
/// physical lens (`CameraController.manualExposure` is on).
public enum CameraExposureMode: String, CaseIterable, Sendable {
    case auto
    case manual
    /// The shutter is fixed (a time, or an angle that follows the frame rate); ISO follows the light.
    case shutterPriority = "shutter_priority"
    /// ISO is fixed; the shutter follows the light, never longer than one video frame.
    case isoPriority = "iso_priority"

    public var isPriority: Bool { self == .shutterPriority || self == .isoPriority }
}

/// How a priority mode is carried out.
public enum ExposurePriorityEngine: String, Sendable {
    /// iOS 27's `AVCaptureDevice.autoISO` / `autoExposureDuration` in custom exposure.
    case native
    /// The app's own loop on `exposureTargetOffset` (iOS 18–26, or formats that refuse the native mode).
    case loop

    public var note: String {
        switch self {
        case .native: return "iOS's own priority mode (iOS 27) drives the free value."
        case .loop: return "The app steers the free value itself, a few times a second: iOS 27's own priority mode isn't available "
            + "(an older iOS, or this lens and format refuse it)."
        }
    }
}

/// One step of the priority loop: move the free parameter to cancel the metered offset.
/// Bounded: a dead band so it doesn't hunt, a damping gain, and at most half a stop per step.
enum ExposureLoop {
    enum Hold: Sendable { case shutter, iso }

    /// The free parameter hit its range and the picture is still off by this many EV.
    enum Limit: Equatable, Sendable {
        case tooDark(Float)
        case tooBright(Float)
    }

    struct Step: Equatable, Sendable {
        var iso: Float
        var seconds: Double
        var limit: Limit?
    }

    static let deadband: Float = 0.15
    static let gain: Float = 0.6
    static let maxStep: Float = 0.5
    /// Ticks per second.
    static let rate: Double = 8

    /// `offset` is `exposureTargetOffset` in EV (positive = brighter than the target). Nil while the
    /// picture is within the dead band: nothing to do. `timeRange` is already limited to one
    /// frame in video (see `ManualExposure.longest`).
    static func step(offset: Float, iso: Float, seconds: Double, hold: Hold,
                     isoRange: ClosedRange<Float>, timeRange: ClosedRange<Double>) -> Step? {
        guard offset.isFinite, iso.isFinite, iso > 0, seconds.isFinite, seconds > 0, abs(offset) >= deadband else { return nil }
        let wanted = min(max(-offset * gain, -maxStep), maxStep)
        var next = Step(iso: iso, seconds: seconds)
        let applied: Float
        switch hold {
        case .shutter:
            let target = iso * powf(2, wanted)
            next.iso = min(max(target, isoRange.lowerBound), isoRange.upperBound)
            applied = log2f(next.iso / iso)
        case .iso:
            let target = seconds * pow(2, Double(wanted))
            next.seconds = min(max(target, timeRange.lowerBound), timeRange.upperBound)
            applied = Float(log2(next.seconds / seconds))
        }
        // Pinned at a limit: say how far off the picture will stay.
        if abs(applied - wanted) > 0.01 {
            let remaining = -offset - applied
            if remaining > deadband { next.limit = .tooDark(remaining) }
            if remaining < -deadband { next.limit = .tooBright(-remaining) }
        }
        return next
    }

    static func message(_ limit: Limit, hold: Hold) -> String {
        let free = hold == .shutter ? "ISO" : "shutter"
        switch limit {
        case .tooDark(let ev):
            let fix = hold == .shutter ? "use a longer shutter (a larger shutter angle) or add light"
                                       : "raise the ISO or add light"
            return String(format: "Too dark: %@ is at its limit, about %.1f EV under. To fix: %@.", free, ev, fix)
        case .tooBright(let ev):
            let fix = hold == .shutter ? "use a faster shutter or an ND filter" : "lower the ISO or use an ND filter"
            return String(format: "Too bright: %@ is at its limit, about %.1f EV over. To fix: %@.", free, ev, fix)
        }
    }
}

// MARK: - White balance

/// White balance presets as an illuminant (Kelvin) and tint (− green … + magenta).
/// On iOS 26 and later the engine uses Apple's own values where Apple has a preset.
public enum WhiteBalancePreset: String, CaseIterable, Sendable {
    case daylight, cloudy, shade, tungsten, fluorescent, flash

    /// Used before iOS 26, and for flash (Apple has no flash preset).
    public var fallback: (kelvin: Float, tint: Float) {
        switch self {
        case .daylight: return (5500, 0)
        case .cloudy: return (6500, 0)
        case .shade: return (7500, 0)
        case .tungsten: return (3200, 0)
        case .fluorescent: return (4000, 10)   // cancel the green of most tubes
        case .flash: return (5800, 0)
        }
    }
}

/// The gains the camera multiplies its red, green and blue sensor values by. Mirrors
/// `AVCaptureDevice.WhiteBalanceGains` so the maths can be tested.
struct WhiteBalanceGains: Equatable, Sendable {
    var red: Float
    var green: Float
    var blue: Float
}

/// Grey-card white balance: measure a neutral patch in the live picture, then scale the gains
/// so its red and blue match its green. The live picture already carries the current gains,
/// so the correction multiplies them. The engine repeats it a few times because the camera's
/// colour matrix and tone curve come after the gains.
enum GreyCard {
    struct Correction: Equatable, Sendable {
        var gains: WhiteBalanceGains
        /// How far the patch was from neutral: the larger of |R/G − 1| and |B/G − 1|.
        var error: Float
    }

    /// Below this error the patch counts as neutral.
    static let tolerance: Float = 0.02

    /// `average` is the patch's mean colour in linear RGB (0…1).
    static func correct(average: SIMD3<Float>, gains: WhiteBalanceGains, maxGain: Float) throws -> Correction {
        let r = average.x, g = average.y, b = average.z
        guard r.isFinite, g.isFinite, b.isFinite, maxGain >= 1 else { throw OpticsError.invalid("grey-card reading") }
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        guard luma >= 0.02 else {
            throw OpticsError.greyCard("The centre of the picture is too dark to read a grey card. Light the card or brighten the exposure, then try again.")
        }
        guard max(r, g, b) <= 0.97 else {
            throw OpticsError.greyCard("The grey card is overexposed (clipped), so its colour can't be read. Darken the exposure, then try again.")
        }
        guard min(r, g, b) / max(r, g, b) >= 0.3 else {
            throw OpticsError.greyCard("The centre of the picture doesn't look grey or white. Fill the middle of the frame with a grey or white card, then try again.")
        }
        let error = max(abs(r / g - 1), abs(b / g - 1))
        var next = WhiteBalanceGains(red: gains.red * g / r, green: gains.green, blue: gains.blue * g / b)
        let lowest = min(next.red, next.green, next.blue)
        next = WhiteBalanceGains(red: next.red / lowest, green: next.green / lowest, blue: next.blue / lowest)
        guard max(next.red, next.green, next.blue) <= maxGain * 1.001 else {
            throw OpticsError.greyCard("The light is too strongly coloured for the camera to neutralise. Try a white balance preset instead.")
        }
        next = WhiteBalanceGains(red: min(next.red, maxGain), green: min(next.green, maxGain), blue: min(next.blue, maxGain))
        return Correction(gains: next, error: error)
    }
}

// MARK: - Points of interest

/// Which automatic point a tap or a hub call moves.
public enum OpticsTarget: String, CaseIterable, Sendable {
    case both, focus, exposure
}

/// Face-driven autofocus and auto exposure: iOS decides (default), always on, or off.
public enum FacePriority: String, CaseIterable, Sendable {
    case auto, on, off
}

/// Coordinates. A *frame* point is in the upright picture that snapshots, the live view and the
/// browser show: 0…1 from the top-left corner. A *device* point is AVFoundation's point of
/// interest: 0…1 across the sensor's own landscape image, before any rotation.
enum OpticsGeometry {
    /// Quarter turns clockwise for a `videoRotationAngle`.
    static func quarterTurns(_ degrees: Double) -> Int {
        guard degrees.isFinite else { return 0 }
        return ((Int((degrees / 90).rounded()) % 4) + 4) % 4
    }

    /// Undo the clockwise rotation (and the mirror, if the frames are mirrored) that turned the
    /// sensor image into the upright frame.
    static func devicePoint(fromFrame p: CGPoint, rotation degrees: Double, mirrored: Bool = false) -> CGPoint {
        let x = mirrored ? 1 - p.x : p.x, y = p.y
        switch quarterTurns(degrees) {
        case 1: return CGPoint(x: y, y: 1 - x)
        case 2: return CGPoint(x: 1 - x, y: 1 - y)
        case 3: return CGPoint(x: 1 - y, y: x)
        default: return CGPoint(x: x, y: y)
        }
    }

    static func framePoint(fromDevice p: CGPoint, rotation degrees: Double, mirrored: Bool = false) -> CGPoint {
        let out: CGPoint
        switch quarterTurns(degrees) {
        case 1: out = CGPoint(x: 1 - p.y, y: p.x)
        case 2: out = CGPoint(x: 1 - p.x, y: 1 - p.y)
        case 3: out = CGPoint(x: p.y, y: 1 - p.x)
        default: out = p
        }
        return mirrored ? CGPoint(x: 1 - out.x, y: out.y) : out
    }

    /// The part of an upright picture of `image` size that an aspect-fill view of `view` size
    /// shows (the phone's preview crops the picture to fill the screen), in frame coordinates.
    static func aspectFillVisibleRect(view: CGSize, image: CGSize) -> CGRect {
        guard view.width > 0, view.height > 0, image.width > 0, image.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let scale = max(view.width / image.width, view.height / image.height)
        let w = min(1, view.width / (image.width * scale)), h = min(1, view.height / (image.height * scale))
        return CGRect(x: (1 - w) / 2, y: (1 - h) / 2, width: w, height: h)
    }

    /// A point of an aspect-fill view (0…1 across the view) as a frame point.
    static func framePoint(fromAspectFillView p: CGPoint, view: CGSize, image: CGSize) -> CGPoint {
        let r = aspectFillVisibleRect(view: view, image: image)
        return CGPoint(x: r.minX + p.x * r.width, y: r.minY + p.y * r.height)
    }

    /// A region of an image, given by its centre (frame coordinates, top-left origin) and its size
    /// in pixels, as a Core Image rectangle (bottom-left origin), moved inside the image.
    static func region(center: CGPoint, width: CGFloat, height: CGFloat, in extent: CGRect) -> CGRect {
        let w = min(max(1, width.rounded()), extent.width), h = min(max(1, height.rounded()), extent.height)
        let cx = min(max(center.x, 0), 1), cy = min(max(center.y, 0), 1)
        let left = min(max((cx * extent.width - w / 2).rounded(), 0), extent.width - w)
        let top = min(max((cy * extent.height - h / 2).rounded(), 0), extent.height - h)
        return CGRect(x: extent.minX + left, y: extent.minY + extent.height - top - h, width: w, height: h)
    }
}

/// Who last set focus, exposure or white balance, so phone, browser and agent changes are visible
/// rather than silently fighting.
public enum OpticsOwner {
    public static let phone = "phone"
    public static let remote = "remote"
}

// MARK: - Focus

/// A focus pull: the lens moves from one position to another over a duration.
public struct FocusRamp: Equatable, Sendable {
    public enum Curve: String, CaseIterable, Sendable {
        case linear
        /// Eases in and out (smoothstep), like a focus puller's hand.
        case smooth
    }

    public let from: Float
    public let to: Float
    public let seconds: Double
    public let curve: Curve

    public static let maxSeconds: Double = 30
    /// Lens updates per second.
    public static let rate: Double = 30

    public init(from: Float, to: Float, seconds: Double, curve: Curve = .smooth) throws {
        guard from.isFinite, to.isFinite else { throw OpticsError.invalid("lens position") }
        guard seconds.isFinite, (0...Self.maxSeconds).contains(seconds) else {
            throw OpticsError.invalid("ramp duration (0 to \(Int(Self.maxSeconds)) seconds)")
        }
        self.from = min(max(from, 0), 1)
        self.to = min(max(to, 0), 1)
        self.seconds = seconds
        self.curve = curve
    }

    public func position(at t: Double) -> Float {
        guard seconds > 0, t.isFinite else { return to }
        let u = Float(min(max(t / seconds, 0), 1))
        let k = curve == .linear ? u : u * u * (3 - 2 * u)
        return from + (to - from) * k
    }
}

/// A focus measure: the variance of the Laplacian of the luma. Higher is sharper. Only
/// comparable between readings of the same region at the same zoom, which is what a focus
/// sweep does.
enum SharpnessMeter {
    /// `luma` is row-major, one byte per pixel.
    static func laplacianVariance(_ luma: [UInt8], width: Int, height: Int) -> Double {
        guard width >= 3, height >= 3, luma.count >= width * height else { return 0 }
        var sum = 0.0, sumSquares = 0.0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let lap = 4 * Int(luma[i]) - Int(luma[i - 1]) - Int(luma[i + 1]) - Int(luma[i - width]) - Int(luma[i + width])
                let v = Double(lap) / 255
                sum += v
                sumSquares += v * v
            }
        }
        let n = Double((width - 2) * (height - 2))
        let mean = sum / n
        // Scaled to readable numbers: a sharp edge chart scores in the hundreds, a blur near 0.
        return max(0, sumSquares / n - mean * mean) * 1000
    }
}

#if os(iOS)
/// What to ask iOS 27 for a priority mode: the support query uses Apple's documented form
/// ("current" for the locked value, "auto" for the free one); the locked value is then set as a
/// number. (Before, the query passed numbers and every format looked unsupported.)
struct NativePriorityQuery {
    /// The query's duration and ISO constants.
    let duration: CMTime
    let iso: Float
    /// Which value the caller sets as a number when applying.
    let lockedDuration: Bool
    let lockedISO: Bool

    init?(_ mode: CameraExposureMode) {
        guard #available(iOS 27.0, *) else { return nil }
        switch mode {
        case .shutterPriority:
            duration = AVCaptureDevice.currentExposureDuration; iso = AVCaptureDevice.autoISO
            lockedDuration = true; lockedISO = false
        case .isoPriority:
            duration = AVCaptureDevice.autoExposureDuration; iso = AVCaptureDevice.currentISO
            lockedDuration = false; lockedISO = true
        default:
            return nil
        }
    }
}
#endif
