#if os(iOS)
import AVFoundation
import Observation
import UIKit

/// The app's own camera: every lens, zoom, focus/exposure/white-balance control and
/// photo + video capture, so the phone never has to leave this app while on the gimbal.
@MainActor
@Observable
public final class CameraController {
    public init() {
        frameTap.allowSharing(liveViewEnabled)
    }

    public enum Mode: String, CaseIterable, Identifiable {
        case photo = "Photo", video = "Video"
        public var id: String { rawValue }
    }

    public enum Status: Equatable {
        case idle, running
        case unavailable(String)
    }

    /// "4K 30"-style shorthand for a resolution and frame rate (any rate: "4K 120" too).
    public typealias VideoFormat = CameraVideoFormat

    public struct Lens: Identifiable, Hashable {
        public let factor: CGFloat   // device zoom factor
        public let label: String     // what the Camera app would print, e.g. "0.5"
        public var id: CGFloat { factor }
    }

    // Capture plumbing (not observed by the UI)
    @ObservationIgnored public let session = AVCaptureSession()
    @ObservationIgnored private let queue = DispatchQueue(label: "camerakit.session")
    /// See SessionGate: start/stop and reconfiguration never overlap.
    @ObservationIgnored let gate = SessionGate()
    private var device: AVCaptureDevice?
    @ObservationIgnored private var videoInput: AVCaptureDeviceInput?
    // Lenses. `zoom`, `zoomRange` and `lenses` are always in the units of `baseDevice`, the
    // camera picked for this side of the phone, even while one single lens is in use.
    @ObservationIgnored private var baseDevice: AVCaptureDevice?
    /// The single lenses behind a multi-lens camera, with the displayed zoom where each takes over.
    @ObservationIgnored private var physicalLenses: [(start: CGFloat, device: AVCaptureDevice)] = []
    @ObservationIgnored private var photoSizesByDevice: [String: [Int]] = [:]
    @ObservationIgnored private var formatTablesByDevice: [String: [FormatInfo]] = [:]
    /// The single lens whose formats `supportedFormats` last included (see `refreshOfferedFormats`).
    @ObservationIgnored private var offeredLensID: String?
    @ObservationIgnored private let photoOutput = AVCapturePhotoOutput()
    @ObservationIgnored private let movieOutput = AVCaptureMovieFileOutput()
    /// Live frames for snapshots and the remote live view (see FrameTap).
    @ObservationIgnored public let frameTap = FrameTap()
    // When sharing is off the phone uses a different sink. No remote reader, browser
    // or Watch ever receives this tap, even when a local scope is running.
    @ObservationIgnored private let privateFrames = FrameTap()
    public var monitorFrames: FrameTap { liveViewEnabled ? frameTap : privateFrames }
    @ObservationIgnored private var monitoring = false
    @ObservationIgnored private var samplingCard = false
    @ObservationIgnored private let frameOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private var frameOutputAttached = false
    @ObservationIgnored private var runtimeErrorObserver: NSObjectProtocol?
    #if targetEnvironment(simulator)
    @ObservationIgnored private let simulatedFrames = SimulatedFrames()
    #endif
    @ObservationIgnored private var rotation: AVCaptureDevice.RotationCoordinator?
    @ObservationIgnored private var rotationObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var configured = false
    @ObservationIgnored private var inFlight: [Int64: PhotoCaptureDelegate] = [:]
    @ObservationIgnored private var recorder: MovieRecordingDelegate?
    /// Waiting for the recording to really start (or fail), and for it to finish saving.
    @ObservationIgnored private var recordingStartWaiter: ((Result<Void, CameraOperationError>) -> Void)?
    @ObservationIgnored private var recordingFinishWaiters: [(Result<RecordingResult, CameraOperationError>) -> Void] = []
    /// AVFoundation confirmed the recording started; a stop asked for before that waits for it.
    @ObservationIgnored private var recordingConfirmed = false
    @ObservationIgnored private var stopWhenStarted = false
    /// The app wants the camera running (between `start()` and `stop()`). A measurement pauses
    /// the session without changing this, so the camera comes back only if it is still wanted.
    @ObservationIgnored private(set) var wantsRunning = false
    @ObservationIgnored private var startGeneration = 0
    @ObservationIgnored private var measurement = MeasurementGate()
    @ObservationIgnored public weak var previewLayer: AVCaptureVideoPreviewLayer? {
        didSet { attachRotation() }
    }

    // State the UI shows
    public private(set) var status: Status = .idle
    public var mode: Mode = .video {
        didSet {
            guard mode != oldValue else { return }
            applyModeAndPhotoLens()
        }
    }
    public private(set) var position: AVCaptureDevice.Position = .back
    public private(set) var lenses: [Lens] = []
    /// Phone buttons also include sensor crops. Keep the remote lens-cycle order unchanged.
    public private(set) var zoomShortcuts: [Lens] = []
    public private(set) var zoom: CGFloat = 1
    public private(set) var zoomRange: ClosedRange<CGFloat> = 1...1
    public private(set) var displayMultiplier: CGFloat = 1
    public private(set) var isRecording = false
    public private(set) var recordingStarted: Date?
    public private(set) var exposureBias: Float = 0
    public private(set) var biasRange: ClosedRange<Float> = -2...2
    public private(set) var aeafLocked = false
    public private(set) var whiteBalanceLocked = false
    /// White balance is set by Kelvin and tint (which needs a single lens), not just locked.
    public private(set) var whiteBalanceManual = false
    /// The session runs on one physical lens. iOS only allows manual exposure, manual focus and
    /// Kelvin white balance there, not on the multi-lens camera that zooms seamlessly.
    public private(set) var usingSingleLens = false
    /// Colour temperature (Kelvin) and green–magenta tint while white balance is locked.
    public private(set) var whiteBalanceKelvin: Float = 5600
    public private(set) var whiteBalanceTint: Float = 0
    public static let kelvinRange: ClosedRange<Float> = 2500...10000
    public static let tintRange: ClosedRange<Float> = -100...100
    public private(set) var manualFocus = false
    public private(set) var lensPosition: Float = 0.5
    public private(set) var manualExposure = false
    public private(set) var iso: Float = 100
    public private(set) var isoRange: ClosedRange<Float> = 25...3200
    public private(set) var shutter: Double = 1.0 / 60
    public private(set) var shutterRange: ClosedRange<Double> = (1.0 / 8000)...(1.0 / 4)
    public private(set) var hasTorch = false
    public private(set) var torchOn = false
    public var flash: AVCaptureDevice.FlashMode = .off
    /// The video format the lens really took (in photo mode: the one video mode will use).
    public private(set) var videoFormat: VideoFormat = .uhd30
    /// Shorthands that work on this lens with the current colour, codec and aspect.
    public private(set) var supportedFormats: [VideoFormat] = []
    // Formats (see the Formats section): what was asked for, and what the lens really took.
    public private(set) var videoRequest = VideoRequest()
    public private(set) var photoRequest = PhotoRequest()
    public private(set) var stabilizationMode: StabilizationMode = .off
    public private(set) var activeFormat: ActiveFormat?
    /// Set when the lens couldn't do what was asked and took the closest format instead.
    public private(set) var formatNote: String?
    /// The codec of the recording under way (it can differ from the request if iOS refused it).
    public private(set) var recordingCodec: VideoCodec?
    public private(set) var formatTable: [FormatInfo] = []
    public private(set) var formatEnv = FormatEnvironment()
    private var formatTableOwner: String?
    public private(set) var focusPoint: CGPoint?
    public private(set) var toast: String?
    public private(set) var shutterBlink = false
    public private(set) var isLandscape = false
    /// How the last photo or video ended: "Video saved", or why it failed.
    public private(set) var lastCapture: (message: String, at: Date, videoSeconds: Double?)?
    /// Share live frames with connected devices and agents (Settings → Connection).
    public private(set) var liveViewEnabled = UserDefaults.standard.object(forKey: "liveView") as? Bool ?? true
    /// Why the live view is off although it is enabled, if it is.
    public private(set) var liveViewProblem: String?
    /// The camera is lent to a height measurement (reserved or paused).
    public private(set) var isMeasuring = false

    public var displayZoom: CGFloat { zoom * displayMultiplier }

    // MARK: - Lifecycle

    public var previewReady = false
    public var flashChoices: [AVCaptureDevice.FlashMode] { photoOutput.supportedFlashModes }
    public private(set) var captureThumbnail: UIImage?

    public func start() {
        guard !wantsRunning || status != .running else { return }
        wantsRunning = true
        launchSession()
    }

    /// Runs the session if the app still wants it once permission is settled. Waits for the
    /// end of a measurement that has paused the camera; its release starts the session again.
    private func launchSession() {
        startGeneration += 1
        let generation = startGeneration
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                status = .unavailable("Camera access is off. Turn it on in Settings → \(CameraHost.name).")
                return
            }
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            // Stopped, restarted or paused for a measurement while asking: that call decides.
            guard generation == startGeneration, wantsRunning, measurement.allowsSessionStart else { return }
            if !configured { configure() }
            #if targetEnvironment(simulator)
            if !configured, liveViewEnabled { simulatedFrames.start(into: frameTap) }
            #endif
            guard configured else { return }
            let s = session
            let g = gate
            // Restore before starting. Reconfiguring the format while startRunning holds
            // the session gate blocks the main thread and delays the first visible frame.
            restoreSettingsOnce()
            queue.async { g.running { if !s.isRunning { s.startRunning() } } }
            status = .running
        }
    }

    public func stop() {
        wantsRunning = false
        startGeneration += 1   // a start still asking for permission doesn't run the session
        haltSession()
    }

    private func haltSession() {
        previewReady = false
        privateFrames.clear()
        cancelOpticsTasks()
        #if targetEnvironment(simulator)
        simulatedFrames.stop()
        #endif
        frameTap.clear()
        if isRecording { movieOutput.stopRecording() }
        let s = session
        let g = gate
        queue.async { g.running { if s.isRunning { s.stopRunning() } } }
        if case .running = status { status = .idle }
    }

    private static func bestDevice(_ position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInTrueDepthCamera, .builtInWideAngleCamera]
        for t in types {
            if let d = AVCaptureDevice.default(t, for: .video, position: position) { return d }
        }
        return nil
    }

    private func configure() {
        guard let dev = Self.bestDevice(position) else {
            status = .unavailable("No camera here. The Simulator has none; on the iPhone this is the live view.")
            return
        }
        gate.beginConfiguring(); session.beginConfiguration()
        session.sessionPreset = .inputPriority
        // The Formats section picks the colour space (HDR and Log need it); the session mustn't undo it.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.automaticallyConfiguresApplicationAudioSession = false
        audio.applySession()
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            guard session.canAddInput(input) else { throw CameraError.cannotAdd }
            session.addInput(input)
            videoInput = input
            audio.attachMicrophone(to: session, queue: queue, gate: gate,
                                   channels: { [weak self] in self?.movieOutput.connection(with: .audio)?.audioChannels ?? [] },
                                   angles: { [weak self] in self?.rotationAngles ?? [:] })
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
            if session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
            photoOutput.maxPhotoQualityPrioritization = .quality
            if liveViewEnabled || monitoring || samplingCard { attachFrameOutput() }
        } catch {
            session.commitConfiguration(); gate.endConfiguring()
            status = .unavailable("Couldn't open the camera: \(error.localizedDescription)")
            return
        }
        session.commitConfiguration(); gate.endConfiguring()
        configured = true
        watchRuntimeErrors()
        adopt(dev)
    }

    // MARK: - Audio, takes and saved settings (CameraAudio*, CameraMetadata, CameraSettings*)

    /// The app's one audio owner: session plan, microphone, stereo, meters.
    @ObservationIgnored public let audio = CameraAudio.shared
    /// Slate, markers and a sidecar for each take.
    @ObservationIgnored public let takes = CameraTakes()
    /// Restores the sticky choices at start and saves their changes.
    @ObservationIgnored let settingsKeeper = CameraSettingsKeeper()

    // MARK: - Live frames

    /// Must run inside a session configuration block (or before the session starts).
    private func attachFrameOutput() {
        guard !frameOutputAttached else { return }
        guard session.canAddOutput(frameOutput) else {
            liveViewProblem = "This camera setup can't share a live view."
            return
        }
        frameOutput.alwaysDiscardsLateVideoFrames = true
        // Preview-sized frames are plenty for a remote view and cost far less than 4K ones.
        frameOutput.automaticallyConfiguresOutputBufferDimensions = false
        frameOutput.deliversPreviewSizedOutputBuffers = true
        frameOutput.setSampleBufferDelegate(monitorFrames, queue: monitorFrames.queue)
        session.addOutput(frameOutput)
        frameOutputAttached = true
        liveViewProblem = nil
    }

    private func detachFrameOutput() {
        guard frameOutputAttached else { return }
        session.removeOutput(frameOutput)
        frameOutputAttached = false
        privateFrames.clear()
        frameTap.clear()
    }

    public func setLiveViewEnabled(_ on: Bool) {
        frameTap.allowSharing(on)
        liveViewEnabled = on
        UserDefaults.standard.set(on, forKey: "liveView")
        updateFrameOutput()
    }

    public func setMonitoring(_ enabled: Bool) {
        guard monitoring != enabled else { return }
        monitoring = enabled
        if !liveViewEnabled { updateFrameOutput() }
    }

    private func updateFrameOutput() {
        guard configured, !isRecording else { return }
        gate.beginConfiguring(); session.beginConfiguration()
        if liveViewEnabled || monitoring || samplingCard {
            if frameOutputAttached {
                frameOutput.setSampleBufferDelegate(monitorFrames, queue: monitorFrames.queue)
                privateFrames.clear()
            } else { attachFrameOutput() }
        } else { detachFrameOutput() }
        session.commitConfiguration(); gate.endConfiguring()
        if frameOutputAttached, let rc = rotation { apply(previewAngle: rc.videoRotationAngleForHorizonLevelPreview, captureAngle: rc.videoRotationAngleForHorizonLevelCapture) }
    }

    /// If the session fails while the frame output is attached, drop it and carry on: taking
    /// pictures matters more than sharing the live view.
    private func watchRuntimeErrors() {
        guard runtimeErrorObserver == nil else { return }
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            let message = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown error"
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.frameOutputAttached {
                    self.gate.beginConfiguring(); self.session.beginConfiguration()
                    self.detachFrameOutput()
                    self.session.commitConfiguration(); self.gate.endConfiguring()
                    self.liveViewProblem = "Live view turned itself off after a camera error: \(message)"
                    self.flashToast("Live view off (camera error)")
                }
                // Not while the camera is stopped on purpose or lent to a measurement.
                guard self.wantsRunning, self.measurement.allowsSessionStart, self.status == .running else { return }
                let s = self.session
                let g = self.gate
                self.queue.async { g.running { if !s.isRunning { s.startRunning() } } }
            }
        }
    }

    /// Read everything the UI needs from a newly selected camera.
    private func adopt(_ dev: AVCaptureDevice) {
        baseDevice = dev
        usingSingleLens = false
        whiteBalanceManual = false
        displayMultiplier = dev.displayVideoZoomFactorMultiplier
        physicalLenses = []
        if dev.isVirtualDevice {
            // Widest first, each starting at the zoom where the multi-lens camera switches to it.
            let order: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
            let parts = dev.constituentDevices.sorted { (order.firstIndex(of: $0.deviceType) ?? 9) < (order.firstIndex(of: $1.deviceType) ?? 9) }
            let starts = [dev.minAvailableVideoZoomFactor] + dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
            for (i, part) in parts.enumerated() where i < starts.count {
                physicalLenses.append((starts[i] * displayMultiplier, part))
            }
        }

        let main = 1 / displayMultiplier
        var factors = [dev.minAvailableVideoZoomFactor] + dev.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        let crop2 = 2 / displayMultiplier
        if !factors.contains(where: { abs($0 - crop2) < 0.01 }) { factors.append(crop2) }
        let upper = min(dev.maxAvailableVideoZoomFactor, 25 / displayMultiplier)
        zoomRange = dev.minAvailableVideoZoomFactor...max(upper, dev.minAvailableVideoZoomFactor)
        lenses = Array(Set(factors.filter { zoomRange.contains($0) }))
            .sorted()
            .map { Lens(factor: $0, label: Self.zoomLabel($0 * displayMultiplier)) }
        zoomShortcuts = lenses

        activate(dev)
        setZoom(main)
        if !restorePhotoLensIfNeeded() { restoreVideoLensIfNeeded() }
    }

    /// Make `dev` the camera in use (its input is already in the session).
    private func activate(_ dev: AVCaptureDevice) {
        device = dev
        hasTorch = dev.hasTorch
        torchOn = false
        applyFormatForMode()
        attachRotation()
        if exposureBias != 0 { setExposureBias(exposureBias) }
    }

    // MARK: - Single lens (manual controls and high-resolution photos)

    private func lens(forDisplayZoom z: CGFloat) -> (start: CGFloat, device: AVCaptureDevice)? {
        physicalLenses.last { $0.start <= z + 0.001 } ?? physicalLenses.first
    }

    private func switchInput(to dev: AVCaptureDevice) -> Bool {
        guard !isRecording, let newInput = try? AVCaptureDeviceInput(device: dev) else { return false }
        let old = videoInput
        var ok = false
        gate.beginConfiguring(); session.beginConfiguration()
        if let old { session.removeInput(old) }
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            videoInput = newInput
            ok = true
        } else if let old {
            session.addInput(old)
        }
        session.commitConfiguration(); gate.endConfiguring()
        return ok
    }

    /// Move the session onto the physical lens for the current zoom. True if manual controls
    /// can now be used (also when the camera is a single lens anyway, like the front one).
    private func useSingleLens() -> Bool {
        guard let dev = device else { return false }
        guard dev.isVirtualDevice else { return true }
        guard !isRecording else {
            flashToast("Stop recording to switch to manual")
            return false
        }
        guard let lens = lens(forDisplayZoom: zoom * displayMultiplier), switchInput(to: lens.device) else { return false }
        usingSingleLens = true
        activate(lens.device)
        setZoom(zoom)
        return true
    }

    /// Return to seamless zoom when neither manual controls nor photo size require one lens.
    @discardableResult
    private func releaseSingleLensIfIdle() -> Bool {
        guard usingSingleLens, !manualExposure, !manualFocus, !whiteBalanceManual, !isRecording,
              let base = baseDevice else { return false }
        if mode == .photo {
            if photoRequest.format == .raw { return false }
            if let mp = photoRequest.megapixels, !photoSizes(for: base).contains(mp) { return false }
        } else if let dev = device,
                  FormatSolver.needsSingleLens(videoRequest, multiLens: formats(of: base), lens: formats(of: dev), env: formatEnv) {
            return false   // e.g. 4K 60 on an iPhone 13: only the lens records it
        }
        guard switchInput(to: base) else { return false }
        usingSingleLens = false
        let keepLock = whiteBalanceLocked
        activate(base)
        setZoom(zoom)
        if keepLock { lockWhiteBalance(true) }
        return true
    }

    /// After changing lens while manual: put the manual settings onto the new lens.
    private func reapplyManual() {
        guard let dev = device else { return }
        if manualExposure, dev.isExposureModeSupported(.custom) {
            try? applyCustomExposure()
        }
        if manualFocus, dev.isLockingFocusWithCustomLensPositionSupported {
            try? dev.lockForConfiguration()
            dev.setFocusModeLocked(lensPosition: lensPosition)
            dev.unlockForConfiguration()
        }
        if whiteBalanceManual { try? applyWhiteBalance(kelvin: whiteBalanceKelvin, tint: whiteBalanceTint) }
    }

    /// The Kelvin and tint the camera is using now, if its gains are readable.
    private static func whiteBalance(of dev: AVCaptureDevice) -> (kelvin: Float, tint: Float)? {
        let g = dev.deviceWhiteBalanceGains
        let top = dev.maxWhiteBalanceGain
        // Converting gains outside 1…max raises an exception (they are 0 before the camera runs).
        guard g.redGain >= 1, g.greenGain >= 1, g.blueGain >= 1, g.redGain <= top, g.greenGain <= top, g.blueGain <= top else { return nil }
        let v = dev.temperatureAndTintValues(for: g)
        return (v.temperature, v.tint)
    }

    /// What the camera is doing right now, read from the device: useful while it is on auto.
    public var liveReadings: (iso: Float, shutter: Double, kelvin: Float?, tint: Float?, lensPosition: Float)? {
        guard let dev = device, status == .running else { return nil }
        let wb = Self.whiteBalance(of: dev)
        let seconds = dev.exposureDuration.seconds
        return (dev.iso, seconds.isFinite ? seconds : shutter, wb?.kelvin, wb?.tint, dev.lensPosition)
    }

    /// Clockwise turn of the screen from portrait, independent of the sensor's native angle.
    private var interfaceAngle: Double {
        switch (previewLayer?.delegate as? UIView)?.window?.windowScene?.interfaceOrientation {
        case .landscapeLeft: 90
        case .landscapeRight: -90
        case .portraitUpsideDown: 180
        default: 0
        }
    }

    /// The rotation angles in play, for diagnosing orientation: what iOS says a level capture
    /// needs, and what the shared-frame connection is set to.
    public var rotationAngles: [String: Double] {
        var out = ["interface": interfaceAngle]
        if let rc = rotation {
            out["capture"] = Double(rc.videoRotationAngleForHorizonLevelCapture)
            out["preview"] = Double(rc.videoRotationAngleForHorizonLevelPreview)
        }
        if let conn = frameOutput.connection(with: .video) { out["frames"] = Double(conn.videoRotationAngle) }
        return out
    }

    /// A zoom change is still animating (or switching lens).
    public var isZooming: Bool { device?.isRampingVideoZoom ?? false }

    public static func zoomLabel(_ z: CGFloat) -> String {
        let r = (z * 10).rounded() / 10
        return r == r.rounded() ? String(format: "%.0f", r) : String(format: "%.1f", r)
    }

    public static func zoomButtons(lenses: [Lens], secondary: [CGFloat], multiplier: CGFloat,
                            range: ClosedRange<CGFloat>) -> [Lens] {
        var buttons = lenses
        for factor in secondary where range.contains(factor) {
            let label = zoomLabel(factor * multiplier)
            if !buttons.contains(where: { $0.label == label }) {
                buttons.append(Lens(factor: factor, label: label))
            }
        }
        return buttons.sorted { $0.factor < $1.factor }
    }

    // MARK: - Formats
    //
    // Each lens has its own table of formats (CameraFormats.swift). Video mode runs the format
    // solved for `videoRequest`; photo mode runs a photo format with the size in `photoRequest`,
    // so photo size doesn't depend on the video format. A lens change never fails: a lens that
    // can't do the request gets the closest format and `formatNote` says so. An explicit request
    // (`setVideoRequest`) is refused instead, with the reason. `activeFormat` is read back from
    // the device, so the state reports what the lens really took.

    public var digitalStabilization: Bool { stabilizationMode != .off }

    /// Apple Log is running in video mode. iOS turns the photo output off then.
    public var logActive: Bool { activeFormat.map { !$0.forPhotos && $0.colorSpace.color.isLog } ?? false }

    /// The photo priority really used: see `PhotoSolver.quality`.
    public var photoQualityInUse: PhotoQuality {
        PhotoSolver.quality(photoRequest.quality, format: photoRequest.format, manualExposure: manualExposure).0
    }

    private func photoSizes(for dev: AVCaptureDevice) -> [Int] {
        if let sizes = photoSizesByDevice[dev.uniqueID] { return sizes }
        let table = formatTableOwner == dev.uniqueID ? formatTable : FormatInfo.table(for: dev)
        let sizes = PhotoSolver.offeredMegapixels(in: table)
        photoSizesByDevice[dev.uniqueID] = sizes
        return sizes
    }

    /// The combined camera can omit sizes offered by the lens at the current zoom.
    public var photoResolutions: [Int] {
        guard let device else { return [] }
        let sizes = photoSizes(for: device)
        guard device.isVirtualDevice, let lens = lens(forDisplayZoom: zoom * displayMultiplier) else { return sizes }
        return Set(sizes).union(photoSizes(for: lens.device)).sorted()
    }

    private func formats(of dev: AVCaptureDevice) -> [FormatInfo] {
        if formatTableOwner == dev.uniqueID { return formatTable }
        if let table = formatTablesByDevice[dev.uniqueID] { return table }
        let table = FormatInfo.table(for: dev)
        formatTablesByDevice[dev.uniqueID] = table
        return table
    }

    /// The single lens the multi-lens camera is zoomed to, while the multi-lens camera is in use.
    private var zoomedLens: AVCaptureDevice? {
        guard let device, device.isVirtualDevice else { return nil }
        return lens(forDisplayZoom: zoom * displayMultiplier)?.device
    }

    /// The camera in use, or the lens it is zoomed to, can record `r`.
    public func offers(_ r: VideoRequest) -> Bool {
        if !FormatSolver.candidates(r, in: formatTable, env: formatEnv).isEmpty { return true }
        return zoomedLens.map { !FormatSolver.candidates(r, in: formats(of: $0), env: formatEnv).isEmpty } ?? false
    }

    private func videoNeedsSingleLens(_ r: VideoRequest) -> Bool {
        guard let lens = zoomedLens else { return false }
        return FormatSolver.needsSingleLens(r, multiLens: formatTable, lens: formats(of: lens), env: formatEnv)
    }

    /// Video mode with a format only one lens records (4K 60 on an iPhone 13): move onto that lens.
    @discardableResult
    private func restoreVideoLensIfNeeded() -> Bool {
        guard mode == .video, !isRecording, videoNeedsSingleLens(videoRequest) else { return false }
        return useSingleLens()
    }

    @discardableResult
    private func restorePhotoLensIfNeeded() -> Bool {
        guard mode == .photo, let mp = photoRequest.megapixels,
              let device, device.isVirtualDevice, !photoSizes(for: device).contains(mp),
              photoResolutions.contains(mp) else { return false }
        return useSingleLens()
    }

    /// Apply the input, format and photo dimensions in one session transaction.
    /// Otherwise iOS rebuilds the capture pipeline after each intermediate change.
    private func applyModeAndPhotoLens() {
        guard device != nil, !isRecording else { return }
        gate.beginConfiguring()
        session.beginConfiguration()
        defer { session.commitConfiguration(); gate.endConfiguring() }
        // Switching inputs already applies the new mode's format.
        if restorePhotoLensIfNeeded() || restoreVideoLensIfNeeded() || releaseSingleLensIfIdle() { return }
        applyFormatForMode()
    }

    /// Select an exact size from the phone UI without changing focus or exposure mode.
    public func setPhotoResolution(_ mp: Int) throws -> [String] {
        guard mode == .photo, !isRecording, photoResolutions.contains(mp) else {
            throw FormatRefusal("This camera can't take \(mp) MP photos right now.")
        }
        let previous = photoRequest.megapixels
        photoRequest.megapixels = mp
        applyModeAndPhotoLens()
        let refusal = PhotoSolver.unavailable(photoRequest.format, photoCapabilities)
        guard photoSize?.megapixelsLabel == mp, refusal == nil else {
            photoRequest.megapixels = previous
            applyModeAndPhotoLens()
            throw FormatRefusal(refusal ?? "Couldn't set the resolution to \(mp) MP.")
        }
        return []
    }

    /// Mirror the output's dimensions so SwiftUI observes changes even on the same lens.
    public private(set) var photoSize: PixelSize?

    public var photoCapabilities: PhotoCapabilities {
        PhotoCapabilities(heif: photoOutput.availablePhotoCodecTypes.contains(.hevc),
                          proRAW: photoOutput.isAppleProRAWSupported,
                          bayerRAW: photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) },
                          virtualDevice: device?.isVirtualDevice ?? false,
                          photoModeOnBack: mode == .photo && position == .back)
    }

    /// The stabilization modes of the video format (nil before a camera is open).
    public var videoStabilizationModes: Set<StabilizationMode>? {
        if let a = activeFormat, !a.forPhotos { return a.info.stabilization }
        return FormatSolver.nearest(videoRequest, in: formatTable, env: formatEnv)?.format.stabilization
    }

    /// What the movie output's video connection is really stabilizing with.
    public var stabilizationActive: StabilizationMode? {
        movieOutput.connection(with: .video).flatMap { StabilizationMode(avRawValue: $0.activeVideoStabilizationMode.rawValue) }
    }

    /// F02 hook: above 60 fps the frames are for slow motion, and the live view (FrameTap) should
    /// only need about 30 of them a second to save heat and battery; the recording keeps every
    /// frame. Nil means "every frame". FrameTap doesn't read this yet.
    public var liveViewTargetFPS: Int? {
        guard let a = activeFormat, !a.forPhotos, a.fps >= FormatSolver.highFrameRate else { return nil }
        return 30
    }

    /// The settings picker's shorthand: a resolution and frame rate, keeping colour, codec and aspect.
    public func applyVideoFormat(_ f: VideoFormat) {
        var r = videoRequest
        r.resolution = f.resolution
        r.fps = Int(f.fps)
        do { try setVideoRequest(r) } catch { flashToast(error.localizedDescription) }
    }

    /// Chooses the video format. Throws why not and leaves everything as it was. In photo mode the
    /// request is checked against this lens and used when the camera goes back to video mode.
    @discardableResult
    public func setVideoRequest(_ request: VideoRequest) throws -> [String] {
        var r = request
        if let refusal = check(.changeFormat) { throw refusal }
        guard var dev = device else { throw FormatRefusal("The camera isn't running.") }
        loadFormats(for: dev)
        // Only the lens can record it: move there (video mode) or check it against that lens (photo mode).
        var lensNote: String?
        var table = formatTable
        if videoNeedsSingleLens(r), let lens = zoomedLens {
            lensNote = "\(r.label) records on \(FormatEnvironment.lensName(lens)) alone, so zoom jumps between lenses instead of blending. A lower rate brings seamless zoom back."
            if mode == .video {
                guard useSingleLens(), let now = device else { throw FormatRefusal("The camera couldn't switch to one lens for \(r.label).") }
                dev = now
                table = formatTable
            } else {
                table = formats(of: lens)
            }
        }
        var done = false
        defer { if !done, lensNote != nil { releaseSingleLensIfIdle() } }   // refused: back to seamless zoom
        let choice = try FormatSolver.solve(r, in: table, env: formatEnv, stabilization: stabilizationMode).get()
        if r.codec.isProRes, let why = RecordingBudget.refusal(r.codec, width: choice.format.width, height: choice.format.height,
                                                               fps: r.fps, freeBytes: freeRecordingBytes()) {
            throw FormatRefusal(why)
        }
        var notes = choice.notes + (lensNote.map { [$0] } ?? [])
        if mode == .video {
            guard apply(choice, on: dev) else {
                applyFormatForMode()   // back to the previous request
                throw FormatRefusal("The camera couldn't switch to \(r.label).")
            }
            let codecs = movieOutput.availableVideoCodecTypes
            // Apple Log records only as ProRes on iPhone: take the best ProRes that fits.
            let offered = Set(VideoCodec.allCases.filter { codecs.contains($0.av) })
            let free = freeRecordingBytes()
            if !codecs.isEmpty, let swap = FormatSolver.recordingCodec(for: r, offered: offered, fits: {
                RecordingBudget.refusal($0, width: choice.format.width, height: choice.format.height, fps: r.fps, freeBytes: free) == nil
            }) {
                notes.append(swap.note)
                r.codec = swap.codec
            }
            if !codecs.isEmpty, !codecs.contains(r.codec.av) {
                applyFormatForMode()
                throw FormatRefusal(r.codec.isProRes
                    ? "\(r.codec.label) isn't offered at \(r.label) on this iPhone. Apple limits ProRes by model and storage: 128 GB models record ProRes at HD 30 only, and some rates need external storage."
                    : "\(r.codec.label) isn't offered at \(r.label) on this iPhone.")
            }
            reapplyManual()
        } else {
            notes.append("Saved for video mode: the camera is in photo mode now.")
        }
        videoRequest = r
        done = true
        formatNote = nil
        // A rate the multi-lens camera records again: back to seamless zoom (unless manual needs the lens).
        if lensNote == nil, mode == .video, usingSingleLens { releaseSingleLensIfIdle() }
        refreshOfferedFormats()
        if stabilizationMode != .off, !choice.format.stabilization.contains(stabilizationMode) {
            notes.append("\(stabilizationMode.rawValue) stabilization isn't available at \(r.label), so recordings won't be stabilized that way.")
        }
        if let minutes = RecordingBudget.minutesLeft(r.codec, width: choice.format.width, height: choice.format.height,
                                                     fps: r.fps, freeBytes: freeRecordingBytes()) {
            notes.append("About \(Int(minutes)) minutes of \(r.codec.label) fit in the free space.")
        }
        return notes
    }

    /// Chooses the photo file format, size and priority. Throws why not.
    @discardableResult
    public func setPhotoRequest(_ p: PhotoRequest) throws -> [String] {
        guard let dev = device else { throw FormatRefusal("The camera isn't running.") }
        loadFormats(for: dev)
        let photoFormat = PhotoSolver.photoModeFormat(in: formatTable, megapixels: p.megapixels)
        let size = try PhotoSolver.size(megapixels: p.megapixels, among: photoFormat?.photoSizes ?? [], lens: formatEnv.lens).get()
        if let why = PhotoSolver.unavailable(p.format, photoCapabilities) { throw FormatRefusal(why) }
        let proRAW = p.format == .proRAW
        if photoOutput.isAppleProRAWSupported, photoOutput.isAppleProRAWEnabled != proRAW {
            // A long reconfiguration of the photo pipeline.
            if isRecording { throw FormatRefusal("Stop the recording before switching Apple ProRAW on or off.") }
            gate.beginConfiguring(); session.beginConfiguration()
            photoOutput.isAppleProRAWEnabled = proRAW
            session.commitConfiguration(); gate.endConfiguring()
        }
        photoRequest = p
        var notes: [String] = []
        if mode == .photo {
            applyFormatForMode()
        } else {
            applyPhotoDimensions()
            let now = photoOutput.maxPhotoDimensions
            if Int(now.width) * Int(now.height) * 10 < size.pixels * 9 {
                notes.append("In video mode at \(videoFormat.rawValue) photos are up to \(PixelSize(width: Int(now.width), height: Int(now.height)).megapixelsLabel) MP; photo mode gives \(size.megapixelsLabel) MP.")
            }
        }
        if let note = PhotoSolver.quality(p.quality, format: p.format, manualExposure: manualExposure).1 { notes.append(note) }
        return notes
    }

    /// Chooses the stabilization for recordings. Throws if the video format doesn't offer it.
    @discardableResult
    public func setStabilization(_ m: StabilizationMode) throws -> [String] {
        let mode = try StabilizationSolver.resolve(m, available: videoStabilizationModes, env: formatEnv,
                                                   formatLabel: videoFormat.rawValue).get()
        stabilizationMode = mode
        guard !isRecording else { return ["Applies from the next recording."] }
        if let conn = movieOutput.connection(with: .video), conn.isVideoStabilizationSupported, let av = mode.av {
            conn.preferredVideoStabilizationMode = av
        }
        return []
    }

    /// The old on/off switch: on is standard stabilization (or the closest mode the format has).
    public func setDigitalStabilization(_ on: Bool) {
        do { try setStabilization(StabilizationSolver.legacy(on: on, available: videoStabilizationModes)) } catch {
            flashToast(error.localizedDescription)
        }
    }

    /// What this lens can do, for list_formats.
    public func formatCatalog() -> [String: Any] {
        let photoSizes = PhotoSolver.photoModeFormat(in: formatTable, megapixels: nil)?.photoSizes ?? []
        var out = FormatCatalog.describe(formatTable, env: formatEnv, photo: photoCapabilities, photoSizes: photoSizes)
        let codecs = movieOutput.availableVideoCodecTypes
        out["codecs_now"] = codecs.compactMap { VideoCodec(fourCC: $0.rawValue)?.rawValue }
        // The catalog sees one lens's table; 48 MP can live on the lens the multi-lens camera is zoomed to.
        if var gaps = out["unavailable"] as? [String: String] {
            gaps["photo_24mp"] = FormatCatalog.twentyFourMegapixelNote(offered: photoResolutions)
            out["unavailable"] = gaps
        }
        if let lens = zoomedLens {
            let here = Set(FormatSolver.offered(videoRequest, in: formatTable, env: formatEnv))
            let extra = FormatSolver.offered(videoRequest, in: [], alsoOn: formats(of: lens), env: formatEnv).filter { !here.contains($0) }
            if !extra.isEmpty {
                out["single_lens_formats"] = extra.map(\.rawValue)
                out["single_lens_note"] = "These record on \(FormatEnvironment.lensName(lens)) alone: set_video_format accepts them and zoom then jumps between lenses instead of blending."
                if var gaps = out["unavailable"] as? [String: String], extra.contains(where: { $0.rawValue == "4K 120" }) {
                    gaps["4K 120"] = nil
                    out["unavailable"] = gaps
                }
            }
        }
        // ProRes RAW (F06): reported only. Its codecs are iOS 26 constants.
        if #available(iOS 26.0, *), codecs.contains(.proResRAW) || codecs.contains(.proResRAWHQ) {
            var gaps = out["unavailable"] as? [String: String] ?? [:]
            gaps["prores_raw"] = "This iPhone can record ProRes RAW with the current format, but \(CameraHost.name) doesn't record it yet."
            out["unavailable"] = gaps
        }
        if let modes = videoStabilizationModes {
            out["stabilization"] = StabilizationMode.allCases.filter { modes.contains($0) }.map(\.rawValue)
        }
        return out
    }

    private func loadFormats(for dev: AVCaptureDevice) {
        guard formatTableOwner != dev.uniqueID else { return }
        formatTableOwner = dev.uniqueID
        formatTable = FormatInfo.table(for: dev)
        formatEnv = FormatEnvironment(device: dev)
    }

    private func refreshOfferedFormats() {
        let lens = zoomedLens
        offeredLensID = lens?.uniqueID
        supportedFormats = FormatSolver.offered(videoRequest, in: formatTable, alsoOn: lens.map(formats(of:)) ?? [], env: formatEnv)
    }

    /// Puts the camera on the format for the current mode and lens. Never fails: a lens that
    /// can't do the request gets the closest format, and `formatNote` says so.
    private func applyFormatForMode() {
        guard let dev = device, !isRecording else { return }
        loadFormats(for: dev)
        if mode == .photo {
            if let info = PhotoSolver.photoModeFormat(in: formatTable, megapixels: photoRequest.megapixels) {
                var r = VideoRequest()
                r.resolution = info.resolution ?? .uhd
                r.aspect = info.aspect ?? .standard
                apply(FormatChoice(format: info, request: r, colorSpace: info.colorSpace(for: .sdr)), on: dev, forPhotos: true)
                formatNote = nil
                // What video mode will run on this lens, so the state doesn't name a format it can't do.
                if let next = FormatSolver.nearest(videoRequest, in: formatTable, env: formatEnv, stabilization: stabilizationMode) {
                    videoFormat = next.request.shorthand
                }
                if let mp = photoRequest.megapixels, case .failure(let why) = PhotoSolver.size(megapixels: mp, among: info.photoSizes, lens: formatEnv.lens) {
                    formatNote = why.reason
                }
            } else {
                formatNote = "\(formatEnv.lens.capitalizedFirst) has no photo format \(CameraHost.name) can use."
                readBackFormat(dev, forPhotos: true)
            }
        } else if let choice = FormatSolver.nearest(videoRequest, in: formatTable, env: formatEnv, stabilization: stabilizationMode) {
            apply(choice, on: dev)
            formatNote = choice.fallback
        } else {
            formatNote = "\(formatEnv.lens.capitalizedFirst) has no video format \(CameraHost.name) can use."
            readBackFormat(dev, forPhotos: false)
        }
        refreshOfferedFormats()
    }

    /// Puts `dev` on a format, then reads back what it really took into `activeFormat`.
    @discardableResult
    private func apply(_ choice: FormatChoice, on dev: AVCaptureDevice, forPhotos: Bool = false) -> Bool {
        guard choice.format.index < dev.formats.count else { return false }
        let fm = dev.formats[choice.format.index]
        gate.beginConfiguring(); session.beginConfiguration()
        do {
            try dev.lockForConfiguration()
            dev.activeFormat = fm
            if let cs = choice.colorSpace.av, fm.supportedColorSpaces.contains(cs) { dev.activeColorSpace = cs }
            if let frame = Self.frameDuration(fps: choice.request.fps, in: fm) {
                dev.activeVideoMinFrameDuration = frame
                dev.activeVideoMaxFrameDuration = frame
            }
            dev.unlockForConfiguration()
        } catch {
            session.commitConfiguration(); gate.endConfiguring()
            flashToast("Couldn't switch to \(choice.request.label)")
            readBackFormat(dev, forPhotos: forPhotos, requestedFPS: choice.request.fps)
            return false
        }
        session.commitConfiguration(); gate.endConfiguring()
        biasRange = dev.minExposureTargetBias...dev.maxExposureTargetBias
        isoRange = fm.minISO...fm.maxISO
        shutterRange = max(fm.minExposureDuration.seconds, 1.0 / 16000)...min(fm.maxExposureDuration.seconds, 1.0 / 2)
        iso = min(max(iso, isoRange.lowerBound), isoRange.upperBound)
        shutter = min(max(shutter, shutterRange.lowerBound), shutterRange.upperBound)
        readBackFormat(dev, forPhotos: forPhotos, requestedFPS: choice.request.fps)
        applyPhotoDimensions()
        // A new frame rate moves the shutter limit, and a 180° target must follow the new fps.
        if manualExposure, dev.isExposureModeSupported(.custom) { try? applyCustomExposure() }
        return true
    }

    /// `activeFormat` and `videoFormat` from what the device is really running, not what was asked.
    private func readBackFormat(_ dev: AVCaptureDevice, forPhotos: Bool, requestedFPS: Int? = nil) {
        let now = dev.activeFormat
        // A physical lens reports zoom relative to itself. Keep the combined
        // camera's buttons while manual control or 48 MP uses a single lens.
        if dev == baseDevice {
            zoomShortcuts = Self.zoomButtons(lenses: lenses, secondary: now.secondaryNativeResolutionZoomFactors,
                                            multiplier: displayMultiplier, range: zoomRange)
        }
        let frame = dev.activeVideoMinFrameDuration.seconds
        let fps = frame.isFinite && frame > 0 ? Int((1 / frame).rounded()) : (requestedFPS ?? Int(now.videoSupportedFrameRateRanges.first?.maxFrameRate ?? 30))
        activeFormat = ActiveFormat(info: FormatInfo(now, index: dev.formats.firstIndex(of: now) ?? -1), fps: fps,
                                    colorSpace: CaptureColorSpace(rawValue: dev.activeColorSpace.rawValue) ?? .sRGB,
                                    forPhotos: forPhotos, lens: formatEnv.lens)
        if !forPhotos, let label = activeFormat?.shorthand { videoFormat = label }
    }

    /// 1/fps, kept inside the format's own range (setting a duration outside it raises).
    private static func frameDuration(fps: Int, in fm: AVCaptureDevice.Format) -> CMTime? {
        let f = Double(fps)
        guard let range = fm.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= f + 0.1 && $0.maxFrameRate >= f - 0.1 }) else {
            return nil
        }
        if f >= range.maxFrameRate { return range.minFrameDuration }
        if f <= range.minFrameRate { return range.maxFrameDuration }
        return CMTime(value: 1, timescale: Int32(fps))
    }

    /// The photo size for the active format: in photo mode the size asked for, during video the
    /// largest the video format allows up to it.
    private func applyPhotoDimensions() {
        defer {
            let d = photoOutput.maxPhotoDimensions
            photoSize = d.width > 0 && d.height > 0 ? PixelSize(width: Int(d.width), height: Int(d.height)) : nil
        }
        guard let a = activeFormat else { return }
        let size = a.forPhotos
            ? ((try? PhotoSolver.size(megapixels: photoRequest.megapixels, among: a.info.photoSizes).get()) ?? a.info.largestPhoto)
            : PhotoSolver.sizeAtMost(megapixels: photoRequest.megapixels, among: a.info.photoSizes)
        guard let size else { return }
        photoOutput.maxPhotoDimensions = CMVideoDimensions(width: Int32(size.width), height: Int32(size.height))
    }

    /// Settings for the next photo, from `photoRequest` and what the output offers right now.
    private func photoSettings() -> Result<AVCapturePhotoSettings, FormatRefusal> {
        let p = photoRequest
        let settings: AVCapturePhotoSettings
        let format = PhotoSolver.stillFormat(p.format, recording: isRecording ? recordingCodec : nil)
        switch format {
        case .heif, .jpeg:
            let codec: AVVideoCodecType = format == .heif ? .hevc : .jpeg
            settings = photoOutput.availablePhotoCodecTypes.contains(codec)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
                : AVCapturePhotoSettings()
        case .proRAW, .raw:
            let proRAW = p.format == .proRAW
            guard let type = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                proRAW ? AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) : AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }) else {
                return .failure(FormatRefusal(PhotoSolver.unavailable(p.format, photoCapabilities)
                                              ?? "\(p.format.label) isn't available with the current lens and format. Use heif or jpeg."))
            }
            // AVFoundation rule: Bayer RAW is captured without zoom.
            if !proRAW, let z = device?.videoZoomFactor, abs(z - 1) > 0.001 {
                return .failure(FormatRefusal("Bayer RAW can't be zoomed: go back to this lens's own zoom step, or use proraw."))
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: type)   // a DNG file
        }
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        let q = photoQualityInUse.av
        settings.photoQualityPrioritization = q.rawValue <= photoOutput.maxPhotoQualityPrioritization.rawValue ? q : photoOutput.maxPhotoQualityPrioritization
        return .success(settings)
    }

    /// Stabilization and codec for the recording about to start. A codec iOS no longer offers
    /// (it can depend on storage) falls back to HEVC, and the state says so.
    private func configureMovieConnection(_ conn: AVCaptureConnection) {
        if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = stabilizationMode.av ?? .off }
        let available = movieOutput.availableVideoCodecTypes
        var codec = videoRequest.codec
        if !available.contains(codec.av), let fallback = [VideoCodec.hevc, .h264].first(where: { available.contains($0.av) }) {
            formatNote = "\(codec.label) isn't available for this recording, so it is \(fallback.label)."
            flashToast("Recording \(fallback.label): \(codec.label) isn't available")
            codec = fallback
        }
        if available.contains(codec.av) { movieOutput.setOutputSettings([AVVideoCodecKey: codec.av], for: conn) }
        recordingCodec = codec
    }

    /// Why a ProRes recording shouldn't start (too little space), or nil.
    private func recordingStorageRefusal() -> String? {
        guard videoRequest.codec.isProRes, let a = activeFormat, !a.forPhotos else { return nil }
        return RecordingBudget.refusal(videoRequest.codec, width: a.info.width, height: a.info.height, fps: a.fps,
                                       freeBytes: freeRecordingBytes())
    }

    // MARK: - Lenses & zoom

    public func setZoom(_ factor: CGFloat, animated: Bool = false) {
        guard var dev = device else { return }
        let z = min(max(factor, zoomRange.lowerBound), zoomRange.upperBound)
        var deviceFactor = z, applied = z
        if usingSingleLens {
            // On single lenses: pick the lens for this zoom, and zoom digitally within it.
            let display = z * displayMultiplier
            if let lens = lens(forDisplayZoom: display), lens.device != dev, switchInput(to: lens.device) {
                activate(lens.device)
                reapplyManual()
                dev = lens.device
            }
            let start = physicalLenses.first { $0.device == dev }?.start ?? 1
            deviceFactor = min(max(display / start, dev.minAvailableVideoZoomFactor), dev.maxAvailableVideoZoomFactor)
            applied = deviceFactor * start / displayMultiplier
        }
        do {
            try dev.lockForConfiguration()
            if animated { dev.ramp(toVideoZoomFactor: deviceFactor, withRate: 12) } else { dev.videoZoomFactor = deviceFactor }
            dev.unlockForConfiguration()
            zoom = applied
        } catch {}
        // Zoomed onto another lens of the multi-lens camera: its own rates join the format menu.
        if let lens = zoomedLens, lens.uniqueID != offeredLensID { refreshOfferedFormats() }
    }

    public func select(_ lens: Lens) { setZoom(lens.factor, animated: true) }

    /// One click of the gimbal's dial / touch ring.
    public func zoomStep(_ direction: Int) {
        setZoom(zoom * (direction > 0 ? 1.12 : 1 / 1.12), animated: true)
    }

    public func cycleLens() {
        guard !lenses.isEmpty else { return }
        let next = lenses.first { $0.factor > zoom + 0.01 } ?? lenses[0]
        select(next)
        flashToast("\(next.label)×")
    }

    public var activeLens: Lens? {
        zoomShortcuts.min { abs($0.factor - zoom) < abs($1.factor - zoom) }.flatMap { abs($0.factor - zoom) < 0.05 ? $0 : nil }
    }

    public func flipCamera() {
        guard check(.flip) == nil else { return }
        let target: AVCaptureDevice.Position = position == .back ? .front : .back
        guard let dev = Self.bestDevice(target), let newInput = try? AVCaptureDeviceInput(device: dev) else { return }
        gate.beginConfiguring(); session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(newInput) {
            session.addInput(newInput)
            videoInput = newInput
            position = target
        } else if let old = videoInput {
            session.addInput(old)
        }
        session.commitConfiguration(); gate.endConfiguring()
        manualFocus = false; manualExposure = false; aeafLocked = false; whiteBalanceLocked = false; exposureBias = 0
        cancelOpticsTasks()
        adopt(videoInput?.device ?? dev)
    }

    // MARK: - Focus, exposure, white balance
    //
    // One implementation for every caller: the camera screen, the Watch, the gimbal and the hub
    // (through CameraOpticsControls). The throwing forms say why a change was refused; the plain
    // ones the camera screen uses show that as a toast. The rules themselves are pure values in
    // CameraOptics.swift; live-picture reads (loupe, sharpness) and coordinate conversions are in
    // CameraOpticsEngine.swift.

    /// What custom exposure does while `manualExposure` is on.
    public private(set) var customExposureMode: CameraExposureMode = .manual
    /// The shutter as asked for. An angle follows the frame rate; `shutter` is what is applied.
    public private(set) var shutterTarget: CameraShutter = .seconds(1.0 / 60)
    /// Why iOS 27's own priority mode was refused last time, so the loop's note can say.
    @ObservationIgnored public private(set) var nativePriorityRefusal: String?
    /// How the current priority mode runs, if one is on.
    public private(set) var priorityEngine: ExposurePriorityEngine?
    /// Why a priority mode can't reach a normal exposure (the free parameter is at its limit).
    public private(set) var exposureLimit: String?
    /// "daylight" … "flash", or "grey_card", while white balance was set that way.
    public private(set) var whiteBalancePresetName: String?
    /// Who last changed each area: "phone", "agent", "browser: Safari" …
    public private(set) var focusOwner: String?
    public private(set) var exposureOwner: String?
    public private(set) var whiteBalanceOwner: String?
    /// The autofocus and exposure points of interest (capture-device coordinates), and the lens
    /// they were set on: a lens change resets them.
    public private(set) var focusDevicePoint: CGPoint?
    public private(set) var exposureDevicePoint: CGPoint?
    @ObservationIgnored private var pointsDevice: ObjectIdentifier?
    public private(set) var facePriority: FacePriority = .auto
    private var facePriorityDevice: ObjectIdentifier?
    /// The focus pull under way, if any.
    public private(set) var focusRamp: FocusRamp?
    @ObservationIgnored private var opticsTasks = OpticsTasks()
    @ObservationIgnored private var ownerSince: [OpticsArea: Date] = [:]

    public enum OpticsArea: Hashable { case focus, exposure, whiteBalance }

    private struct OpticsTasks {
        var ramp: Task<Void, Error>?
        var rampGeneration = 0
        var exposure: Task<Void, Never>?
        var exposureGeneration = 0
        var resumeArmed = false
    }

    /// What exposure is doing: auto, or the custom mode.
    public var exposureMode: CameraExposureMode { manualExposure ? customExposureMode : .auto }

    /// Frames per second the camera runs at, read from the device so it follows every format change.
    public var frameRate: Double {
        if let d = device?.activeVideoMinFrameDuration, d.isValid, d.seconds > 0 { return 1 / d.seconds }
        return 30
    }

    /// The active format's size, in the sensor's own (landscape) orientation.
    public var formatDimensions: CMVideoDimensions? {
        device.map { CMVideoFormatDescriptionGetDimensions($0.activeFormat.formatDescription) }
    }

    /// Lens-specific state only counts on the lens it was set on.
    private var deviceID: ObjectIdentifier? { device.map(ObjectIdentifier.init) }
    public var activeFocusDevicePoint: CGPoint? { pointsDevice == deviceID ? focusDevicePoint : nil }
    public var activeExposureDevicePoint: CGPoint? { pointsDevice == deviceID ? exposureDevicePoint : nil }
    public var activeFacePriority: FacePriority { facePriorityDevice == deviceID ? facePriority : .auto }

    /// Who changed `area` last and how long ago, if anyone did.
    public func recentOwner(_ area: OpticsArea) -> (owner: String, seconds: Double)? {
        let owner: String?
        switch area {
        case .focus: owner = focusOwner
        case .exposure: owner = exposureOwner
        case .whiteBalance: owner = whiteBalanceOwner
        }
        guard let owner, let since = ownerSince[area] else { return nil }
        return (owner, Date().timeIntervalSince(since))
    }

    private func claim(_ area: OpticsArea, _ owner: String) {
        ownerSince[area] = Date()
        switch area {
        case .focus: if focusOwner != owner { focusOwner = owner }
        case .exposure: if exposureOwner != owner { exposureOwner = owner }
        case .whiteBalance: if whiteBalanceOwner != owner { whiteBalanceOwner = owner }
        }
    }

    /// Cancels in-flight optics work: a focus pull, and the exposure supervisor (priority loop,
    /// frame-rate follower). Custom exposure itself stays on; the supervisor comes back when
    /// the session runs again (after a measurement, or on returning to the camera screen).
    func cancelOpticsTasks() {
        cancelFocusRamp()
        stopExposureSupervisor()
        if manualExposure { resumeExposureWhenRunning() }
    }

    private func resumeExposureWhenRunning() {
        guard !opticsTasks.resumeArmed else { return }
        opticsTasks.resumeArmed = true
        withObservationTracking {
            _ = status
            _ = isMeasuring
            _ = manualExposure
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.opticsTasks.resumeArmed = false
                guard self.manualExposure, self.opticsTasks.exposure == nil else { return }
                if self.status == .running, !self.isMeasuring { try? self.applyCustomExposure() } else { self.resumeExposureWhenRunning() }
            }
        }
    }

    // MARK: Points of interest

    /// Tap on the phone's preview: focus + expose on that spot (point in preview-layer coordinates).
    public func focus(at layerPoint: CGPoint, lock: Bool = false) {
        guard let layer = previewLayer else { return }
        let p = layer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        do { try movePointOfInterest(p, target: .both, lock: lock, by: OpticsOwner.phone, reticle: layerPoint) }
        catch { flashToast(error.localizedDescription) }
    }

    /// Moves the autofocus point, the exposure (metering) point, or both, in capture-device
    /// coordinates (see `OpticsGeometry`). Focus that is manual, or exposure that is fully
    /// manual, has no automatic point: asking for only that one is refused.
    public func setPointOfInterest(_ p: CGPoint, target: OpticsTarget = .both, lock: Bool = false,
                            by owner: String = OpticsOwner.phone) throws {
        try movePointOfInterest(p, target: target, lock: lock, by: owner,
                                reticle: previewLayer?.layerPointConverted(fromCaptureDevicePoint: p))
    }

    private func movePointOfInterest(_ p: CGPoint, target: OpticsTarget, lock: Bool, by owner: String, reticle: CGPoint?) throws {
        guard let dev = device else { throw OpticsError.noCamera }
        guard p.x.isFinite, p.y.isFinite else { throw OpticsError.invalid("point") }
        let point = CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
        var doFocus = false, doExposure = false
        if target != .exposure {
            if manualFocus {
                if target == .focus {
                    throw OpticsError.manual("Focus is manual, so there is no autofocus point to move. Switch focus to auto first, or set a lens position.")
                }
            } else if !dev.isFocusPointOfInterestSupported {
                if target == .focus { throw OpticsError.unsupported("Choosing a focus point") }
            } else {
                doFocus = true
            }
        }
        if target != .focus {
            if manualExposure, customExposureMode == .manual {
                if target == .exposure {
                    throw OpticsError.manual("Exposure is fully manual, so nothing is metered. Switch exposure to auto or a priority mode first.")
                }
            } else if !dev.isExposurePointOfInterestSupported {
                if target == .exposure { throw OpticsError.unsupported("Choosing an exposure point") }
            } else {
                doExposure = true
            }
        }
        guard doFocus || doExposure else {
            throw OpticsError.manual("Focus and exposure are both manual (or this lens can't choose a point), so there is no automatic point to move.")
        }
        if doFocus { cancelFocusRamp() }
        do { try dev.lockForConfiguration() } catch { throw OpticsError.configuration }
        if doFocus {
            dev.focusPointOfInterest = point
            dev.focusMode = dev.isFocusModeSupported(.continuousAutoFocus) && !lock ? .continuousAutoFocus : .autoFocus
        }
        if doExposure {
            dev.exposurePointOfInterest = point
            // In a priority mode the camera stays in custom exposure; the point steers its metering.
            if !manualExposure { dev.exposureMode = .autoExpose }
        }
        dev.unlockForConfiguration()
        if pointsDevice != deviceID {
            focusDevicePoint = nil
            exposureDevicePoint = nil
            pointsDevice = deviceID
        }
        if doFocus {
            focusDevicePoint = point
            claim(.focus, owner)
        }
        if doExposure {
            exposureDevicePoint = point
            claim(.exposure, owner)
        }
        focusPoint = reticle
        // Moving only one point leaves a lock on the other in place.
        if lock || target == .both { aeafLocked = lock }
        if lock {
            // Let it settle on the new point, then freeze what was moved.
            let pointed = dev
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                guard self.aeafLocked, let dev = self.device, dev === pointed else { return }   // not after a lens change
                try? dev.lockForConfiguration()
                if doFocus, !self.manualFocus, dev.isFocusModeSupported(.locked) { dev.focusMode = .locked }
                if doExposure, !self.manualExposure, dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
                dev.unlockForConfiguration()
                // AE lock in a priority mode: freeze both values where the priority mode had got to.
                if doExposure, self.manualExposure, self.customExposureMode.isPriority {
                    self.refreshPriorityReadings()
                    try? self.setExposure(.manual, by: owner)
                }
            }
            flashToast(target == .both ? "AE/AF lock" : target == .focus ? "AF lock" : "AE lock")
        } else if doExposure {
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                guard let dev = self.device, !self.manualExposure else { return }
                try? dev.lockForConfiguration()
                if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
                dev.unlockForConfiguration()
            }
        }
        if let reticle {
            Task {
                try? await Task.sleep(for: .seconds(lock ? 2.5 : 1.2))
                if self.focusPoint == reticle { self.focusPoint = nil }
            }
        }
    }

    public func unlockAEAF(by owner: String = OpticsOwner.phone) {
        guard let dev = device else { return }
        try? dev.lockForConfiguration()
        if !manualFocus, dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if !manualExposure, dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        dev.unlockForConfiguration()
        if aeafLocked {
            if !manualFocus { claim(.focus, owner) }
            if !manualExposure { claim(.exposure, owner) }
        }
        aeafLocked = false
    }

    /// Face-driven autofocus and auto exposure: iOS decides, always prefer faces, or ignore them.
    public func setFacePriority(_ choice: FacePriority, by owner: String = OpticsOwner.phone) throws {
        guard let dev = device else { throw OpticsError.noCamera }
        let af = dev.isFocusModeSupported(.autoFocus) || dev.isFocusModeSupported(.continuousAutoFocus)
        let ae = dev.isExposureModeSupported(.continuousAutoExposure)
        guard af || ae else { throw OpticsError.unsupported("Face priority") }
        do { try dev.lockForConfiguration() } catch { throw OpticsError.configuration }
        if af {
            dev.automaticallyAdjustsFaceDrivenAutoFocusEnabled = choice == .auto
            if choice != .auto { dev.isFaceDrivenAutoFocusEnabled = choice == .on }
            if !manualFocus { dev.focusMode = dev.focusMode }   // applies the change
        }
        if ae {
            dev.automaticallyAdjustsFaceDrivenAutoExposureEnabled = choice == .auto
            if choice != .auto { dev.isFaceDrivenAutoExposureEnabled = choice == .on }
            if !manualExposure { dev.exposureMode = dev.exposureMode }
        }
        dev.unlockForConfiguration()
        facePriority = choice
        facePriorityDevice = deviceID
        claim(.focus, owner)
    }

    // MARK: Exposure

    public func setExposureBias(_ v: Float, by owner: String = OpticsOwner.phone) {
        guard let dev = device, v.isFinite else { return }
        let b = min(max(v, biasRange.lowerBound), biasRange.upperBound)
        try? dev.lockForConfiguration()
        dev.setExposureTargetBias(b)
        dev.unlockForConfiguration()
        if b != exposureBias { claim(.exposure, owner) }
        exposureBias = b
    }

    /// The camera screen's AE/M switch.
    public func setManualExposure(_ on: Bool) {
        do { try setExposure(on ? .manual : .auto) } catch { flashToast(error.localizedDescription) }
    }

    /// Exposure for every caller. Nil `iso` or `shutter` keeps the current value. Every mode other
    /// than auto runs on one physical lens in custom exposure; a shutter given as an angle is
    /// solved again whenever the frame rate changes.
    public func setExposure(_ mode: CameraExposureMode, iso newISO: Float? = nil, shutter newShutter: CameraShutter? = nil,
                     by owner: String = OpticsOwner.phone) throws {
        guard let before = device else { throw OpticsError.noCamera }
        if let newISO, !(newISO.isFinite && newISO > 0) { throw OpticsError.invalid("ISO") }
        if let newShutter { _ = try newShutter.seconds(at: frameRate) }
        if mode == .auto {
            stopExposureSupervisor()
            if manualExposure {
                try? before.lockForConfiguration()
                if before.isExposureModeSupported(.continuousAutoExposure) { before.exposureMode = .continuousAutoExposure }
                before.unlockForConfiguration()
                manualExposure = false
                releaseSingleLensIfIdle()
            }
            customExposureMode = .manual
            priorityEngine = nil
            exposureLimit = nil
            claim(.exposure, owner)
            return
        }
        if !manualExposure {
            // Start from what auto exposure has settled on.
            let startISO = before.iso, startShutter = before.exposureDuration.seconds
            if before.isVirtualDevice, isRecording { throw OpticsError.recording("switching to manual exposure") }
            guard useSingleLens(), let dev = device, dev.isExposureModeSupported(.custom) else {
                releaseSingleLensIfIdle()
                throw OpticsError.unsupported("Manual exposure")
            }
            iso = min(max(startISO, isoRange.lowerBound), isoRange.upperBound)
            if startShutter.isFinite, startShutter > 0 { shutter = min(max(startShutter, shutterRange.lowerBound), shutterRange.upperBound) }
            shutterTarget = .seconds(shutter)
            manualExposure = true
        } else if customExposureMode.isPriority {
            // Leaving (or changing) a priority mode: carry on from what it had arrived at.
            refreshPriorityReadings()
            if customExposureMode == .isoPriority { shutterTarget = .seconds(shutter) }
        }
        if let newISO { iso = min(max(newISO, isoRange.lowerBound), isoRange.upperBound) }
        if let newShutter { shutterTarget = newShutter }
        if customExposureMode != mode { exposureLimit = nil }
        customExposureMode = mode
        claim(.exposure, owner)
        try applyCustomExposure()
    }

    /// The camera screen's ISO slider. In shutter priority, moving it takes ISO over: full manual.
    public func setISO(_ v: Float) {
        guard v.isFinite else { return }
        if manualExposure, customExposureMode == .shutterPriority { customExposureMode = .manual }
        iso = min(max(v, isoRange.lowerBound), isoRange.upperBound)
        if manualExposure { claim(.exposure, OpticsOwner.phone) }
        try? applyCustomExposure()
    }

    /// The camera screen's shutter slider. In ISO priority, moving it takes the shutter over: full manual.
    public func setShutter(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        if manualExposure, customExposureMode == .isoPriority { customExposureMode = .manual }
        shutter = min(max(seconds, shutterRange.lowerBound), shutterRange.upperBound)
        shutterTarget = .seconds(shutter)
        if manualExposure { claim(.exposure, OpticsOwner.phone) }
        try? applyCustomExposure()
    }

    /// The shutter as film people say it: 180° means exposing for half of each frame.
    public var shutterAngle: Double { CameraShutter.angle(seconds: shutter, fps: frameRate) }

    public func setShutterAngle(_ degrees: Double) {
        do { try setShutterAngle(degrees, by: OpticsOwner.phone) } catch { flashToast(error.localizedDescription) }
    }

    /// Sets the shutter as an angle that keeps following the frame rate. Shutter priority stays
    /// shutter priority; anything else becomes full manual.
    public func setShutterAngle(_ degrees: Double, by owner: String) throws {
        guard degrees.isFinite else { throw OpticsError.invalid("shutter angle") }
        let keep: CameraExposureMode = exposureMode == .shutterPriority ? .shutterPriority : .manual
        try setExposure(keep, shutter: .angle(min(max(degrees, 1), 360)), by: owner)
    }

    /// ISO and shutter limits of the lens in use, within the ranges the controls show.
    private func exposureLimits(_ dev: AVCaptureDevice) -> (iso: ClosedRange<Float>, time: ClosedRange<Double>) {
        let fm = dev.activeFormat
        let lensTime = fm.minExposureDuration.seconds...fm.maxExposureDuration.seconds
        let lo = max(lensTime.lowerBound, shutterRange.lowerBound), hi = min(lensTime.upperBound, shutterRange.upperBound)
        return (fm.minISO...fm.maxISO, lo <= hi ? lo...hi : lensTime)
    }

    /// Puts the custom exposure on the hardware: full manual, or a priority mode (iOS 27's own,
    /// else the app's loop). Starts the supervisor that follows frame-rate and lens changes.
    private func applyCustomExposure() throws {
        guard manualExposure else { return }
        guard let dev = device else { throw OpticsError.noCamera }
        guard dev.isExposureModeSupported(.custom) else { throw OpticsError.unsupported("Manual exposure") }
        let limits = exposureLimits(dev)
        let video = mode == .video
        let solved = try ManualExposure(iso: iso, shutter: shutterTarget, fps: frameRate, video: video,
                                        isoRange: limits.iso, timeRange: limits.time)
        iso = solved.iso
        if customExposureMode == .isoPriority {
            let longest = ManualExposure.longest(fps: frameRate, video: video, timeRange: limits.time)
            shutter = min(max(shutter, limits.time.lowerBound), max(longest, limits.time.lowerBound))
        } else {
            shutter = solved.seconds
        }
        var engine: ExposurePriorityEngine?
        if customExposureMode.isPriority { engine = applyNativePriority(dev) ? .native : .loop }
        if engine != .native { writeCustomExposure(dev, iso: iso, seconds: shutter) }
        if priorityEngine != engine { priorityEngine = engine }
        if engine != .loop, exposureLimit != nil { exposureLimit = nil }
        ensureExposureSupervisor()
    }

    private func writeCustomExposure(_ dev: AVCaptureDevice, iso: Float, seconds: Double) {
        // The ranges belong to the lens in use; values outside them raise an exception.
        let fm = dev.activeFormat
        let i = min(max(iso, fm.minISO), fm.maxISO)
        let s = min(max(seconds, fm.minExposureDuration.seconds), fm.maxExposureDuration.seconds)
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.setExposureModeCustom(duration: CMTime(seconds: s, preferredTimescale: 1_000_000), iso: i)
        dev.unlockForConfiguration()
    }

    /// iOS 27: lock one parameter and let auto exposure drive the other. False when this iOS or
    /// this format can't, so the loop takes over.
    private func applyNativePriority(_ dev: AVCaptureDevice) -> Bool {
        guard #available(iOS 27.0, *) else { nativePriorityRefusal = "iOS 27 or later is needed."; return false }
        // Support is queried generically ("current" for the locked value, as Apple's header shows),
        // then the numeric value is set. Fixed-aperture lenses accept either aperture constant.
        guard let query = NativePriorityQuery(customExposureMode) else { return false }
        let duration = query.lockedDuration ? CMTime(seconds: shutter, preferredTimescale: 1_000_000) : query.duration
        let gain = query.lockedISO ? iso : query.iso
        let queryDuration = query.duration, queryGain = query.iso
        let fm = dev.activeFormat
        let apertures: [(String, Float)] = [("auto", AVCaptureDevice.autoLensAperture), ("current", AVCaptureDevice.currentLensAperture)]
        guard let aperture = apertures.first(where: {
                  fm.supportsExposureModeCustom(lensAperture: $0.1, duration: queryDuration, iso: queryGain)
              })?.1 else {
            nativePriorityRefusal = "This format (\(fm.formatDescription.dimensions.width)×\(fm.formatDescription.dimensions.height), "
                + "\(dev.localizedName)) reports no support for \(customExposureMode.rawValue) with either aperture constant."
            return false
        }
        guard (try? dev.lockForConfiguration()) != nil else {
            nativePriorityRefusal = "Couldn't lock the camera for configuration."
            return false
        }
        dev.setExposureModeCustom(lensAperture: aperture, duration: duration, iso: gain, completionHandler: nil)
        dev.unlockForConfiguration()
        nativePriorityRefusal = nil
        return true
    }

    private func ensureExposureSupervisor() {
        guard manualExposure else { stopExposureSupervisor(); return }
        guard opticsTasks.exposure == nil else { return }
        opticsTasks.exposureGeneration += 1
        let generation = opticsTasks.exposureGeneration
        opticsTasks.exposure = Task { [weak self] in
            await self?.superviseExposure()
            guard let self, self.opticsTasks.exposureGeneration == generation else { return }
            self.opticsTasks.exposure = nil
        }
    }

    private func stopExposureSupervisor() {
        opticsTasks.exposure?.cancel()
        opticsTasks.exposure = nil
        opticsTasks.exposureGeneration += 1
    }

    /// Runs while custom exposure is on, a few times a second: solves the shutter again when the
    /// frame rate, format, lens or photo/video mode changes (so 180° stays 180°), runs the
    /// priority loop, and reads back what iOS 27's own priority mode chose.
    private func superviseExposure() async {
        func situation() -> [AnyHashable] {
            [frameRate, device.map { ObjectIdentifier($0.activeFormat) }, deviceID, mode == .video]
        }
        var seen = situation()
        while !Task.isCancelled, manualExposure {
            try? await Task.sleep(for: .seconds(1 / ExposureLoop.rate))
            guard !Task.isCancelled, manualExposure, status == .running, let dev = device else { continue }
            let now = situation()
            if now != seen {
                seen = now
                try? applyCustomExposure()
                continue
            }
            switch (customExposureMode, priorityEngine) {
            case (.shutterPriority, .loop?), (.isoPriority, .loop?): stepPriorityLoop(dev)
            case (_, .native?): refreshPriorityReadings()
            default: break
            }
        }
    }

    private func stepPriorityLoop(_ dev: AVCaptureDevice) {
        guard !dev.isAdjustingExposure else { return }
        let limits = exposureLimits(dev)
        let hold: ExposureLoop.Hold = customExposureMode == .shutterPriority ? .shutter : .iso
        let longest = ManualExposure.longest(fps: frameRate, video: mode == .video, timeRange: limits.time)
        let time = limits.time.lowerBound...max(limits.time.lowerBound, longest)
        guard let step = ExposureLoop.step(offset: dev.exposureTargetOffset, iso: iso, seconds: shutter, hold: hold,
                                           isoRange: limits.iso, timeRange: time) else {
            if exposureLimit != nil { exposureLimit = nil }
            return
        }
        // Rounded to half stops so the status doesn't flicker.
        let message = step.limit.map { limit -> String in
            switch limit {
            case .tooDark(let ev): return ExposureLoop.message(.tooDark((ev * 2).rounded() / 2), hold: hold)
            case .tooBright(let ev): return ExposureLoop.message(.tooBright((ev * 2).rounded() / 2), hold: hold)
            }
        }
        if message != exposureLimit { exposureLimit = message }
        guard step.iso != iso || step.seconds != shutter else { return }
        iso = step.iso
        shutter = step.seconds
        writeCustomExposure(dev, iso: iso, seconds: shutter)
    }

    /// In a native priority mode, show what iOS chose for the free parameter.
    private func refreshPriorityReadings() {
        guard let dev = device, customExposureMode.isPriority, priorityEngine == .native else { return }
        let seconds = dev.exposureDuration.seconds
        if customExposureMode == .shutterPriority, dev.iso.isFinite, dev.iso > 0, abs(dev.iso - iso) > 0.5 { iso = dev.iso }
        if customExposureMode == .isoPriority, seconds.isFinite, seconds > 0, abs(seconds - shutter) > shutter * 0.01 { shutter = seconds }
    }

    // MARK: Focus

    /// The camera screen's AF/MF switch.
    public func setManualFocus(_ on: Bool) {
        do { try setFocus(manual: on) } catch { flashToast(error.localizedDescription) }
    }

    /// Autofocus, or manual focus at `position` (0 = nearest … 1 = infinity; nil keeps the current one).
    public func setFocus(manual on: Bool, position: Float? = nil, by owner: String = OpticsOwner.phone) throws {
        if let position, !position.isFinite { throw OpticsError.invalid("lens position") }
        cancelFocusRamp()
        guard let before = device else { throw OpticsError.noCamera }
        if on {
            if !manualFocus {
                let start = before.lensPosition   // start from where autofocus is now
                if before.isVirtualDevice, isRecording { throw OpticsError.recording("switching to manual focus") }
                guard useSingleLens(), let dev = device, dev.isLockingFocusWithCustomLensPositionSupported else {
                    releaseSingleLensIfIdle()
                    throw OpticsError.unsupported("Manual focus")
                }
                lensPosition = min(max(start, 0), 1)
                manualFocus = true
            }
            if let position { lensPosition = min(max(position, 0), 1) }
            writeLensPosition(lensPosition)
        } else {
            try? before.lockForConfiguration()
            if before.isFocusModeSupported(.continuousAutoFocus) { before.focusMode = .continuousAutoFocus }
            before.unlockForConfiguration()
            manualFocus = false
            releaseSingleLensIfIdle()
        }
        claim(.focus, owner)
    }

    /// The camera screen's focus slider.
    public func setLensPosition(_ v: Float) {
        guard manualFocus, v.isFinite else { return }
        cancelFocusRamp()
        lensPosition = min(max(v, 0), 1)
        writeLensPosition(lensPosition)
        claim(.focus, OpticsOwner.phone)
    }

    private func writeLensPosition(_ p: Float) {
        guard let dev = device, dev.isLockingFocusWithCustomLensPositionSupported, (try? dev.lockForConfiguration()) != nil else { return }
        dev.setFocusModeLocked(lensPosition: p)
        dev.unlockForConfiguration()
    }

    /// A focus pull: switches to manual focus and moves the lens smoothly to `target` over
    /// `seconds`. Returns when the move ends; throws `superseded` if anything else touches
    /// focus first (or the camera stops).
    public func rampFocus(to target: Float, seconds: Double, curve: FocusRamp.Curve = .smooth,
                   by owner: String = OpticsOwner.phone) async throws {
        guard target.isFinite else { throw OpticsError.invalid("lens position") }
        _ = try FocusRamp(from: 0, to: target, seconds: seconds, curve: curve)   // validates before touching the lens
        try setFocus(manual: true, by: owner)
        let ramp = try FocusRamp(from: lensPosition, to: target, seconds: seconds, curve: curve)
        guard ramp.seconds > 0, ramp.from != ramp.to else {
            lensPosition = ramp.to
            writeLensPosition(ramp.to)
            return
        }
        opticsTasks.rampGeneration += 1
        let generation = opticsTasks.rampGeneration
        focusRamp = ramp
        let task = Task { @MainActor [weak self] in
            let clock = ContinuousClock()
            let start = clock.now
            while true {
                try Task.checkCancellation()
                guard let self, self.manualFocus else { throw OpticsError.superseded }
                let t = (clock.now - start) / .seconds(1)
                let p = ramp.position(at: t)
                self.lensPosition = p
                self.writeLensPosition(p)
                if t >= ramp.seconds { return }
                try await Task.sleep(for: .seconds(1 / FocusRamp.rate))
            }
        }
        opticsTasks.ramp = task
        defer {
            if opticsTasks.rampGeneration == generation {
                opticsTasks.ramp = nil
                focusRamp = nil
            }
        }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            throw OpticsError.superseded
        }
    }

    private func cancelFocusRamp() {
        guard opticsTasks.ramp != nil || focusRamp != nil else { return }
        opticsTasks.ramp?.cancel()
        opticsTasks.ramp = nil
        opticsTasks.rampGeneration += 1
        focusRamp = nil
    }

    // MARK: White balance

    /// Auto white balance, or locked where auto had settled.
    public func setWhiteBalanceLocked(_ on: Bool, by owner: String = OpticsOwner.phone) {
        guard lockWhiteBalance(on) else { return }
        whiteBalancePresetName = nil
        claim(.whiteBalance, owner)
    }

    @discardableResult
    private func lockWhiteBalance(_ on: Bool) -> Bool {
        guard let dev = device else { return false }
        let mode: AVCaptureDevice.WhiteBalanceMode = on ? .locked : .continuousAutoWhiteBalance
        guard dev.isWhiteBalanceModeSupported(mode) else { return false }
        if on, let now = Self.whiteBalance(of: dev) {
            // Start the sliders from what auto had settled on.
            whiteBalanceKelvin = min(max(now.kelvin, Self.kelvinRange.lowerBound), Self.kelvinRange.upperBound)
            whiteBalanceTint = min(max(now.tint, Self.tintRange.lowerBound), Self.tintRange.upperBound)
        }
        try? dev.lockForConfiguration()
        dev.whiteBalanceMode = mode
        dev.unlockForConfiguration()
        whiteBalanceLocked = on
        if !on {
            whiteBalanceManual = false
            releaseSingleLensIfIdle()
        }
        return true
    }

    /// Manual white balance from the camera screen: a colour temperature in Kelvin and a tint (− green … + magenta).
    public func setWhiteBalance(kelvin: Float, tint: Float) {
        do { try setWhiteBalance(kelvin: kelvin, tint: tint, by: OpticsOwner.phone) } catch { flashToast(error.localizedDescription) }
    }

    public func setWhiteBalance(kelvin: Float, tint: Float, by owner: String) throws {
        try applyWhiteBalance(kelvin: kelvin, tint: tint)
        whiteBalancePresetName = nil
        claim(.whiteBalance, owner)
    }

    /// A light-source preset. iOS 26 and later supply their own values for all but flash.
    public func setWhiteBalance(preset: WhiteBalancePreset, by owner: String = OpticsOwner.phone) throws {
        let v = Self.whiteBalanceValues(preset)
        try applyWhiteBalance(kelvin: v.kelvin, tint: v.tint)
        whiteBalancePresetName = preset.rawValue
        claim(.whiteBalance, owner)
    }

    public static func whiteBalanceValues(_ preset: WhiteBalancePreset) -> (kelvin: Float, tint: Float, apple: Bool) {
        if #available(iOS 26.0, *) {
            let apple: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
            switch preset {
            case .daylight: apple = .daylight
            case .cloudy: apple = .cloudy
            case .shade: apple = .shadow
            case .tungsten: apple = .tungsten
            case .fluorescent: apple = .fluorescent
            case .flash: apple = nil
            }
            if let apple, apple.temperature.isFinite, apple.temperature > 0, apple.tint.isFinite {
                return (apple.temperature, apple.tint, true)
            }
        }
        let f = preset.fallback
        return (f.kelvin, f.tint, false)
    }

    private func applyWhiteBalance(kelvin: Float, tint: Float) throws {
        guard kelvin.isFinite, tint.isFinite else { throw OpticsError.invalid("white balance") }
        guard let before = device else { throw OpticsError.noCamera }
        if before.isVirtualDevice, isRecording { throw OpticsError.recording("setting a Kelvin white balance") }
        guard useSingleLens(), let dev = device, dev.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            releaseSingleLensIfIdle()
            throw OpticsError.unsupported("Kelvin white balance")
        }
        let k = min(max(kelvin, Self.kelvinRange.lowerBound), Self.kelvinRange.upperBound)
        let t = min(max(tint, Self.tintRange.lowerBound), Self.tintRange.upperBound)
        lockWhiteBalance(dev, gains: dev.deviceWhiteBalanceGains(for: .init(temperature: k, tint: t)))
        whiteBalanceKelvin = k
        whiteBalanceTint = t
        whiteBalanceLocked = true
        whiteBalanceManual = true
    }

    private func lockWhiteBalance(_ dev: AVCaptureDevice, gains: AVCaptureDevice.WhiteBalanceGains) {
        var g = gains
        // Gains outside 1…max make the device throw.
        let top = dev.maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1), top)
        g.greenGain = min(max(g.greenGain, 1), top)
        g.blueGain = min(max(g.blueGain, 1), top)
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.setWhiteBalanceModeLocked(with: g)
        dev.unlockForConfiguration()
    }

    /// Grey-card white balance: measures a patch in the middle of the live picture and locks the
    /// gains that make it neutral, refining a few times. Returns the resulting Kelvin and tint.
    @discardableResult
    public func setWhiteBalanceFromGreyCard(patch: Double = 0.2, by owner: String = OpticsOwner.phone) async throws -> (kelvin: Float, tint: Float) {
        guard liveViewEnabled else { throw OpticsError.liveViewOff }
        return try await sampleGreyCard(patch: patch, by: owner, source: frameTap)
    }

    /// Only the local UI may sample a private frame. Caller display names are not
    /// permissions, and the monitor tray can be opened or closed during sampling.
    public func sampleLocalGreyCard() async throws {
        guard !samplingCard else { return }
        samplingCard = true
        if !liveViewEnabled && !frameOutputAttached { updateFrameOutput() }
        defer {
            samplingCard = false
            releaseSingleLensIfIdle()
            if !liveViewEnabled && !monitoring { updateFrameOutput() }
        }
        _ = try await sampleGreyCard(patch: 0.2, by: OpticsOwner.phone, source: monitorFrames)
    }

    private func sampleGreyCard(patch: Double, by owner: String, source: FrameTap) async throws -> (kelvin: Float, tint: Float) {
        guard patch.isFinite, (0.02...0.8).contains(patch) else { throw OpticsError.invalid("grey-card patch size (0.02 to 0.8)") }
        guard let before = device else { throw OpticsError.noCamera }
        if before.isVirtualDevice, isRecording { throw OpticsError.recording("setting a grey-card white balance") }
        guard useSingleLens(), let dev = device, dev.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            releaseSingleLensIfIdle()
            throw OpticsError.unsupported("Grey-card white balance")
        }
        if dev !== before || !source.isLive {
            // Just moved onto one physical lens: let its auto white balance and frames arrive first.
            try await Task.sleep(for: .milliseconds(600))
            guard device === dev else { throw OpticsError.superseded }
        }
        let now = dev.deviceWhiteBalanceGains
        guard now.redGain >= 1, now.greenGain >= 1, now.blueGain >= 1 else { throw OpticsError.noFrame }
        var gains = WhiteBalanceGains(red: now.redGain, green: now.greenGain, blue: now.blueGain)
        for pass in 0..<4 {
            if pass > 0 { try await Task.sleep(for: .milliseconds(350)) }   // frames with the new gains
            guard device === dev else { throw OpticsError.superseded }
            guard let average = await source.averageLinearRGB(center: CGPoint(x: 0.5, y: 0.5), size: patch) else {
                throw OpticsError.noFrame
            }
            let fix = try GreyCard.correct(average: average, gains: gains, maxGain: dev.maxWhiteBalanceGain)
            gains = fix.gains
            lockWhiteBalance(dev, gains: .init(redGain: gains.red, greenGain: gains.green, blueGain: gains.blue))
            whiteBalanceLocked = true
            whiteBalanceManual = true
            if fix.error < GreyCard.tolerance { break }
        }
        if let read = Self.whiteBalance(of: dev) {
            whiteBalanceKelvin = min(max(read.kelvin, Self.kelvinRange.lowerBound), Self.kelvinRange.upperBound)
            whiteBalanceTint = min(max(read.tint, Self.tintRange.lowerBound), Self.tintRange.upperBound)
        }
        whiteBalancePresetName = "grey_card"
        claim(.whiteBalance, owner)
        return (whiteBalanceKelvin, whiteBalanceTint)
    }

    public func setTorch(_ on: Bool) {
        guard let dev = device, dev.hasTorch else { return }
        try? dev.lockForConfiguration()
        dev.torchMode = on ? .on : .off
        dev.unlockForConfiguration()
        torchOn = on
    }

    // MARK: - Capture
    //
    // Every caller (the big button, the gimbal, the Watch, hub clients) ends up in the same
    // `firePhoto` / `fireRecording` / `fireStop`, checked by the same `CameraRules`. The
    // async forms wait for what AVFoundation and Photos actually report.

    /// What the shared rules see right now.
    public var activity: CameraActivity {
        CameraActivity(running: status == .running, recording: isRecording,
                       photosInFlight: inFlight.count, measuring: measurement.isActive, logVideo: logActive)
    }

    /// Nil if `op` may run now, otherwise why not. The same answer for every caller.
    public func check(_ op: CameraOperation) -> CameraOperationError? { CameraRules.check(op, activity) }

    /// What the big button (and the gimbal's shutter button, and the Watch) does.
    public func shutterPressed() {
        switch CameraRules.shutterAction(videoMode: mode == .video, recording: isRecording) {
        case .photo: firePhoto(nil)
        case .startRecording: fireRecording(nil)
        case .stopRecording: fireStop(nil)
        }
    }

    /// The shutter, for callers that want the real outcome: the photo and its save, the
    /// recording having started, or the finished recording and its save.
    public func pressShutter() async throws -> ShutterOutcome {
        switch CameraRules.shutterAction(videoMode: mode == .video, recording: isRecording) {
        case .photo: return .photo(try await capturePhoto())
        case .startRecording:
            try await beginRecording()
            return .recordingStarted
        case .stopRecording: return .recordingFinished(try await finishRecording())
        }
    }

    /// `onDone` gets the message shown on screen and the photo file (HEIC or JPEG, as saved),
    /// or nil if no photo was taken.
    public func takePhoto(onDone: ((String, Data?) -> Void)? = nil) {
        firePhoto { result in
            switch result {
            case .success(let photo): onDone?(photo.message, photo.data)
            case .failure(let error): onDone?(error.localizedDescription, nil)
            }
        }
    }

    /// Takes a photo now, whichever mode is selected, and waits for the file and its save.
    public func capturePhoto() async throws -> PhotoCaptureResult {
        try await awaitCameraResult(timeout: .seconds(15), op: .photo) { firePhoto($0) }
    }

    @ObservationIgnored private var photoWaiters: [Int64: (Result<PhotoCaptureResult, CameraOperationError>) -> Void] = [:]

    private func firePhoto(_ done: ((Result<PhotoCaptureResult, CameraOperationError>) -> Void)?) {
        if let refusal = check(.photo) {
            flashToast(refusal.localizedDescription)
            done?(.failure(refusal))
            return
        }
        let settings: AVCapturePhotoSettings
        switch photoSettings() {
        case .success(let s): settings = s
        case .failure(let why):
            flashToast(why.reason)
            done?(.failure(.refused(why.reason)))
            return
        }
        if photoOutput.supportedFlashModes.contains(flash) { settings.flashMode = flash }
        if let conn = photoOutput.connection(with: .video) {
            Self.trueToLife(conn)
            if let angle = rotation?.videoRotationAngleForHorizonLevelCapture, conn.isVideoRotationAngleSupported(angle) {
                conn.videoRotationAngle = angle
            }
        }
        let id = settings.uniqueID
        let delegate = PhotoCaptureDelegate { [weak self] result in
            Task { @MainActor in self?.photoFinished(id, result) }
        }
        inFlight[id] = delegate
        photoWaiters[id] = done
        photoOutput.capturePhoto(with: settings, delegate: delegate)
        shutterBlink = true
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            self.shutterBlink = false
        }
        // Should AVFoundation never report back, don't keep the camera "busy" for good.
        Task {
            try? await Task.sleep(for: .seconds(30))
            self.photoFinished(id, .failure(.timedOut(.photo)))
        }
    }

    private func photoFinished(_ id: Int64, _ result: Result<PhotoCaptureResult, CameraOperationError>) {
        guard inFlight.removeValue(forKey: id) != nil else { return }
        let done = photoWaiters.removeValue(forKey: id)
        let message: String
        switch result {
        case .success(let photo): message = photo.message
        case .failure(let error): message = error.localizedDescription
        }
        let date = Date()
        lastCapture = (message, date, nil)
        captureThumbnail = nil
        if case .success(let photo) = result {
            Task {
                let image = await Task.detached(priority: .utility) {
                    guard let source = CGImageSourceCreateWithData(photo.data as CFData, nil) else { return nil as CGImage? }
                    let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                   kCGImageSourceCreateThumbnailWithTransform: true,
                                   kCGImageSourceThumbnailMaxPixelSize: 1024] as CFDictionary
                    return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
                }.value
                if lastCapture?.at == date, let image { captureThumbnail = UIImage(cgImage: image) }
            }
        }
        flashToast(message)
        done?(result)
    }

    public func startRecording() { fireRecording(nil) }

    /// Starts recording and returns once AVFoundation confirms it started.
    public func beginRecording() async throws {
        try await awaitCameraResult(timeout: .seconds(10), op: .startRecording) { fireRecording($0) }
    }

    private func fireRecording(_ done: ((Result<Void, CameraOperationError>) -> Void)?) {
        if let refusal = check(.startRecording) {
            if refusal != .recording(.startRecording) { flashToast(refusal.localizedDescription) }
            done?(.failure(refusal))
            return
        }
        if let why = recordingStorageRefusal() {
            flashToast(why)
            done?(.failure(.refused(why)))
            return
        }
        if let conn = movieOutput.connection(with: .video) {
            Self.trueToLife(conn)
            if let angle = rotation?.videoRotationAngleForHorizonLevelCapture, conn.isVideoRotationAngleSupported(angle) {
                conn.videoRotationAngle = angle
            }
            configureMovieConnection(conn)
        }
        let name = "\(CameraHost.filePrefix)-\(UUID()).mov"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let delegate = MovieRecordingDelegate(
            started: { [weak self] in Task { @MainActor in self?.recordingDidStart() } },
            done: { [weak self] result in Task { @MainActor in self?.recordingDidFinish(result) } })
        recorder = delegate
        recordingConfirmed = false
        stopWhenStarted = false
        recordingStartWaiter = done
        movieOutput.metadata = takeWillStart(url: url)   // slate, audio route freeze
        movieOutput.startRecording(to: url, recordingDelegate: delegate)
        isRecording = true
        recordingStarted = Date()
    }

    private func recordingDidStart() {
        guard isRecording, !recordingConfirmed else { return }
        recordingConfirmed = true
        takeDidStart()
        let waiter = recordingStartWaiter
        recordingStartWaiter = nil
        waiter?(.success(()))
        if stopWhenStarted {
            stopWhenStarted = false
            movieOutput.stopRecording()
        }
    }

    private func recordingDidFinish(_ result: Result<RecordingResult, CameraOperationError>) {
        let message: String
        switch result {
        case .success(let video): message = video.message
        case .failure(let error): message = error.localizedDescription
        }
        lastCapture = (message, Date(), try? result.get().seconds)
        captureThumbnail = (try? result.get().poster).flatMap { UIImage(data: $0) }
        takeDidFinish(result)   // sidecar, audio route unfrozen
        isRecording = false
        recordingStarted = nil
        recorder = nil
        recordingConfirmed = false
        stopWhenStarted = false
        let startWaiter = recordingStartWaiter
        let finishWaiters = recordingFinishWaiters
        recordingStartWaiter = nil
        recordingFinishWaiters = []
        releaseSingleLensIfIdle()
        if !liveViewEnabled { updateFrameOutput() }
        flashToast(message)
        startWaiter?(result.map { _ in () })
        for waiter in finishWaiters { waiter(result) }
    }

    public func stopRecording() { fireStop(nil) }

    /// Stops the recording and returns once the video is saved (or why it couldn't be).
    public func finishRecording() async throws -> RecordingResult {
        try await awaitCameraResult(timeout: .seconds(60), op: .stopRecording) { fireStop($0) }
    }

    private func fireStop(_ done: ((Result<RecordingResult, CameraOperationError>) -> Void)?) {
        if let refusal = check(.stopRecording) {
            done?(.failure(refusal))
            return
        }
        if let done { recordingFinishWaiters.append(done) }
        // Stopping before AVFoundation confirmed the start would be ignored: stop right after it.
        if recordingConfirmed || movieOutput.isRecording { movieOutput.stopRecording() } else { stopWhenStarted = true }
    }

    // MARK: - Lending the camera to a measurement

    /// Reserves the camera for a measurement, synchronously: until `releaseMeasurement()` no
    /// photo or recording can start. Throws while a recording or a photo is under way, or while
    /// another measurement holds the camera.
    public func reserveForMeasurement() throws {
        try measurement.reserve(activity)
        cancelOpticsTasks()
        isMeasuring = true
    }

    /// Stops the capture session so the measurement can use the camera hardware, and returns
    /// once it has stopped. The app's wish for a running camera is kept for the release.
    public func pauseForMeasurement() async throws {
        let ticket = measurement.ticket
        guard try measurement.pause() else { return }
        startGeneration += 1   // a start still asking for permission waits for the release
        haltSession()
        let q = queue
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in q.async { c.resume() } }
        // Released (and perhaps reserved again) while stopping: this pause no longer applies.
        guard measurement.ticket == ticket, measurement.isActive else { throw CameraOperationError.measurementNotReserved }
    }

    /// Gives the camera back. The session restarts only if the measurement paused it and the
    /// app still wants the camera, so leaving the camera screen or the app meanwhile wins.
    public func releaseMeasurement() {
        guard measurement.isActive else { return }
        isMeasuring = false
        if measurement.release(cameraWanted: wantsRunning) { launchSession() }
    }

    // MARK: - Rotation

    private func attachRotation() {
        guard let dev = device, let layer = previewLayer else { return }
        let rc = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: layer)
        rotation = rc
        // Gravity and the scene's rotation animation can finish at different times.
        // Read both latest values whenever either changes, including when swapping cameras.
        rotationObservations = [\AVCaptureDevice.RotationCoordinator.videoRotationAngleForHorizonLevelPreview,
                                \.videoRotationAngleForHorizonLevelCapture].map { key in
            rc.observe(key, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshRotation() }
            }
        }
        refreshRotation()
    }

    public func refreshRotation() {
        guard let rotation else { return }
        apply(previewAngle: rotation.videoRotationAngleForHorizonLevelPreview,
              captureAngle: rotation.videoRotationAngleForHorizonLevelCapture)
    }

    private func apply(previewAngle: CGFloat, captureAngle: CGFloat) {
        if let conn = previewLayer?.connection, conn.isVideoRotationAngleSupported(previewAngle) {
            conn.videoRotationAngle = previewAngle
        }
        // Shared frames are turned upright too, the same way a capture is.
        if let conn = frameOutput.connection(with: .video) {
            Self.trueToLife(conn)
            if conn.isVideoRotationAngleSupported(captureAngle) { conn.videoRotationAngle = captureAngle }
        }
        // A quarter turn between gravity and the interface reverses the scene's aspect.
        // Cameras can have different native sensor orientations.
        let turn = OpticsGeometry.quarterTurns(interfaceAngle + Double(captureAngle - previewAngle))
        isLandscape = !turn.isMultiple(of: 2)
    }

    /// Only the on-screen preview is a selfie mirror. Photos, videos, snapshots and the browser's
    /// live view show the scene as others see it, like the iPhone Camera app's default.
    /// (Left to itself, AVFoundation mirrors front-camera frames on some outputs.)
    private static func trueToLife(_ conn: AVCaptureConnection) {
        guard conn.isVideoMirroringSupported else { return }
        conn.automaticallyAdjustsVideoMirroring = false
        conn.isVideoMirrored = false
    }

    // MARK: - Toasts

    public func flashToast(_ text: String) {
        toast = text
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if self.toast == text { self.toast = nil }
        }
    }

    enum CameraError: Error { case cannotAdd }
}
#endif
