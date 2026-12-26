# CameraKit

A Swift package for camera capture and monitoring on iOS 18+ and macOS 14+.
It uses Apple frameworks and has no external package dependencies. The host app
owns the interface, app lifecycle and any network connections.

## Try the iOS Playground

Open [CameraPlayground](Playground/CameraPlayground.xcodeproj) in Xcode and run
the CameraPlayground scheme. The project is checked in. To regenerate it, run
`cd Playground && xcodegen` with XcodeGen installed.

- **Test card** feeds a generated checkerboard through the same frame processing as live video.
- **Open file** accepts images and movies from Files. Movies loop in 0.2-second steps for visual inspection. This is sampled playback, not a real-time performance test.
- **Camera** uses the iPhone camera. Choose a signing team and a unique bundle identifier for device builds. Flip the camera, shoot a photo or start and stop recording. Captures request permission to save to Photos.

Choose the original frame, zebras, focus peaking, false color, waveform or histogram.
The simulator supports the first two inputs. Test lens switching, microphone routing,
autofocus and actual capture on hardware.

## Use the package

Add this repository as a Swift package dependency and link the CameraKit product.
Include NSCameraUsageDescription, NSMicrophoneUsageDescription and
NSPhotoLibraryAddUsageDescription in the host's Info.plist.

```swift
import CameraKit

@MainActor
final class CaptureSession {
    let camera = CameraController()

    func appear() { camera.start() }
    func disappear() { camera.stop() }

    func shoot() async throws -> PhotoCaptureResult {
        guard camera.status == .running else { throw CameraOperationError.notRunning }
        return try await camera.capturePhoto()
    }
}
```

Keep the controller alive while active. Startup requests permission asynchronously.
Observe status before enabling capture. Check the result's save outcome separately
from the captured data. Use beginRecording() and finishRecording() for video.

For local scopes, enable setMonitoring(true) and read monitorFrames. For an external
consumer, attach a CameraFrameSink only to frameTap. This tap obeys the saved live
view preference. A sink receives frames on the capture queue and must return promptly.
Detach it with setFrameSink(nil). For offline work, inject CVPixelBuffers into a
standalone FrameTap as shown in [MediaInput.swift](Playground/App/MediaInput.swift).

## Capture on macOS

Use the same CameraKit product and controller in a native Mac app. The included
Playground remains an iOS app. For a sandboxed or hardened host, enable Camera
and, if recording sound, Audio Input in Signing & Capabilities. Set the Boolean
`NSCameraUseContinuityCameraDeviceType` to true in the host's Info.plist to
identify Continuity Camera separately from built-in cameras.

```swift
import CameraKit

@MainActor
func startLocalMonitor(_ camera: CameraController, deviceID: String? = nil) {
    camera.setLiveViewEnabled(false)
    camera.setMonitoring(true)
    camera.start(deviceID: deviceID, includeAudio: false)
}
```

List `CameraController.availableCameras` to show each device's `localizedName`
and pass its `uniqueID` to select it. This includes built-in, external and
Continuity cameras. With no ID, CameraKit uses the system preference when
available. A missing explicit ID reports `.unavailable`. Call `stop()` before
switching inputs. After a disconnect, refresh the list and start again.

Once running, use `session` for an AVFoundation preview and `monitorFrames`
for local analysis. Check `canCapturePhoto`, `canRecordVideo`, `hasAudio` and
`liveViewProblem` for the current device. The default `start()` requests the
default microphone and continues silently if access is denied. Await
`finishRecording()` before stopping the session to receive the save result.
Manual iPhone lens, exposure and audio routing controls remain iOS-only.

## Run the tests

Run `swift test` on macOS for the shared tests and Mac controller tests with
simulated hardware. For iOS, choose an installed iPhone simulator in Xcode
or run the following command with its name.

```sh
xcodebuild -scheme CameraKit -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test
```

Tests cover capture rules, format selection, optics, audio, metadata, frame privacy
and monitoring with generated images and pixel buffers. On a Mac with a camera,
also check preview, photo and movie saves, microphone denial, and disconnect
and reconnect using a host app with the permissions above.

## Sharing a change

Keep private photos, recordings and take metadata in `Playground/LocalMedia/`.
Open samples through Files in the Playground. Keep signing changes local and
review the staged diff before committing.

Use the noreply address from GitHub’s email settings for this checkout.
Run `git config --local user.email "<your GitHub noreply address>"`, then
run `tools/check-privacy.sh`. It checks the next commit’s identities, tracked
files covered by the root ignore rules and Apple team IDs in project settings.
It cannot inspect media contents or remove metadata from earlier commits.

For a source-only review, inspect the committed files and export their tree
without the Git history or the commit ID.

```sh
git archive --format=zip --prefix=CameraKit/ -o ../CameraKit-source.zip 'HEAD^{tree}'
```
