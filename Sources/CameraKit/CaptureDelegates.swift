import AVFoundation
import Photos
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Saves to the Photos library with add-only access (the app never reads your library).
enum PhotoLibrary {
    static func authorized() async -> Bool {
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: return true
        case .notDetermined:
            let s = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            return s == .authorized || s == .limited
        default: return false
        }
    }

    static func savePhoto(_ data: Data) async -> MediaSaveOutcome {
        guard await authorized() else { return .photosAccessOff }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
            }
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    static func saveVideo(at url: URL) async -> MediaSaveOutcome {
        guard await authorized() else { return .photosAccessOff }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let opts = PHAssetResourceCreationOptions()
                opts.shouldMoveFile = true
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: opts)
            }
            return .saved
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

/// Reports exactly once per photo: the captured file and its save outcome, or why there is no photo.
final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    typealias Save = @Sendable (Data) async -> MediaSaveOutcome

    private let done: @Sendable (Result<PhotoCaptureResult, CameraOperationError>) -> Void
    private let save: Save
    private let lock = NSLock()
    private var claimed = false

    init(save: @escaping Save = { await PhotoLibrary.savePhoto($0) },
         done: @escaping @Sendable (Result<PhotoCaptureResult, CameraOperationError>) -> Void) {
        self.save = save
        self.done = done
    }

    /// The first callback to arrive answers; the rest are ignored.
    private func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard claim() else { return }
        let data = error == nil ? photo.fileDataRepresentation() : nil
        let save = save, done = done
        Task { done(await Self.finish(data: data, error: error, save: save)) }
    }

    /// Always called last. If no photo was processed (the session stopped, say), say so.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        guard claim() else { return }
        done(.failure(.captureFailed(error?.localizedDescription ?? "no photo was delivered")))
    }

    /// A captured file is saved; a failed capture is never confused with a failed save.
    static func finish(data: Data?, error: Error?, save: Save) async -> Result<PhotoCaptureResult, CameraOperationError> {
        guard error == nil, let data else {
            return .failure(.captureFailed(error?.localizedDescription ?? "no data"))
        }
        return .success(PhotoCaptureResult(data: data, save: await save(data)))
    }
}

/// Reports when the recording really started, and once when it ended with its save outcome.
final class MovieRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    typealias Save = @Sendable (URL) async -> MediaSaveOutcome

    private let started: @Sendable () -> Void
    private let done: @Sendable (Result<RecordingResult, CameraOperationError>) -> Void
    private let save: Save

    init(save: @escaping Save = { await PhotoLibrary.saveVideo(at: $0) },
         started: @escaping @Sendable () -> Void,
         done: @escaping @Sendable (Result<RecordingResult, CameraOperationError>) -> Void) {
        self.save = save
        self.started = started
        self.done = done
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        started()
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let save = save, done = done
        Task { done(await Self.finish(url: outputFileURL, error: error, save: save)) }
    }

    /// A stop caused by e.g. disk-full still leaves a playable file; AVFoundation flags that.
    static func isPlayable(_ error: Error?) -> Bool {
        guard let error else { return true }
        return (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false
    }

    static func finish(url: URL, error: Error?, save: Save) async
        -> Result<RecordingResult, CameraOperationError> {
        guard isPlayable(error) else {
            try? FileManager.default.removeItem(at: url)
            return .failure(.recordingFailed(error?.localizedDescription ?? ""))
        }
        // Read the finished file before Photos can move it. A permission prompt or
        // slow save must never count towards the length reported to the caller.
        let asset = AVURLAsset(url: url)
        let duration = try? await asset.load(.duration)
        let seconds = duration?.isNumeric == true ? duration?.seconds : nil
        let channels = await audioChannels(asset)
        // Photos moves the file. Keep just a bounded still for this session's take review.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        let poster = try? await generator.image(at: .zero).image
        #if os(macOS)
        let jpeg = poster.flatMap {
            NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        }
        #else
        let jpeg = poster.flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.85) }
        #endif
        return .success(RecordingResult(seconds: seconds, save: await save(url), endedEarly: error?.localizedDescription,
                                        audioChannels: channels, poster: jpeg))
    }

    /// The channel count of the file's first audio track, from its format description.
    static func audioChannels(_ asset: AVURLAsset) async -> Int? {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let desc = try? await track.load(.formatDescriptions).first,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return nil }
        return Int(asbd.mChannelsPerFrame)
    }
}
