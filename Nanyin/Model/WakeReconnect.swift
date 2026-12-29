import AppKit

/// Reconnects a backed-off playback session soon after the Mac wakes from
/// sleep. Without it, the session waits for its next retry, which may be
/// minutes away.
@MainActor
final class WakeReconnect {
    private var observer: NSObjectProtocol?
    private var task: Task<Void, Never>?

    func start(_ reconnect: @escaping @MainActor () -> Void) {
        stop()
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(reconnect) }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }

    /// Gives Wi-Fi and other network interfaces a moment to come back first.
    private func schedule(_ reconnect: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            reconnect()
        }
    }
}
