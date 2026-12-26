import CameraKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct CameraPlayground: App {
    var body: some Scene { WindowGroup { MonitorView() } }
}

private struct MonitorView: View {
    private enum Source: Equatable { case card, file(URL), camera }
    @Environment(\.scenePhase) private var phase
    @State private var camera = CameraController()
    @State private var source = Source.card
    @State private var mode: CameraMonitorMode?
    @State private var threshold = 0.95
    @State private var sensitivity = 0.5
    @State private var image: UIImage?
    @State private var picking = false
    @State private var message = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                HStack {
                    Button("Test card") { source = .card }
                    Button("Open file") { picking = true }
                    Button("Camera") { source = .camera }
                }
                .buttonStyle(.bordered)
                .disabled(camera.isRecording || busy)

                ZStack {
                    Color.black
                    if let image { Image(uiImage: image).resizable().scaledToFit() }
                    else if message.isEmpty { ProgressView().tint(.white) }
                }
                .clipShape(.rect(cornerRadius: 12))

                Picker("Monitor", selection: $mode) {
                    Text("Original").tag(CameraMonitorMode?.none)
                    ForEach(CameraMonitorMode.allCases, id: \.rawValue) { option in
                        Text(option.rawValue.capitalized).tag(Optional(option))
                    }
                }
                if mode == .zebras { Slider(value: $threshold) { Text("Threshold") } }
                if mode == .peaking { Slider(value: $sensitivity) { Text("Sensitivity") } }

                if source == .camera {
                    HStack {
                        Button("Flip") { camera.flipCamera() }.disabled(camera.isRecording)
                        Button("Photo") { capture(video: false) }
                        Button(camera.isRecording ? "Stop" : "Record") { capture(video: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(camera.status != .running || busy)
                    if case .unavailable(let reason) = camera.status { Text(reason) }
                }
                Text(message).font(.footnote)
            }
            .padding()
            .navigationTitle("CameraKit")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $picking, allowedContentTypes: [.image, .movie]) { result in
                do { source = .file(try result.get()) }
                catch { message = error.localizedDescription }
            }
            .task(id: phase == .active ? source : nil) {
                guard phase == .active else { return }
                await run(source)
            }
        }
    }

    private func run(_ input: Source) async {
        image = nil
        message = ""
        let tap: FrameTap
        var playback: Task<Void, Never>?
        if input == .camera {
            camera.setMonitoring(true)
            camera.start()
            tap = camera.monitorFrames
        } else {
            tap = FrameTap()
            playback = Task {
                do {
                    if case .file(let url) = input { try await MediaInput.play(url, into: tap) }
                    else { try await MediaInput.play(nil, into: tap) }
                } catch {
                    if !Task.isCancelled { message = error.localizedDescription }
                }
            }
        }
        defer {
            playback?.cancel()
            if input == .camera { camera.stop() }
        }
        while !Task.isCancelled {
            let frame: FrameTap.JPEG?
            if let mode {
                frame = await tap.monitor(mode, zebraThreshold: threshold, peakingSensitivity: sensitivity)
            } else {
                frame = await tap.jpeg(maxWidth: 960)
            }
            if !Task.isCancelled, let frame { image = UIImage(data: frame.data) }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func capture(video: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                if !video { message = try await camera.capturePhoto().message }
                else if camera.isRecording { message = try await camera.finishRecording().message }
                else {
                    try await camera.beginRecording()
                    message = "Recording…"
                }
            } catch { message = error.localizedDescription }
        }
    }
}
