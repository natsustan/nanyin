import AppKit
import Foundation

/// Detects an already-running copy of Nanyin with the same bundle identifier so
/// two processes never hold two Spotify Connect sessions for the same device ID.
enum AppInstance {
    static var isSecondary: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["NANYIN_DEMO"] == "1" { return false }
        #endif
        return existingRunningInstance() != nil
    }

    static func existingRunningInstance() -> NSRunningApplication? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != currentPID && !$0.isTerminated }
    }
}

/// Handles macOS application lifecycle hooks that SwiftUI's `App` protocol does
/// not cover directly: single-instance enforcement, clean librespot disconnect
/// on quit, system wake reconnection, Dock reopen and menu, and `spotify:`
/// links opened by other apps.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var wakeObserver: NSObjectProtocol?
    private var wakeTask: Task<Void, Never>?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if AppInstance.isSecondary, let existing = AppInstance.existingRunningInstance() {
            NSApp.yieldActivation(to: existing)
            existing.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }
        // Registered before launch finishes, so the link that launched the
        // app arrives too.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL))
    }

    /// A `spotify:` link from a browser's "Open in Spotify", `open`, or
    /// AppleScript's `open location`.
    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else { return }
        AppModel.active?.openExternalLink(text)
        Self.showMainWindow()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        AppModel.active?.dockMenu()
    }

    /// Brings the main window forward, out of the Dock if minimized.
    /// Returns false when it is not there to show (SwiftUI reopens it).
    @discardableResult
    static func showMainWindow() -> Bool {
        let target = NSApp.windows.first { $0.frameAutosaveName == "Main" }
            ?? NSApp.windows.first { $0.canBecomeMain }
        guard let target else { return false }
        NSApp.activate()
        target.deminiaturize(nil)
        target.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !AppInstance.isSecondary else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleWakeReconnect() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, Self.showMainWindow() { return false }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        wakeTask?.cancel()
        wakeTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        AppModel.active?.prepareForTermination()
    }

    /// Gives Wi-Fi / network interfaces a moment to come back after wake before
    /// nudging a backed-off playback session to reconnect.
    private func scheduleWakeReconnect() {
        wakeTask?.cancel()
        wakeTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            AppModel.active?.handleSystemWake()
        }
    }
}
