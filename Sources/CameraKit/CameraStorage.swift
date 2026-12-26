#if os(iOS)
import Foundation
import UIKit

// Free space, an estimate of the recording time left, battery and heat. The bitrate is an
// estimate from a table (iOS doesn't say what a format will cost before recording), keyed
// loosely by the format's text so new formats ("4K 120 ProRes Log") still get a sensible figure.

public enum VideoBitrateTable {
    enum Codec: String, Sendable { case hevc, h264, prores }
    enum Resolution: Sendable { case uhd, hd, hd720 }

    /// Megabytes per minute for HEVC at the frame rates iOS Settings → Camera → Record Video
    /// lists, including the sound.
    private static let hevc: [Resolution: [(fps: Double, mb: Double)]] = [
        .hd720: [(30, 40)],
        .hd: [(30, 60), (60, 90)],
        .uhd: [(24, 135), (30, 170), (60, 400)],
    ]
    /// ProRes 422 HQ, roughly: 4K 30 is about 6 GB a minute.
    private static let proresAt30: [Resolution: Double] = [.hd720: 800, .hd: 1_700, .uhd: 6_000]

    static func parse(_ format: String) -> (resolution: Resolution, fps: Double, codec: Codec)? {
        let t = format.uppercased()
        let resolution: Resolution
        if t.contains("4K") || t.contains("2160") || t.contains("UHD") { resolution = .uhd }
        else if t.contains("720") { resolution = .hd720 }
        else if t.contains("1080") || t.contains("HD") { resolution = .hd }
        else { return nil }
        // The frame rate: a number that looks like one, ignoring the resolution's digits.
        let numbers = t.split(whereSeparator: { !$0.isNumber && $0 != "." }).compactMap { Double($0) }
        let fps = numbers.first { [23.98, 24, 25, 29.97, 30, 48, 50, 59.94, 60, 100, 120, 240].contains($0) } ?? 30
        let codec: Codec = t.contains("PRORES") ? .prores : (t.contains("264") || t.contains("AVC") ? .h264 : .hevc)
        return (resolution, fps, codec)
    }

    /// Estimated megabytes per minute for a format's text, or nil if the text says nothing usable.
    public static func megabytesPerMinute(_ format: String) -> Double? {
        guard let f = parse(format) else { return nil }
        switch f.codec {
        case .prores:
            return (proresAt30[f.resolution] ?? 1_700) * f.fps / 30
        case .hevc, .h264:
            let anchors = hevc[f.resolution] ?? [(30, 60)]
            let mb = interpolate(anchors, fps: f.fps)
            return f.codec == .h264 ? mb * 1.7 : mb
        }
    }

    /// Linear between the listed frame rates; proportional beyond them.
    private static func interpolate(_ anchors: [(fps: Double, mb: Double)], fps: Double) -> Double {
        let sorted = anchors.sorted { $0.fps < $1.fps }
        guard let first = sorted.first, let last = sorted.last else { return 60 }
        if fps <= first.fps { return first.mb * fps / first.fps }
        if fps >= last.fps { return last.mb * fps / last.fps }
        for (a, b) in zip(sorted, sorted.dropFirst()) where fps <= b.fps {
            return a.mb + (b.mb - a.mb) * (fps - a.fps) / (b.fps - a.fps)
        }
        return last.mb
    }
}

extension RecordingBudget {
    /// iOS stops a recording when space runs very low; keep this much aside.
    public static let reserveBytes: Int64 = 500_000_000   // ProRes refusals live in CameraFormats.swift

    /// Minutes of video that fit in `freeBytes`, rounded down to a tenth.
    public static func minutesLeft(freeBytes: Int64, megabytesPerMinute: Double, reserveBytes: Int64 = reserveBytes) -> Double {
        guard megabytesPerMinute > 0, megabytesPerMinute.isFinite else { return 0 }
        let usable = Double(max(0, freeBytes - reserveBytes))
        return (usable / (megabytesPerMinute * 1_000_000) * 10).rounded(.down) / 10
    }
}

/// Reads free space (cached a few seconds: state is read often), battery and heat.
@MainActor
public final class CameraStorage {
    public static let shared = CameraStorage()

    private var cached: (bytes: Int64, at: Date)?
    private let cacheSeconds: TimeInterval = 5

    public init() { UIDevice.current.isBatteryMonitoringEnabled = true }

    /// Space for files the user asked to keep (a recording is important usage).
    public func freeBytes() -> Int64? {
        if let c = cached, Date().timeIntervalSince(c.at) < cacheSeconds { return c.bytes }
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = v.volumeAvailableCapacityForImportantUsage else { return nil }
        cached = (bytes, Date())
        return bytes
    }

    /// State keys: storage, the recording time left for `format`, battery and heat.
    public func stateJSON(format: String) -> [String: Any] {
        var s: [String: Any] = [:]
        if let free = freeBytes() {
            s["storage_free_gb"] = (Double(free) / 1e8).rounded() / 10
            if let mb = VideoBitrateTable.megabytesPerMinute(format) {
                s["record_minutes_left"] = RecordingBudget.minutesLeft(freeBytes: free, megabytesPerMinute: mb).rounded(.down)
            }
        }
        let d = UIDevice.current
        if d.batteryLevel >= 0 { s["battery_pct"] = Int((d.batteryLevel * 100).rounded()) }
        let states: [UIDevice.BatteryState: String] = [.charging: "charging", .full: "full", .unplugged: "unplugged"]
        if let st = states[d.batteryState] { s["battery_state"] = st }
        s["thermal_state"] = Self.thermalText(ProcessInfo.processInfo.thermalState)
        if ProcessInfo.processInfo.isLowPowerModeEnabled { s["low_power_mode"] = true }
        return s
    }

    /// The `storage` control's fuller answer.
    public func report(format: String, recordingSeconds: Double?) -> [String: Any] {
        var r = stateJSON(format: format)
        r["video_format"] = format
        if let mb = VideoBitrateTable.megabytesPerMinute(format) {
            r["estimate_mb_per_minute"] = mb.rounded()
            if let free = freeBytes() {
                r["record_minutes_left"] = RecordingBudget.minutesLeft(freeBytes: free, megabytesPerMinute: mb)
            }
            r["estimate_basis"] = "Estimated from the format (HEVC figures from iOS Settings → Camera, H.264 ×1.7, ProRes ≈6 GB/min at 4K 30), keeping 0.5 GB spare."
        } else {
            r["estimate_basis"] = "No estimate for this format."
        }
        if let s = recordingSeconds { r["recording_seconds"] = s.rounded() }
        if let t = r["thermal_state"] as? String, t == "serious" || t == "critical" {
            r["warning"] = "The iPhone is \(t == "critical" ? "very " : "")hot: iOS may lower the frame rate or stop the camera. Shade it or give it a break."
        }
        return r
    }

    public static func thermalText(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
#endif
