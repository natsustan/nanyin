import Foundation
import NanyinKit
import Observation

/// Owns every model and wires them together.
@MainActor
@Observable
final class AppModel {
    static weak var active: AppModel?
    /// Brings the window forward, if the app has one of its own.
    static var showWindow: () -> Void = {}

    let settings = PlaybackSettings()
    let proxy: ProxyManager
    let account: Account
    let session: PlaybackSession
    let player: Player
    let connect: ConnectDevices
    let lyrics: LyricsModel
    let library: Library
    let stars: Stars
    let history: PlayHistoryStore
    let recents: RecentContextsStore
    let navigator = Navigator()
    let notices = Notices()
    let outputs: AudioOutputs
    /// The credits sheet on the main window, while open.
    var credits: TrackCredits?
    /// The settings on the main window, where they have no window of their own.
    var showSettings = false
    /// Who may use Spotify: this Nanyin, or one in another process.
    let seat: SpotifySeat?
    /// Whether the right-hand synced lyrics pane is open.
    var showLyrics = false
    /// Shown once right after Web API sign-in on a Premium account that has no
    /// saved playback credential yet; cleared once playback connects or is skipped.
    private var showPlaybackOnboarding = false
    private let nowPlaying: NowPlayingBridge?
    private let notifier: TrackNotifier?
    /// A `spotify:` link another app opened before the library was up.
    @ObservationIgnored private var pendingLink: SpotifyTarget?
    /// A linked song waiting for playback to finish connecting.
    @ObservationIgnored private var linkedTrack: (uri: String, at: Date)?
    @ObservationIgnored private var linkLookupTask: Task<Void, Never>?
    @ObservationIgnored private var languageChangeTask: Task<Void, Never>?

    /// Step 2 of onboarding: right after Web API sign-in on a Premium account
    /// that has never set up playback on this Mac yet.
    var needsPlaybackOnboarding: Bool {
        showPlaybackOnboarding && !session.isReady
    }

    /// Whether the main library shell (sidebar, pages, player bar, full toolbar)
    /// should be shown instead of the onboarding/connecting flow.
    var showsLibrary: Bool {
        account.profile != nil && !needsPlaybackOnboarding
    }

    /// `showsDemo` stands for `NANYIN_DEMO=1` where the environment is another app's.
    init(showsDemo: Bool = false) {
        #if DEBUG
        let demo = showsDemo || ProcessInfo.processInfo.environment["NANYIN_DEMO"] == "1"
        #else
        let demo = false
        #endif
        // The host has notifications of its own, and only one delegate for them.
        // Made-up songs have no business in its Control Center either.
        let isGuest = !Bundle.isStandalone
        let secondaryInstance = AppInstance.isSecondary
        let bundleID = Bundle.nanyin.bundleIdentifier ?? "com.cosmoss.nanyin"
        let secrets: any SecretStore = (demo || secondaryInstance)
            ? MemorySecretStore()
            : KeychainStore(service: bundleID + ".credentials")
        // Demos leave Spotify alone, so they only compete with each other. A
        // guest also looks for a Nanyin.app from before there was a lock.
        var place = "spotify"
        #if DEBUG
        if demo { place = "demo" }
        #endif
        seat = secondaryInstance ? nil : SpotifySeat(
            name: place,
            others: { isGuest && !demo ? SpotifySeat.runningNanyins() : [] })
        proxy = ProxyManager(secrets: secrets)
        ImageLoader.shared.transport = proxy.transport
        account = Account(
            secrets: secrets,
            transport: proxy.transport,
            acceptLanguage: settings.effectiveAcceptLanguage
        )
        session = PlaybackSession(
            secrets: secrets,
            settings: settings,
            transport: proxy.transport,
            proxyURL: proxy.playbackProxyURL,
            activateEngine: !secondaryInstance
        )
        player = Player(session: session, notices: notices)
        outputs = AudioOutputs(apply: secondaryInstance
            ? { _ in }
            : { PlaybackEngine.shared.setOutput(deviceName: $0) })
        connect = ConnectDevices(api: account.api, session: session, player: player, notices: notices)
        lyrics = LyricsModel(session: session, transport: proxy.transport, bundleID: bundleID)
        stars = Stars(api: account.api)
        history = PlayHistoryStore(bundleID: bundleID)
        recents = RecentContextsStore(bundleID: bundleID)
        library = Library(
            api: account.api, stars: stars, session: session, history: history, recents: recents, notices: notices, bundleID: bundleID)
        nowPlaying = secondaryInstance || (isGuest && demo) ? nil : NowPlayingBridge(player: player)
        let notifier = secondaryInstance || isGuest ? nil : TrackNotifier(player: player, settings: settings)
        self.notifier = notifier
        player.onTrackStarted = { track in notifier?.trackStarted(track) }
        navigator.willShow = { [library] route in library.prepare(route) }
        proxy.onPlaybackProxyChanged = { [session] url in session.updateProxy(url) }
        settings.onPlaybackConfigChanged = { [session] in session.applyPlaybackSettings() }
        settings.onMetadataLanguageChanged = { [weak self] in
            guard let self else { return }
            let header = self.settings.effectiveAcceptLanguage
            URLCache.nanyin.removeAllCachedResponses()
            self.player.clearDisplayHints()
            self.languageChangeTask?.cancel()
            self.languageChangeTask = Task { [weak self] in
                guard let self else { return }
                await self.account.api.setAcceptLanguage(header)
                guard !Task.isCancelled else { return }
                self.session.updateMetadataLanguage(header)
                self.library.reloadForLanguageChange(showing: self.navigator.current)
            }
        }
        settings.onCacheCleared = { [lyrics] in lyrics.clearCache() }
        guard let seat else { return }
        Self.active = self
        account.onSessionLost = { [weak self] in
            // Preserve the reusable librespot playback credential on Web API
            // verification failures; only an explicit sign-out or playback
            // AuthRejected may discard it (AGENTS.md rule 3).
            self?.clearSessionModels(discardPlaybackCredentials: false)
        }
        // Signed in or not: a sign-in that waits for the browser ends too.
        seat.onLost = { [weak self] in self?.account.suspend() }
        #if DEBUG
        if demo {
            seat.onGained = { [weak self] in self.map(DemoContent.install) }
            if seat.isOurs { DemoContent.install(in: self) }
            return
        }
        #endif
        player.onTrackCounted = { [weak self] track in
            guard let self else { return }
            history.record(Track(
                name: track.name,
                uri: track.uri,
                duration_ms: track.durationMs,
                explicit: track.explicit,
                artists: track.artists.map { ArtistRef(name: $0.name, uri: $0.uri) },
                album: AlbumRef(name: track.album, uri: track.albumURI)
            ))
            library.didRecordPlay()
            // A context started on another device and moved here.
            library.notePlayed(context: player.contextURI)
        }
        player.onContextStarted = { [weak self] uri in
            self?.library.notePlayed(context: uri)
        }
        account.onSignedIn = { [weak self] profile in
            guard let self else { return }
            history.loadAsync(for: profile.id)
            recents.loadAsync(for: profile.id)
            session.start(for: profile.id)
            showPlaybackOnboarding = profile.isPremium && !session.hasStoredCredentials
            library.signedIn(as: profile.id, showing: navigator.current)
            openPendingLink()
        }
        session.onReady = { [weak self] in
            self?.showPlaybackOnboarding = false
            self?.openPendingLink()
            self?.playLinkedTrack()
        }
        seat.onGained = { [weak self] in self?.account.retrySavedSignIn() }
        if seat.isOurs { account.retrySavedSignIn() }
        // Spotify refused the saved grant during some request: sign out
        // everywhere, without overwriting an explicit `.failed` error state.
        Task { [weak self, revocations = account.auth.revocations] in
            for await _ in revocations {
                guard let self else { return }
                if case .failed = self.account.state {
                    self.clearSessionModels(discardPlaybackCredentials: false)
                } else {
                    await self.signOut()
                }
            }
        }
    }

    func handleSystemWake() {
        session.handleSystemWake()
    }

    func prepareForTermination() {
        linkLookupTask?.cancel()
        linkLookupTask = nil
        languageChangeTask?.cancel()
        languageChangeTask = nil
        session.disconnectForTermination()
    }

    /// Ends a guest whose host may go on, as after uninstalling it there.
    /// Nothing is left that plays, takes media keys or keeps others waiting.
    func end() {
        prepareForTermination()
        seat?.leave()
        clearSessionModels(discardPlaybackCredentials: false)
        nowPlaying?.stop()
    }

    func openSpotifyLink(_ target: SpotifyTarget) {
        linkLookupTask?.cancel()
        linkLookupTask = nil
        switch target {
        case .album(let id):
            navigator.go(to: .album(id: id))
        case .artist(let id):
            navigator.go(to: .artist(id: id))
        case .playlist(let id):
            navigator.go(to: .playlist(id: id))
        case .track(let id):
            player.play(trackURI: target.uri)
            showAlbum(ofTrack: id)
        }
    }

    /// Opens the song's album, unless the listener moved on meanwhile.
    private func showAlbum(ofTrack id: String) {
        let from = navigator.current
        let api = account.api
        linkLookupTask = Task { [weak self] in
            guard let track = try? await api.track(id),
                  !Task.isCancelled,
                  let self,
                  self.account.profile != nil,
                  self.navigator.current == from,
                  let albumURI = track.album?.uri,
                  let route = Route(uri: albumURI)
            else { return }
            self.navigator.go(to: route)
        }
    }

    /// A `spotify:` link another app opened: a browser's "Open in Spotify",
    /// `open spotify:…` or AppleScript's `open location`. Opens like a link
    /// pasted into search, once the library is up.
    func openExternalLink(_ text: String) {
        guard let target = SpotifyLink.parse(text) else { return }
        linkedTrack = nil
        pendingLink = target
        openPendingLink()
    }

    private func openPendingLink() {
        guard let target = pendingLink, showsLibrary else { return }
        pendingLink = nil
        guard case .track(let id) = target, !session.isReady else {
            openSpotifyLink(target)
            return
        }
        // Playback is still connecting (the link launched Nanyin): show the
        // album now and play the song if the session comes up shortly.
        linkLookupTask?.cancel()
        linkedTrack = (target.uri, .now)
        showAlbum(ofTrack: id)
    }

    /// Plays a linked song that waited for playback, unless it waited too
    /// long or something else has started since.
    private func playLinkedTrack() {
        guard let linked = linkedTrack else { return }
        linkedTrack = nil
        guard Date.now.timeIntervalSince(linked.at) < 30, !player.isPlaying, !player.isLoading else { return }
        player.play(trackURI: linked.uri)
    }

    func skipPlaybackSetup() {
        session.cancelAuthorize()
        showPlaybackOnboarding = false
        openPendingLink()
    }

    func showCredits(trackID: String, title: String, artists: String) {
        credits = TrackCredits(trackID: trackID, title: title, artists: artists, session: session)
    }

    func revealPlayingTrack() {
        if let contextURI = player.contextURI {
            if contextURI.hasSuffix(":collection") {
                navigator.go(to: .likedSongs)
                return
            }
            if let route = Route(uri: contextURI) {
                navigator.go(to: route)
                return
            }
        }
        if let albumURI = player.track?.albumURI, let route = Route(uri: albumURI) {
            navigator.go(to: route)
        }
    }

    private func clearSessionModels(discardPlaybackCredentials: Bool) {
        linkLookupTask?.cancel()
        linkLookupTask = nil
        pendingLink = nil
        linkedTrack = nil
        languageChangeTask?.cancel()
        languageChangeTask = nil
        credits = nil
        showSettings = false
        showLyrics = false
        showPlaybackOnboarding = false
        connect.reset()
        lyrics.reset()
        player.signOut()
        if discardPlaybackCredentials {
            session.signOut()
        } else {
            session.disconnectPreservingCredentials()
        }
        history.unload()
        recents.unload()
        library.signedOut()
        stars.reset()
        navigator.reset()
    }

    func signOut() async {
        clearSessionModels(discardPlaybackCredentials: true)
        await account.signOut()
    }
}
