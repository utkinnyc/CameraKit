import Foundation

/// Keeps the capture session's start/stop and its reconfiguration from overlapping.
///
/// AVFoundation raises if `startRunning()` runs while another thread is between
/// `beginConfiguration()` and `commitConfiguration()`. The session starts and stops on its own
/// queue, while the app reconfigures it on the main thread (format, lens, mic, live view). On
/// an iPhone 17 Pro that overlap crashed the app at launch, as saved settings or a hub call
/// changed the format while the session was starting. Both sides take this lock, so a
/// configuration that arrives mid-start waits for the start to finish instead.
///
/// Recursive: a configuration may nest another (the mic is added inside the first setup).
final class SessionGate: @unchecked Sendable {
    private let lock = NSRecursiveLock()

    /// Start or stop the session (call on its queue).
    func running(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body()
    }

    /// Before `beginConfiguration()`. Pair every call with `endConfiguring()`.
    func beginConfiguring() { lock.lock() }

    /// After `commitConfiguration()`.
    func endConfiguring() { lock.unlock() }
}
