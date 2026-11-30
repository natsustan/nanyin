import AppKit
import NanyinKit

// AppleScript support (`Resources/Nanyin.sdef`). Cocoa Scripting delivers
// Apple events on the main thread, so the handlers below run on the main
// actor; commands that `NSScriptCommand` declares nonisolated assume it.
//
// Everything here goes through the same `Player` / `Stars` calls as the
// interface: a script is one more pair of hands on the controls, never a
// way to start traffic on its own.

/// The application's scripting properties, answered by the delegate.
extension AppDelegate {
    private static let scriptKeys: Set<String> = [
        "scriptCurrentTrack", "scriptPlayerState", "scriptPlayerPosition",
        "scriptSoundVolume", "scriptShuffling", "scriptRepeating", "scriptRepeatingTrack",
    ]

    func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
        Self.scriptKeys.contains(key)
    }

    private var scriptPlayer: Player? { AppModel.active?.player }

    @objc var scriptCurrentTrack: ScriptTrack? {
        scriptPlayer?.track.map(ScriptTrack.init)
    }

    @objc var scriptPlayerState: NSNumber {
        let state: String = switch scriptPlayer {
        case let player? where player.track != nil: player.isPlaying ? "NyPp" : "NyPa"
        default: "NyPs"
        }
        return NSNumber(value: fourCharCode(state))
    }

    @objc var scriptPlayerPosition: Double {
        get { Double(scriptPlayer?.position.current() ?? 0) / 1000 }
        set { scriptPlayer?.seek(to: Int((max(0, newValue) * 1000).rounded())) }
    }

    @objc var scriptSoundVolume: Int {
        get {
            guard let player = scriptPlayer, !player.isMuted else { return 0 }
            return Int((Double(player.volume) / Double(UInt16.max) * 100).rounded())
        }
        set {
            let percent = Double(min(100, max(0, newValue))) / 100
            scriptPlayer?.setVolume(UInt16((percent * Double(UInt16.max)).rounded()), final: true)
        }
    }

    @objc var scriptShuffling: Bool {
        get { scriptPlayer?.shuffle ?? false }
        set { scriptPlayer?.setShuffle(newValue) }
    }

    @objc var scriptRepeating: Bool {
        get { (scriptPlayer?.repeatMode ?? .off) != .off }
        set {
            guard let player = scriptPlayer else { return }
            if !newValue {
                player.setRepeat(.off)
            } else if player.repeatMode == .off {
                player.setRepeat(.context)
            }
        }
    }

    @objc var scriptRepeatingTrack: Bool {
        get { scriptPlayer?.repeatMode == .track }
        set {
            guard let player = scriptPlayer else { return }
            if newValue {
                player.setRepeat(.track)
            } else if player.repeatMode == .track {
                player.setRepeat(.context)
            }
        }
    }
}

private func fourCharCode(_ code: String) -> UInt32 {
    code.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}

/// A snapshot of the current track; `starred` reads and writes live.
@objc(NanyinScriptTrack)
final class ScriptTrack: NSObject {
    @objc let name: String
    @objc let artist: String
    @objc let album: String
    @objc let uri: String
    @objc let albumURI: String?
    @objc let artworkURL: String?
    @objc let duration: Int
    @objc let explicit: Bool

    init(_ track: CoreTrack) {
        name = track.name
        artist = track.artistNames
        album = track.album
        uri = track.uri
        albumURI = track.albumURI
        artworkURL = track.coverURL?.absoluteString
        duration = track.durationMs
        explicit = track.explicit
    }

    @objc var shareURL: String? {
        guard let target = SpotifyLink.parse(uri) else { return nil }
        let kind = switch target {
        case .track: "track"
        case .album: "album"
        case .artist: "artist"
        case .playlist: "playlist"
        }
        return "https://open.spotify.com/\(kind)/\(target.id)"
    }

    /// Asking about a track Nanyin has not looked up yet answers missing
    /// value and looks it up, batched like the star column does.
    @objc var starred: NSNumber? {
        get {
            let uri = uri
            guard uri.hasPrefix("spotify:track:") else { return nil }
            let starred = MainActor.assumeIsolated { AppModel.active?.stars.isStarred(uri) }
            return starred.map { NSNumber(value: $0) }
        }
        set {
            let uri = uri
            guard let starred = newValue?.boolValue, uri.hasPrefix("spotify:track:") else { return }
            MainActor.assumeIsolated { AppModel.active?.stars.set(uri, starred: starred) }
        }
    }

    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let app = NSScriptClassDescription(for: NSApplication.self) else { return nil }
        return NSPropertySpecifier(containerClassDescription: app, containerSpecifier: nil, key: "scriptCurrentTrack")
    }
}

// MARK: Commands

/// Runs `body` with the player of a signed-in, connected session, or fails
/// the command with a message the script can show.
private extension NSScriptCommand {
    func withPlayer(_ body: @MainActor (Player) -> Void) -> Any? {
        let failure: String? = MainActor.assumeIsolated {
            guard let app = AppModel.active, app.account.profile != nil else {
                return "Nanyin is not signed in."
            }
            guard app.session.isReady else {
                return "Nanyin's playback is not connected."
            }
            body(app.player)
            return nil
        }
        if let failure { fail(failure) }
        return nil
    }

    func fail(_ message: String, number: Int = Int(errAEEventFailed)) {
        scriptErrorNumber = number
        scriptErrorString = message
    }
}

@objc(NanyinNextTrackCommand)
final class NextTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        withPlayer { player in player.next() }
    }
}

@objc(NanyinPreviousTrackCommand)
final class PreviousTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        withPlayer { player in player.previous() }
    }
}

@objc(NanyinPlayPauseCommand)
final class PlayPauseCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        withPlayer { player in player.togglePlayPause() }
    }
}

@objc(NanyinPauseCommand)
final class PauseCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        withPlayer { player in player.pause() }
    }
}

@objc(NanyinPlayCommand)
final class PlayCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        withPlayer { player in player.resume() }
    }
}

/// `play track "<uri or link>" [in context "<uri or link>"]`. Albums,
/// artists, playlists and Liked Songs always play by context URI.
@objc(NanyinPlayTrackCommand)
final class PlayTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let raw = directParameter as? String, let item = Playable(raw) else {
            fail("Expected a Spotify URI or open.spotify.com link.", number: NSArgumentsWrongScriptError)
            return nil
        }
        var context: Playable?
        if let rawContext = evaluatedArguments?["context"] as? String {
            guard let parsed = Playable(rawContext), parsed.isContext else {
                fail("The context must be an album, artist, playlist or Liked Songs.", number: NSArgumentsWrongScriptError)
                return nil
            }
            context = parsed
        }
        return withPlayer { player in
            switch (item.isContext, context) {
            case (false, let context?): player.play(trackURI: item.uri, inContext: context.uri)
            case (false, nil): player.play(trackURI: item.uri)
            case (true, _): player.play(contextURI: item.uri)
            }
        }
    }
}

/// What `play track` accepts: anything `SpotifyLink` parses, plus a
/// Liked Songs URI (`spotify:user:<id>:collection`).
private struct Playable {
    let uri: String
    let isContext: Bool

    init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let target = SpotifyLink.parse(text) {
            uri = target.uri
            if case .track = target { isContext = false } else { isContext = true }
            return
        }
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "spotify", parts[1] == "user",
              !parts[2].isEmpty, parts[3] == "collection"
        else { return nil }
        uri = text
        isContext = true
    }
}
