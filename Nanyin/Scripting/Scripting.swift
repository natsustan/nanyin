import AppKit
import NanyinKit

// AppleScript support (`Resources/Nanyin.sdef`). Cocoa Scripting delivers
// Apple events on the main thread, so the handlers below run on the main
// actor; code that `NSScriptCommand` / `NSObject` declare nonisolated
// assumes it.
//
// Everything here goes through the same `Player` / `Stars` calls as the
// interface: a script is one more pair of hands on the controls, never a
// way to start traffic on its own. What the interface would report as a
// notice fails the script's command instead.

/// Runs `body` with the player, then fails the Apple event being handled
/// (a command, or the `set` of a property) with whatever the player
/// reported meanwhile.
@MainActor
private func control(_ body: (AppModel, Player) -> Void) {
    guard let app = AppModel.active, app.account.profile != nil else {
        failCurrentCommand("Nanyin is not signed in.")
        return
    }
    let reports = app.notices.reportCount
    body(app, app.player)
    if app.notices.reportCount != reports {
        failCurrentCommand(app.notices.message ?? "Nanyin could not do that.")
    }
}

@MainActor
private func failCurrentCommand(_ message: String, number: Int = Int(errAEEventFailed)) {
    guard let command = NSScriptCommand.current() else { return }
    command.scriptErrorNumber = number
    command.scriptErrorString = message
}

/// `paramErr`: what AppleScript reports for a bad argument value.
private let badArgument = -50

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

    /// Stopped once the core stopped or another device took playback over,
    /// even though the last track stays on show.
    @objc var scriptPlayerState: NSNumber {
        let state = if let player = scriptPlayer, player.track != nil, !player.playingElsewhere {
            if player.isPlaying || player.isLoading {
                "NyPp"
            } else if player.activeTrackURI == nil {
                "NyPs"
            } else {
                "NyPa"
            }
        } else {
            "NyPs"
        }
        return NSNumber(value: fourCharCode(state))
    }

    @objc var scriptPlayerPosition: Double {
        get { Double(scriptPlayer?.position.current() ?? 0) / 1000 }
        set {
            guard newValue.isFinite else {
                failCurrentCommand("The position must be a number of seconds.", number: badArgument)
                return
            }
            control { _, player in
                guard let track = player.track else { return }
                let seconds = min(max(0, newValue), Double(track.durationMs) / 1000)
                player.seek(to: Int((seconds * 1000).rounded()))
            }
        }
    }

    @objc var scriptSoundVolume: Int {
        get {
            guard let player = scriptPlayer, !player.isMuted else { return 0 }
            return Int((Double(player.volume) / Double(UInt16.max) * 100).rounded())
        }
        set {
            let percent = Double(min(100, max(0, newValue))) / 100
            control { _, player in
                player.setVolume(UInt16((percent * Double(UInt16.max)).rounded()), final: true)
            }
        }
    }

    @objc var scriptShuffling: Bool {
        get { scriptPlayer?.shuffle ?? false }
        set { control { _, player in player.setShuffle(newValue) } }
    }

    @objc var scriptRepeating: Bool {
        get { (scriptPlayer?.repeatMode ?? .off) != .off }
        set {
            control { _, player in
                if !newValue {
                    player.setRepeat(.off)
                } else if player.repeatMode == .off {
                    player.setRepeat(.context)
                }
            }
        }
    }

    /// Turning it off turns repeat off, as the repeat button's cycle does.
    @objc var scriptRepeatingTrack: Bool {
        get { scriptPlayer?.repeatMode == .track }
        set {
            control { _, player in
                if newValue {
                    player.setRepeat(.track)
                } else if player.repeatMode == .track {
                    player.setRepeat(.off)
                }
            }
        }
    }
}

private func fourCharCode(_ code: String) -> UInt32 {
    code.utf8.reduce(0) { $0 << 8 | UInt32($1) }
}

/// The current track. Its specifier is `current track of application`, so
/// a script holding one reads (and stars) whatever plays when it asks,
/// as with Spotify for Mac.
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

    /// Missing value until Nanyin knows. Asking looks the track up once;
    /// polling never repeats a lookup that failed.
    @objc var starred: NSNumber? {
        get {
            let uri = uri
            guard uri.hasPrefix("spotify:track:") else { return nil }
            let starred = MainActor.assumeIsolated { AppModel.active?.stars.isStarredAskingOnce(uri) }
            return starred.map { NSNumber(value: $0) }
        }
        set {
            let uri = uri
            let starred = newValue?.boolValue
            MainActor.assumeIsolated {
                guard let starred, uri.hasPrefix("spotify:track:") else {
                    failCurrentCommand("Only songs can be starred.", number: badArgument)
                    return
                }
                control { app, _ in
                    let update = app.stars.set(uri, starred: starred)
                    // The `set` answers once Spotify has: a refused change fails it.
                    guard let command = NSScriptCommand.current() else { return }
                    command.suspendExecution()
                    Task { @MainActor in
                        if await !update.value {
                            command.scriptErrorNumber = Int(errAEEventFailed)
                            command.scriptErrorString = "Spotify did not save the change."
                        }
                        command.resumeExecution(withResult: nil)
                    }
                }
            }
        }
    }

    override var objectSpecifier: NSScriptObjectSpecifier? {
        guard let app = NSScriptClassDescription(for: NSApplication.self) else { return nil }
        return NSPropertySpecifier(containerClassDescription: app, containerSpecifier: nil, key: "scriptCurrentTrack")
    }
}

// MARK: Commands

private extension NSScriptCommand {
    func run(_ body: @MainActor (Player) -> Void) -> Any? {
        MainActor.assumeIsolated { control { _, player in body(player) } }
        return nil
    }
}

@objc(NanyinNextTrackCommand)
final class NextTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        run { $0.next() }
    }
}

@objc(NanyinPreviousTrackCommand)
final class PreviousTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        run { $0.previous() }
    }
}

@objc(NanyinPlayPauseCommand)
final class PlayPauseCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        run { $0.togglePlayPause() }
    }
}

@objc(NanyinPauseCommand)
final class PauseCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        run { $0.pause() }
    }
}

@objc(NanyinPlayCommand)
final class PlayCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        run { $0.resume() }
    }
}

/// `play track "<uri or link>" [in context "<uri or link>"]`. Albums,
/// artists, playlists and Liked Songs always play by context URI.
@objc(NanyinPlayTrackCommand)
final class PlayTrackCommand: NSScriptCommand {
    override func performDefaultImplementation() -> Any? {
        let rawItem = directParameter as? String
        let rawContext = evaluatedArguments?["context"] as? String
        let failure: String? = MainActor.assumeIsolated {
            guard let item = rawItem.flatMap(Playable.init) else {
                return "Expected a Spotify URI or open.spotify.com link."
            }
            guard let rawContext else {
                control { _, player in
                    if item.isContext {
                        player.play(contextURI: item.uri)
                    } else {
                        player.play(trackURI: item.uri)
                    }
                }
                return nil
            }
            guard !item.isContext else {
                return "Only a song can play in a context."
            }
            guard let context = Playable(rawContext), context.isContext else {
                return "The context must be an album, artist, playlist or Liked Songs."
            }
            control { _, player in player.play(trackURI: item.uri, inContext: context.uri) }
            return nil
        }
        if let failure {
            scriptErrorNumber = badArgument
            scriptErrorString = failure
        }
        return nil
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
