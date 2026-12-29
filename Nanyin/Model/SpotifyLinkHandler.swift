import AppKit

/// Whether `spotify:` links open in Nanyin. Info.plist claims the scheme
/// only as an alternate, so an installed Spotify app keeps it until the
/// listener asks for Nanyin in Settings.
@MainActor
enum SpotifyLinkHandler {
    private static let probe = URL(string: "spotify:")!

    static var isDefault: Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return handler.standardizedFileURL == Bundle.nanyin.bundleURL.standardizedFileURL
    }

    /// Makes Nanyin open `spotify:` links. Returns a message when macOS refused.
    static func makeDefault() async -> String? {
        do {
            try await NSWorkspace.shared.setDefaultApplication(
                at: Bundle.nanyin.bundleURL, toOpenURLsWithScheme: "spotify")
            return nil
        } catch {
            return "Couldn't make Nanyin open spotify: links: \(error.localizedDescription)"
        }
    }
}
