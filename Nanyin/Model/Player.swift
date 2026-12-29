import Foundation
import NanyinKit
import Observation

/// What is playing on this Mac, and the controls for it.
///
/// Controls are optimistic: the interface shows the result at once and the
/// core's events confirm it. The playback position is stored as an anchor
/// (position at a moment) so nothing observable changes every second; views
/// that show the time derive it in a `TimelineView`.
@MainActor
@Observable
final class Player {
    enum Repeat {
        case off, context, track

        var next: Repeat {
            switch self {
            case .off: .context
            case .context: .track
            case .track: .off
            }
        }
    }

    struct Position: Equatable {
        var ms: Int
        var at: Date
        var advancing: Bool

        func current(at now: Date = .now) -> Int {
            advancing ? ms + Int(now.timeIntervalSince(at) * 1000) : ms
        }

        /// The same point in the track from now on, moving or not.
        func continued(advancing: Bool) -> Position {
            Position(ms: current(), at: .now, advancing: advancing)
        }
    }

    private(set) var track: CoreTrack?
    /// True while the current `track` is a provisional placeholder awaiting
    /// localized/original `TRACK_V4` resolution from the core.
    private(set) var isTrackProvisional = false
    /// The URI asked for, shown as playing until the core confirms.
    private(set) var requestedURI: String?
    /// The track URI reported by playback state events (`loading`/`playing`/`paused`),
    /// which stays on the original playlist/context URI even when Spotify relinks audio.
    private(set) var activeTrackURI: String?
    /// The Spotify context currently playing (playlist, album, artist, collection).
    private(set) var contextURI: String?
    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var position = Position(ms: 0, at: .now, advancing: false)
    private(set) var shuffle = false
    private(set) var repeatMode = Repeat.off
    /// What plays after the current track, as the core last reported it.
    private(set) var upNext = TrackList(rows: [])
    /// Number of manually queued tracks (`provider == "queue"`) at the front of `upNext`.
    private(set) var manualQueueCount = 0
    var hasManualQueue: Bool { manualQueueCount > 0 }
    private(set) var volume = Player.savedVolume
    private(set) var isMuted = Player.savedVolume == 0
    /// Set when another device took playback over.
    private(set) var playingElsewhere = false
    /// Called once per play when the listener has heard enough of the track
    /// for it to count in local play history.
    @ObservationIgnored var onTrackCounted: (CoreTrack) -> Void = { _ in }
    /// Called when the listener starts a playlist, album or other context here.
    @ObservationIgnored var onContextStarted: (String) -> Void = { _ in }
    /// Called once when a new song starts playing on this Mac (not again
    /// for a pause and resume, or for the same song's metadata arriving).
    @ObservationIgnored var onTrackStarted: (CoreTrack) -> Void = { _ in }
    @ObservationIgnored private var announcedURI: String?

    private let session: PlaybackSession
    /// What was playing when the session dropped, when the core could not
    /// keep it. The new session has nothing loaded and ignores Play, so the
    /// next Play loads this instead; it is never replayed on its own.
    @ObservationIgnored private var resumePoint: CoreCommand.Load?
    /// The track the core is loading; it becomes `track` only once loaded.
    @ObservationIgnored private var loadingURI: String?
    @ObservationIgnored private var volumeDrag: (lastSent: Date, pending: Task<Void, Never>?)?
    /// Suppresses late `.volume` echoes from earlier drag ticks right after a final value is sent.
    @ObservationIgnored private var volumeEchoIgnoreUntil = Date.distantPast
    /// The last shuffle and repeat settings sent. Until the core reports
    /// them, its reports are echoes of earlier commands (a repeat command
    /// also reports a half-applied state on its way) and are not shown.
    @ObservationIgnored private var awaitedShuffle: Awaited<Bool>?
    @ObservationIgnored private var awaitedRepeat: Awaited<Repeat>?
    @ObservationIgnored private var unmutedVolume: UInt16 = Player.savedVolume > 0
        ? Player.savedVolume
        : UInt16(Double(UInt16.max) * 0.7)
    @ObservationIgnored private var listen = ListenState()
    private struct DisplayHint {
        let name: String
        let artists: [CoreTrack.Artist]
        let album: String
        let albumURI: String?
    }
    @ObservationIgnored private var displayHints: [String: DisplayHint] = [:]
    private static let maxDisplayHints = 500

    private static let volumeKey = "PlaybackVolume"
    static var savedVolume: UInt16 {
        let saved = UserDefaults.nanyin.object(forKey: volumeKey) as? Int
        return UInt16(clamping: saved ?? Int(Double(UInt16.max) * 0.7))
    }

    private let notices: Notices

    init(session: PlaybackSession, notices: Notices) {
        self.notices = notices
        self.session = session
        session.onPlayerEvent = { [weak self] event in self?.handle(event) }
    }

    /// Every track URI that identifies the currently playing song (the context
    /// URI plus any Spotify-relinked alternative URI). While a new track is
    /// still loading (`activeTrackURI` differs from the previous `track`), only
    /// the loading track's URI is returned so two rows never highlight at once.
    var playingURIs: Set<String> {
        if let requestedURI { return [requestedURI] }
        if let activeTrackURI {
            return if let track, track.matches(uri: activeTrackURI) {
                track.allURIs
            } else {
                [activeTrackURI]
            }
        }
        return track?.allURIs ?? []
    }

    // MARK: Commands

    /// Plays `row` within `list`: inside its context (a playlist, album,
    /// artist or Liked Songs, resolved by Spotify) when it has one, otherwise
    /// as the list's own short run of tracks.
    func play(_ row: TrackRow, in list: TrackList) {
        rememberDisplayHints(from: list.rows, priority: row)
        let load: CoreCommand.Load = if let context = list.contextURI {
            .init(contextURI: context, startURI: row.uri)
        } else {
            .init(trackURIs: list.rows.map(\.uri), startURI: row.uri)
        }
        start(load, uri: row.uri, contextURI: list.contextURI)
    }

    func play(contextURI: String, shuffle: Bool? = nil) {
        guard start(.init(contextURI: contextURI, shuffle: shuffle), uri: nil, contextURI: contextURI) else { return }
        if let shuffle { self.shuffle = shuffle }
    }

    func play(trackURI: String) {
        start(.init(trackURIs: [trackURI], startURI: trackURI), uri: trackURI, contextURI: nil)
    }

    /// Plays `trackURI` inside `contextURI` (a playlist, album, artist or
    /// Liked Songs), resolved by Spotify.
    func play(trackURI: String, inContext contextURI: String) {
        start(.init(contextURI: contextURI, startURI: trackURI), uri: trackURI, contextURI: contextURI)
    }

    /// Maximum number of tracks uploaded directly in a `Load` command;
    /// larger lists always play by Spotify context URI.
    static let maxDirectTrackLoad = 50

    /// Plays a short displayed slice (e.g. a filtered or sorted playlist).
    /// Falls back to `contextURI` when the slice exceeds `maxDirectTrackLoad`
    /// so large playlists are never uploaded as track lists.
    func play(rows: [TrackRow], start row: TrackRow? = nil, contextURI: String? = nil) {
        guard !rows.isEmpty else { return }
        if rows.count > Self.maxDirectTrackLoad, let contextURI {
            rememberDisplayHints(from: rows, priority: row)
            start(.init(contextURI: contextURI, startURI: row?.uri), uri: row?.uri, contextURI: contextURI)
            return
        }
        let slice = rows.count > Self.maxDirectTrackLoad ? Array(rows.prefix(Self.maxDirectTrackLoad)) : rows
        rememberDisplayHints(from: slice, priority: row)
        let uris = slice.map(\.uri)
        let startURI = row.flatMap { uris.contains($0.uri) ? $0.uri : nil } ?? uris[0]
        start(.init(trackURIs: uris, startURI: startURI), uri: startURI, contextURI: nil)
    }

    func clearDisplayHints() {
        displayHints.removeAll()
    }

    private func rememberDisplayHints(from rows: [TrackRow], priority: TrackRow? = nil) {
        if displayHints.count + min(rows.count, 200) > Self.maxDisplayHints {
            displayHints.removeAll()
        }
        func store(_ row: TrackRow) {
            displayHints[row.uri] = DisplayHint(
                name: row.name,
                artists: row.artists.map { CoreTrack.Artist(uri: $0.route?.spotifyURI ?? "", name: $0.name) },
                album: row.album,
                albumURI: row.albumRoute?.spotifyURI
            )
        }
        for row in rows.prefix(200) {
            store(row)
        }
        if let priority {
            store(priority)
        }
    }

    private func applyingDisplayHint(to track: CoreTrack) -> CoreTrack {
        guard let hint = displayHints[track.uri] else { return track }
        return CoreTrack(
            uri: track.uri,
            linkedURI: track.linkedURI,
            name: hint.name.isEmpty ? track.name : hint.name,
            artists: hint.artists.isEmpty ? track.artists : hint.artists,
            album: hint.album.isEmpty ? track.album : hint.album,
            albumURI: hint.albumURI ?? track.albumURI,
            coverURL: track.coverURL,
            durationMs: track.durationMs,
            explicit: track.explicit
        )
    }

    @discardableResult
    private func start(_ load: CoreCommand.Load, uri: String?, contextURI: String? = nil) -> Bool {
        // A load resets the core's shuffle and repeat unless it carries them.
        var load = load
        load.shuffle = load.shuffle ?? shuffle
        load.repeatContext = repeatMode != .off
        load.repeatTrack = repeatMode == .track
        guard send(.load(load)) else { return false }
        resumePoint = nil
        requestedURI = uri
        self.contextURI = contextURI
        if let contextURI { onContextStarted(contextURI) }
        isLoading = true
        playingElsewhere = false
        return true
    }

    func resume() { setPlaying(true, .play) }
    func pause() { setPlaying(false, .pause) }
    func togglePlayPause() { setPlaying(!isPlaying, .playPause) }

    /// Also pauses a song that is still loading, before it can be heard.
    func hush() {
        guard isPlaying || isLoading, !playingElsewhere, send(.pause) else { return }
        isPlaying = false
        position = position.continued(advancing: false)
    }

    private func setPlaying(_ playing: Bool, _ command: CoreCommand) {
        guard let track, playing != isPlaying else { return }
        if playing, var resume = resumePoint {
            resume.positionMs = position.current()
            start(resume, uri: track.uri)
            return
        }
        guard send(command) else { return }
        isPlaying = playing
        position = position.continued(advancing: playing)
    }

    func next() { send(.next) }

    /// Like every music player: restarts the track unless it just began.
    func previous() {
        if position.current() > 3000 {
            seek(to: 0)
        } else {
            send(.previous)
        }
    }

    func seek(to ms: Int) {
        guard track != nil else { return }
        // After a drop there is nothing to seek in yet: move the resume point.
        guard resumePoint != nil || send(.seek(positionMs: ms)) else { return }
        position = Position(ms: ms, at: .now, advancing: isPlaying)
    }

    /// While a slider drags, the knob follows at once but the core hears at
    /// most every 150 ms; the final value is always sent and saved.
    func setVolume(_ value: UInt16, final: Bool) {
        let minRemembered = UInt16(Double(UInt16.max) * 0.05)
        volume = value
        if value > 0 {
            isMuted = false
            if final || value >= minRemembered {
                unmutedVolume = value
            }
        } else if final {
            isMuted = true
        }
        let now = Date.now
        var drag = volumeDrag ?? (lastSent: .distantPast, pending: nil)
        drag.pending?.cancel()
        if final {
            volumeDrag = nil
            volumeEchoIgnoreUntil = now.addingTimeInterval(0.4)
            UserDefaults.nanyin.set(Int(value), forKey: Self.volumeKey)
            send(.volume(value))
        } else if now.timeIntervalSince(drag.lastSent) >= 0.15 {
            volumeDrag = (lastSent: now, pending: nil)
            _ = session.send(.volume(value))
        } else {
            drag.pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, self.volumeDrag != nil else { return }
                self.volumeDrag?.lastSent = .now
                _ = self.session.send(.volume(self.volume))
            }
            volumeDrag = drag
        }
    }

    func toggleMute() {
        if isMuted || volume == 0 {
            let restored = unmutedVolume > 0 ? unmutedVolume : UInt16(Double(UInt16.max) * 0.5)
            isMuted = false
            setVolume(restored, final: true)
        } else {
            unmutedVolume = volume
            isMuted = true
            setVolume(0, final: true)
        }
    }

    func adjustVolume(byPercent delta: Int) {
        let step = Int((Double(UInt16.max) * Double(delta) / 100.0).rounded())
        let base = isMuted ? 0 : Int(volume)
        let target = UInt16(clamping: max(0, min(Int(UInt16.max), base + step)))
        setVolume(target, final: true)
    }

    func toggleShuffle() {
        guard send(.shuffle(!shuffle)) else { return }
        shuffle.toggle()
        awaitedShuffle = Awaited(shuffle)
    }

    func cycleRepeat() {
        setRepeat(repeatMode.next)
    }

    func setRepeat(_ mode: Repeat) {
        guard mode != repeatMode, send(.repeat(context: mode != .off, track: mode == .track)) else { return }
        repeatMode = mode
        awaitedRepeat = Awaited(mode)
    }

    func setShuffle(_ on: Bool) {
        guard on != shuffle else { return }
        toggleShuffle()
    }

    func addToQueue(_ uri: String) {
        send(.addToQueue(uri: uri))
    }

    func clearQueue() {
        send(.clearQueue)
    }

    func transferToThisMac() {
        send(.transfer)
    }

    func signOut() {
        resetListen()
        announcedURI = nil
        clearDisplayHints()
        resumePoint = nil
        loadingURI = nil
        requestedURI = nil
        activeTrackURI = nil
        contextURI = nil
        track = nil
        isTrackProvisional = false
        upNext = TrackList(rows: [])
        manualQueueCount = 0
        isPlaying = false
        isLoading = false
        playingElsewhere = false
        position = Position(ms: 0, at: .now, advancing: false)
    }

    @discardableResult
    private func send(_ command: CoreCommand) -> Bool {
        guard let error = session.send(command) else { return true }
        notices.report(error)
        return false
    }

    // MARK: Events

    private func handle(_ event: CoreEvent) {
        switch event {
        case .trackChanged(let incoming, let provisional):
            isTrackProvisional = provisional
            let resolved = provisional ? applyingDisplayHint(to: incoming) : incoming
            self.track = resolved
            if let requestedURI, resolved.matches(uri: requestedURI) { self.requestedURI = nil }
            noteTrackChanged(resolved)
            announceIfStarted()
        case .loading(let uri, let ms):
            loadingURI = uri
            activeTrackURI = uri
            isLoading = true
            position = Position(ms: ms, at: .now, advancing: false)
            resetListen()
        case .playing(let uri, let ms):
            resumePoint = nil
            loadingURI = nil
            activeTrackURI = uri
            isPlaying = true
            isLoading = false
            playingElsewhere = false
            if requestedURI == uri { requestedURI = nil }
            position = Position(ms: ms, at: .now, advancing: true)
            notePlaying(uri: uri)
            announceIfStarted()
        case .position(let uri, let ms):
            activeTrackURI = uri
            position = Position(ms: ms, at: .now, advancing: isPlaying)
        case .paused(let uri, let ms):
            activeTrackURI = uri
            isPlaying = false
            isLoading = false
            position = Position(ms: ms, at: .now, advancing: false)
            noteNotPlaying()
        case .stopped:
            isPlaying = false
            isLoading = false
            isTrackProvisional = false
            requestedURI = nil
            activeTrackURI = nil
            contextURI = nil
            announcedURI = nil
            position = position.continued(advancing: false)
            resetListen()
        case .unavailable(let uri):
            if requestedURI == uri { requestedURI = nil }
            notices.report("This song is not available.")
        case .volume(let value):
            // The core echoes what a drag sent; the knob already shows it.
            if volumeDrag == nil, Date.now >= volumeEchoIgnoreUntil {
                volume = value
                isMuted = value == 0
                if value > 0 { unmutedVolume = value }
                UserDefaults.nanyin.set(Int(value), forKey: Self.volumeKey)
            }
        case .shuffle(let on):
            if Awaited.accepts(on, awaiting: &awaitedShuffle) { shuffle = on }
        case .repeat(let context, let track):
            let mode: Repeat = track ? .track : context ? .context : .off
            if Awaited.accepts(mode, awaiting: &awaitedRepeat) { repeatMode = mode }
        case .queue(let context, let tracks, let manualCount):
            let resolved = context.isEmpty ? nil : context
            contextURI = resolved
            manualQueueCount = manualCount
            upNext = TrackList(
                rows: tracks.enumerated().map { TrackRow(index: $0.offset, track: $0.element) },
                contextURI: resolved)
        case .deactivated:
            resumePoint = nil
            contextURI = nil
            manualQueueCount = 0
            upNext = TrackList(rows: [])
            isPlaying = false
            isLoading = false
            isTrackProvisional = false
            playingElsewhere = true
            position = position.continued(advancing: false)
            noteNotPlaying()
        case .sessionEnded(resuming: true):
            // Our connection dropped and the core kept the song playing;
            // the next session takes it over. Nothing changes here.
            break
        case .sessionEnded(resuming: false):
            // Our connection dropped; another one is on its way.
            holdForNextPlay()
        case .resumeFailed:
            holdForNextPlay()
            notices.report("Couldn't pick up where playback left off. Press Play to continue.")
        case .connected, .connectFailed:
            break
        }
    }

    /// Reports the song once it plays here: either event may come first.
    private func announceIfStarted() {
        guard isPlaying, let track, let activeTrackURI, track.matches(uri: activeTrackURI),
              announcedURI != track.uri
        else { return }
        announcedURI = track.uri
        onTrackStarted(track)
    }

    /// Keeps the track, its context and the position, ready for the next
    /// Play to load again. A drop during a track change leaves the next one
    /// loading: pick up there, from its start.
    private func holdForNextPlay() {
        noteNotPlaying()
        if let track {
            let start = loadingURI ?? track.uri
            resumePoint = if let context = upNext.contextURI {
                .init(contextURI: context, startURI: start, shuffle: shuffle)
            } else {
                .init(trackURIs: [start] + upNext.rows.map(\.uri).filter { $0 != start }, startURI: start)
            }
        }
        loadingURI = nil
        isPlaying = false
        isLoading = false
        requestedURI = nil
        position = position.continued(advancing: false)
    }

    // MARK: Local play counting

    private struct ListenState {
        var uri: String?
        var accumulated: TimeInterval = 0
        var startedAt: Date?
        var recorded = false
        var timer: Task<Void, Never>?
    }

    private func resetListen() {
        listen.timer?.cancel()
        listen = ListenState()
    }

    private func noteTrackChanged(_ track: CoreTrack) {
        if let listenURI = listen.uri, track.matches(uri: listenURI) {
            listen.uri = track.uri
            if !listen.recorded, isPlaying, !isLoading {
                scheduleCountTimer(for: track)
            }
            return
        }
        listen.timer?.cancel()
        listen = ListenState(uri: track.uri)
        if isPlaying && !isLoading {
            listen.startedAt = .now
            scheduleCountTimer(for: track)
        }
    }

    private func notePlaying(uri: String) {
        let sameTrack = listen.uri == uri
            || (listen.uri.map { track?.matches(uri: $0) == true } == true && track?.matches(uri: uri) == true)
        if !sameTrack {
            listen.timer?.cancel()
            listen = ListenState(uri: uri)
        }
        guard !listen.recorded else { return }
        if listen.startedAt == nil {
            listen.startedAt = .now
        }
        if let track, track.matches(uri: uri), listen.timer == nil {
            listen.uri = track.uri
            scheduleCountTimer(for: track)
        }
    }

    private func noteNotPlaying() {
        listen.timer?.cancel()
        listen.timer = nil
        if let startedAt = listen.startedAt {
            listen.accumulated += max(0, Date.now.timeIntervalSince(startedAt))
            listen.startedAt = nil
        }
    }

    private func scheduleCountTimer(for track: CoreTrack) {
        listen.timer?.cancel()
        let threshold = PlayHistoryMerger.countsAfter(durationMs: track.durationMs)
        let elapsed = listen.accumulated + (listen.startedAt.map { max(0, Date.now.timeIntervalSince($0)) } ?? 0)
        let remaining = threshold - elapsed
        if remaining <= 0 {
            recordCurrentTrack(track)
            return
        }
        let uri = track.uri
        listen.timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled, let self,
                  self.isPlaying, self.listen.uri == uri, !self.listen.recorded,
                  let current = self.track, current.uri == uri
            else { return }
            self.recordCurrentTrack(current)
        }
    }

    private func recordCurrentTrack(_ track: CoreTrack) {
        listen.recorded = true
        listen.timer = nil
        onTrackCounted(track)
    }
}

/// A setting sent to the core and not yet reported back.
private struct Awaited<Value: Equatable> {
    /// After this long a report is shown whatever it says: the core may have
    /// ignored the command, or another device changed the setting since.
    private static var patience: TimeInterval { 2 }

    let value: Value
    let until: Date

    init(_ value: Value) {
        self.value = value
        until = .now.addingTimeInterval(Self.patience)
    }

    /// Whether a report of `value` should be shown. The report of the awaited
    /// value ends the wait; reports before it are echoes of older commands.
    static func accepts(_ value: Value, awaiting awaited: inout Awaited?) -> Bool {
        guard let pending = awaited else { return true }
        if value == pending.value || Date.now >= pending.until {
            awaited = nil
            return true
        }
        return false
    }
}

#if DEBUG
extension Player {
    func showDemo(_ track: CoreTrack, positionMs: Int, upNext: TrackList) {
        self.track = track
        self.upNext = upNext
        isPlaying = true
        position = Position(ms: positionMs, at: .now, advancing: true)
    }
}
#endif
