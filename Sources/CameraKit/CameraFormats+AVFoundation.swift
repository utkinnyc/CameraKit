#if os(iOS)
import AVFoundation

// Builds the plain format table (CameraFormats.swift) from a real camera, and maps the
// plain values back to AVFoundation's. Newer constants are gated: Apple Log 2 and the
// low-latency stabilization mode are iOS 26.

extension FormatInfo {
    /// The photo sizes a format really delivers. 24 MP is listed, but iOS makes it only through
    /// deferred photo processing, which CameraKit doesn't use: asking for it delivered 12 MP on
    /// an iPhone 17 Pro.
    public static func deliverablePhotoSizes(_ dims: [CMVideoDimensions]) -> [PixelSize] {
        dims.map { PixelSize(width: Int($0.width), height: Int($0.height)) }.filter { !$0.needsDeferredDelivery }
    }

    public init(_ f: AVCaptureDevice.Format, index: Int) {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        self.init(index: index, width: Int(d.width), height: Int(d.height),
                  fpsRanges: f.videoSupportedFrameRateRanges.compactMap {
                      $0.minFrameRate <= $0.maxFrameRate ? $0.minFrameRate...$0.maxFrameRate : nil
                  },
                  pixelFormat: CMFormatDescriptionGetMediaSubType(f.formatDescription))
        colorSpaces = Set(f.supportedColorSpaces.compactMap { CaptureColorSpace(rawValue: $0.rawValue) })
        videoHDR = f.isVideoHDRSupported
        binned = f.isVideoBinned
        highPhotoQuality = f.isHighPhotoQualitySupported
        highestPhotoQuality = f.isHighestPhotoQualitySupported
        // 24 MP is listed, but iOS makes it only through deferred photo processing, which CameraKit
        // doesn't use: asking for it delivered 12 MP on an iPhone 17 Pro. Offer what is delivered.
        photoSizes = Self.deliverablePhotoSizes(f.supportedMaxPhotoDimensions)
        stabilization = Set(StabilizationMode.allCases.filter { m in m.av.map { f.isVideoStabilizationModeSupported($0) } ?? false })
        stabilization.insert(.off)
    }

    public static func table(for dev: AVCaptureDevice) -> [FormatInfo] {
        dev.formats.enumerated().map { FormatInfo($1, index: $0) }
    }
}

extension FormatEnvironment {
    public init(device dev: AVCaptureDevice) {
        self.init()
        lens = Self.lensName(dev)
        if #available(iOS 26.0, *) {
            appleLog2API = true
            lowLatencyStabilizationAPI = true
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        systemVersion = "\(v.majorVersion).\(v.minorVersion)"
    }

    public static func lensName(_ dev: AVCaptureDevice) -> String {
        if dev.position == .front { return "the front camera" }
        switch dev.deviceType {
        case .builtInWideAngleCamera: return "the main (1×) lens"
        case .builtInUltraWideCamera: return "the ultra wide (0.5×) lens"
        case .builtInTelephotoCamera: return "the telephoto lens"
        case .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera: return "the back camera (all lenses)"
        default: return "this camera"
        }
    }
}

extension StabilizationMode {
    public var av: AVCaptureVideoStabilizationMode? {
        switch self {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .cinematicExtended: return .cinematicExtended
        case .cinematicExtendedEnhanced: return .cinematicExtendedEnhanced
        case .lowLatency:
            if #available(iOS 26.0, *) { return .lowLatency }
            return nil
        }
    }
}

extension CaptureColorSpace {
    public var av: AVCaptureColorSpace? {
        switch self {
        case .sRGB: return .sRGB
        case .p3: return .P3_D65
        case .hlg: return .HLG_BT2020
        case .appleLog: return .appleLog
        case .appleLog2:
            if #available(iOS 26.0, *) { return .appleLog2 }
            return nil
        }
    }
}

extension VideoCodec {
    public var av: AVVideoCodecType { AVVideoCodecType(rawValue: fourCC) }
}

extension PhotoQuality {
    public var av: AVCapturePhotoOutput.QualityPrioritization {
        switch self {
        case .speed: .speed
        case .balanced: .balanced
        case .quality: .quality
        }
    }
}

/// Free space for recordings, as iOS counts it for something the user asked for.
func freeRecordingBytes() -> Int64? {
    let url = FileManager.default.temporaryDirectory
    return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
}
#endif
