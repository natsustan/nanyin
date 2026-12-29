import AppKit

/// Nanyin's code runs in Nanyin.app, or in a bundle that Lody X loads into its
/// own process. There `Bundle.main` and `UserDefaults.standard` belong to
/// Lody X, so everything that is Nanyin's goes through these instead.
extension Bundle {
    private final class Token {}

    static let nanyin = Bundle(for: Token.self)

    /// Whether this is Nanyin.app rather than a guest of another app.
    static var isStandalone: Bool { nanyin == .main }
}

extension UserDefaults {
    nonisolated(unsafe) static let nanyin: UserDefaults = Bundle.isStandalone
        ? .standard
        : Bundle.nanyin.bundleIdentifier.flatMap(UserDefaults.init(suiteName:)) ?? .standard
}

extension URLCache {
    /// Covers and Web API answers. As a guest, `shared` is the host's, which
    /// keeps its own things there, and memory is shared with it too.
    static let nanyin: URLCache = Bundle.isStandalone ? .shared : URLCache(
        memoryCapacity: 16 << 20,
        diskCapacity: 256 << 20,
        directory: .cachesDirectory.appending(path: Bundle.nanyin.bundleIdentifier ?? "com.cosmoss.nanyin.desktop"))
}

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
        // As a guest, the main bundle is the host, which may well run twice.
        guard Bundle.isStandalone, let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != currentPID && !$0.isTerminated }
    }
}
