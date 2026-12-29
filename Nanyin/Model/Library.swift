import CryptoKit
import Foundation
import NanyinKit
import Observation

/// What a route shows, kept while the app runs so going back costs nothing.
enum PageContent {
    case whatsNew(WhatsNewModel)
    case tracks(TrackList)
    case album(AlbumDetail)
    case artist(ArtistDetail)
    case search(SearchResultsModel)
    case albums(Pager<Album, Int>)
    case artists(Pager<Artist, String?>)
}

/// One row of the sidebar's library list.
enum SidebarItem: Identifiable {
    case playlist(Playlist)
    case album(Album)

    var id: String { uri }

    var uri: String {
        switch self {
        case .playlist(let playlist): playlist.uri
        case .album(let album): album.uri
        }
    }
}

/// The signed-in account's playlists and saved albums, and the content of
/// every page opened.
@MainActor
@Observable
final class Library {
    private(set) var playlists: [Playlist] = [] {
        didSet { playlistsVersion &+= 1 }
    }
    /// Newest saved first, as Spotify lists them.
    private(set) var savedAlbums: [SavedAlbum] = [] {
        didSet {
            albumsVersion &+= 1
            syncAlbumsPage()
        }
    }
    /// Every page has arrived (or loading gave up). Until then each page
    /// replaces the list, so the sidebar cannot remove from it.
    private(set) var albumsLoaded = false
    private(set) var albumsLoading = false
    private(set) var albumsError: String?
    /// Contexts played lately, which lead the sidebar.
    let recents: RecentContextsStore
    private(set) var playlistsError: String?
    /// Every page has arrived. Until then each page replaces the list, so
    /// it cannot be edited.
    private(set) var playlistsLoaded = false
    /// Filled by `prepare` before a route is shown; views only read it.
    @ObservationIgnored private var pages: [Route: PageContent] = [:]
    @ObservationIgnored private var pageOrder: [Route] = []
    /// Bumped whenever cached pages are invalidated (e.g. metadata language change)
    /// so `RouteView` re-reads `content(for:)` without changing the current route.
    private(set) var contentVersion = 0
    /// Playlists met outside the library (e.g. Made for You), remembered so
    /// opening one still shows its title and cover.
    private var knownPlaylists: [String: Playlist] = [:]
    private let api: SpotifyWebAPI
    private let stars: Stars
    private let session: PlaybackSession
    private let history: PlayHistoryStore
    private let notices: Notices
    @ObservationIgnored private let snapshotDirectory: URL?
    @ObservationIgnored private let snapshotQueue = DispatchQueue(label: "com.cosmoss.nanyin.library-snapshot", qos: .utility)
    @ObservationIgnored private var playlistsVersion = 0
    @ObservationIgnored private var albumsVersion = 0
    @ObservationIgnored private var playlistsFromSnapshot = false
    @ObservationIgnored private var albumsFromSnapshot = false
    @ObservationIgnored private var cachedSidebarKey: (playlists: Int, albums: Int, recents: [RecentContextsStore.Entry])?
    @ObservationIgnored private var cachedSidebarItems: [SidebarItem] = []
    private var username: String?
    /// Bumped at sign-out; a request's answer applies only to the account
    /// that sent it.
    @ObservationIgnored private var account = 0
    @ObservationIgnored private var playlistsTask: Task<Void, Never>?
    @ObservationIgnored private var albumsTask: Task<Void, Never>?
    var accountGeneration: Int { account }

    private static let maxCachedPages = 24

    private struct LibrarySnapshot: Codable, Sendable {
        let playlists: [Playlist]
        let savedAlbums: [SavedAlbum]
    }

    init(
        api: SpotifyWebAPI,
        stars: Stars,
        session: PlaybackSession,
        history: PlayHistoryStore,
        recents: RecentContextsStore,
        notices: Notices,
        bundleID: String? = nil
    ) {
        self.api = api
        self.stars = stars
        self.session = session
        self.history = history
        self.recents = recents
        self.notices = notices
        if let bundleID {
            // It is only a copy of what Spotify has. As a guest, the caches are all that
            // the host deletes when Nanyin is uninstalled.
            let folder: FileManager.SearchPathDirectory = Bundle.isStandalone ? .applicationSupportDirectory : .cachesDirectory
            let base = FileManager.default.urls(for: folder, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.snapshotDirectory = base.appending(path: bundleID)
        } else {
            self.snapshotDirectory = nil
        }
    }

    func signedIn(as username: String, showing route: Route) {
        self.username = username
        loadSnapshotAsync(for: username)
        prepare(route)
        startLoadingPlaylists()
        startLoadingAlbums()
    }

    func signedOut() {
        account += 1
        playlistsTask?.cancel()
        playlistsTask = nil
        albumsTask?.cancel()
        albumsTask = nil
        busy = []
        username = nil
        playlists = []
        savedAlbums = []
        albumsLoaded = false
        albumsLoading = false
        albumsError = nil
        albumsBusy = []
        playlistsLoaded = false
        playlistsFromSnapshot = false
        albumsFromSnapshot = false
        edit = nil
        pages = [:]
        pageOrder = []
        knownPlaylists = [:]
        cachedSidebarKey = nil
        cachedSidebarItems = []
    }

    private func snapshotURL(for username: String) -> URL? {
        guard let snapshotDirectory else { return nil }
        let digest = SHA256.hash(data: Data(username.utf8)).map { String(format: "%02x", $0) }.joined()
        return snapshotDirectory.appending(path: "library-snapshot-\(digest).json")
    }

    private func loadSnapshotAsync(for username: String) {
        guard let url = snapshotURL(for: username) else { return }
        let expectedAccount = self.account
        snapshotQueue.async { [weak self] in
            guard let data = try? Data(contentsOf: url),
                  let snapshot = try? JSONDecoder().decode(LibrarySnapshot.self, from: data)
            else { return }
            Task { @MainActor [weak self] in
                guard let self, expectedAccount == self.account else { return }
                if self.playlists.isEmpty, !self.playlistsLoaded, !snapshot.playlists.isEmpty {
                    self.playlistsFromSnapshot = true
                    self.playlists = snapshot.playlists
                }
                if self.savedAlbums.isEmpty, !self.albumsLoaded, !snapshot.savedAlbums.isEmpty {
                    self.albumsFromSnapshot = true
                    self.savedAlbums = snapshot.savedAlbums
                }
            }
        }
    }

    private func saveSnapshotAsync() {
        guard let username, let url = snapshotURL(for: username), let dir = snapshotDirectory else { return }
        let snapshot = LibrarySnapshot(playlists: playlists, savedAlbums: savedAlbums)
        snapshotQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
        }
    }

    private func startLoadingPlaylists() {
        playlistsTask?.cancel()
        playlistsTask = Task { [weak self] in
            await self?.loadPlaylists()
        }
    }

    /// Shows each page of playlists as it arrives on first load, or swaps atomically
    /// when a cached snapshot is already visible to prevent sidebar jitter.
    func loadPlaylists() async {
        let expectedAccount = self.account
        playlistsError = nil
        playlistsLoaded = false
        var loaded: [Playlist] = []
        var offset = 0
        do {
            repeat {
                let page = try await api.myPlaylists(offset: offset)
                guard !Task.isCancelled, expectedAccount == self.account else { return }
                loaded += page.items
                if !playlistsFromSnapshot {
                    playlists = loaded
                }
                offset += page.items.count
                if page.next == nil || page.items.isEmpty { break }
            } while true
            if playlistsFromSnapshot {
                playlistsFromSnapshot = false
                playlists = loaded
            }
            playlistsLoaded = true
            saveSnapshotAsync()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, expectedAccount == self.account else { return }
            playlistsError = error.localizedDescription
        }
    }

    private func startLoadingAlbums() {
        albumsTask?.cancel()
        albumsTask = Task { [weak self] in
            await self?.loadSavedAlbums()
        }
    }

    /// Saved albums, singles and EPs, reused by both the sidebar and the Albums page
    /// so `/me/albums` is never fetched twice.
    private func loadSavedAlbums() async {
        let expectedAccount = self.account
        albumsLoaded = false
        albumsLoading = true
        albumsError = nil
        syncAlbumsPage()
        var loaded: [SavedAlbum] = []
        var offset = 0
        do {
            repeat {
                let page = try await api.savedAlbums(offset: offset)
                guard !Task.isCancelled, expectedAccount == self.account else { return }
                loaded += page.items
                if !albumsFromSnapshot {
                    savedAlbums = loaded
                }
                offset += page.items.count
                if page.next == nil || page.items.isEmpty { break }
            } while true
            if albumsFromSnapshot {
                albumsFromSnapshot = false
                savedAlbums = loaded
            }
            albumsLoading = false
            albumsLoaded = true
            syncAlbumsPage()
            saveSnapshotAsync()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, expectedAccount == self.account else { return }
            albumsLoading = false
            albumsError = error.localizedDescription
            albumsLoaded = true
            syncAlbumsPage()
        }
    }

    private func syncAlbumsPage() {
        if case .albums(let pager)? = pages[.albums] {
            let albums = savedAlbums.map(\.album)
            let total: Int? = albumsLoading && albums.isEmpty ? nil : albums.count
            pager.updateExternal(items: albums, total: total, isLoading: albumsLoading, error: albumsError)
        }
    }

    /// Playlists and saved albums in one list: those played lately first,
    /// then the rest woven together (`LibraryOrder.mix`). Cached until any
    /// underlying list changes.
    var sidebarItems: [SidebarItem] {
        let currentPlaylists = playlists
        let currentAlbums = savedAlbums
        let currentRecents = recents.entries
        if let key = cachedSidebarKey,
           key.playlists == playlistsVersion,
           key.albums == albumsVersion,
           key.recents == currentRecents
        {
            return cachedSidebarItems
        }
        var byURI: [String: SidebarItem] = [:]
        byURI.reserveCapacity(currentPlaylists.count + currentAlbums.count)
        for playlist in currentPlaylists { byURI[playlist.uri] = .playlist(playlist) }
        for saved in currentAlbums where byURI[saved.album.uri] == nil {
            byURI[saved.album.uri] = .album(saved.album)
        }
        let mixed = LibraryOrder.mix(
            playlists: currentPlaylists.map(\.uri),
            albums: currentAlbums.map(\.album.uri),
            recent: currentRecents.map(\.uri)
        ).compactMap { byURI[$0] }
        cachedSidebarKey = (playlistsVersion, albumsVersion, currentRecents)
        cachedSidebarItems = mixed
        return mixed
    }

    /// Notes a context that started playing, so it moves up the sidebar.
    /// Saving a playlist or album counts too, as in Spotify's Recents.
    func notePlayed(context uri: String?) {
        guard let uri, username != nil else { return }
        recents.note(uri)
    }

    // MARK: Saved albums

    /// Albums with a removal on its way from the sidebar.
    private var albumsBusy: Set<String> = []

    func isSaved(albumID id: String) -> Bool {
        savedAlbums.contains { $0.album.id == id }
    }

    /// Mirrors a save or removal made on the album's page: called at once
    /// with the new state, and again with the old one if Spotify refuses.
    func albumSaveChanged(_ album: Album, saved: Bool) {
        if saved {
            guard !isSaved(albumID: album.id) else { return }
            savedAlbums.insert(SavedAlbum(added_at: PlayHistoryMerger.formatTimestamp(.now), album: album), at: 0)
            // Spotify's Recents also lists what was just added first.
            recents.note(album.uri)
        } else {
            savedAlbums.removeAll { $0.album.id == album.id }
        }
    }

    /// Whether the sidebar may remove `album` now.
    func canRemove(_ album: Album) -> Bool {
        albumsLoaded && !albumsBusy.contains(album.id)
    }

    /// Removes an album from the library from its sidebar row.
    func removeAlbum(_ album: Album) {
        guard canRemove(album),
              let index = savedAlbums.firstIndex(where: { $0.album.id == album.id }) else { return }
        let removed = savedAlbums.remove(at: index)
        albumsBusy.insert(album.id)
        albumDetail(album.id)?.libraryChanged(saved: false)
        let account = account
        Task {
            do {
                try await api.remove([album.uri])
                guard account == self.account else { return }
                saveSnapshotAsync()
            } catch {
                guard account == self.account else { return }
                if !isSaved(albumID: album.id) {
                    savedAlbums.insert(removed, at: min(index, savedAlbums.count))
                }
                albumDetail(album.id)?.libraryChanged(saved: true)
                notices.report("Could not remove “\(album.name)”: \(error.localizedDescription)")
            }
            if account == self.account { albumsBusy.remove(album.id) }
        }
    }

    private func albumDetail(_ id: String) -> AlbumDetail? {
        if case .album(let detail)? = pages[.album(id: id)] { detail } else { nil }
    }

    /// Playlists the listener may add tracks to: their own and collaborative ones.
    var editablePlaylists: [Playlist] {
        playlists.filter { canEditTracks($0) }
    }

    func isOwn(_ playlist: Playlist) -> Bool {
        playlist.owner.id == username
    }

    func canEditTracks(_ playlist: Playlist) -> Bool {
        isOwn(playlist) || playlist.collaborative == true
    }

    func isSaved(playlistID id: String) -> Bool {
        playlists.contains { $0.id == id }
    }

    func playlist(_ id: String) -> Playlist? {
        playlists.first { $0.id == id } ?? knownPlaylists[id]
    }

    func remember(_ playlists: [Playlist]) {
        for playlist in playlists { knownPlaylists[playlist.id] = playlist }
    }

    // MARK: Creating, renaming and removing playlists

    /// The sidebar row being edited in place, if any.
    enum PlaylistEdit: Equatable {
        case new
        case rename(id: String)
    }

    /// Set through `begin`; the sidebar clears it when the field closes.
    var edit: PlaylistEdit?
    /// The name of a playlist Spotify is creating, shown until it answers.
    private(set) var creating: String?

    var canEditPlaylists: Bool { playlistsLoaded && edit == nil && creating == nil }

    /// One field at a time: a second request waits for the first to close.
    func begin(_ edit: PlaylistEdit) {
        guard canEditPlaylists else { return }
        self.edit = edit
    }

    /// Creates a playlist and returns it, first in the list, once Spotify has.
    func createPlaylist(named name: String) async -> Playlist? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, playlistsLoaded, creating == nil else { return nil }
        let account = account
        creating = name
        defer { creating = nil }
        do {
            let playlist = try await api.createPlaylist(name: name)
            guard account == self.account else { return nil }
            playlists.insert(playlist, at: 0)
            recents.note(playlist.uri)
            return playlist
        } catch {
            notices.report("Could not create “\(name)”: \(error.localizedDescription)")
            return nil
        }
    }

    /// Playlists with a rename or removal on its way: each takes one at a
    /// time, so a failure has only one earlier state to return to.
    private(set) var busy: Set<String> = []

    func canEdit(_ playlist: Playlist) -> Bool {
        canEditPlaylists && !busy.contains(playlist.id)
    }

    /// Only the owner may rename a playlist.
    func rename(_ id: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard playlistsLoaded, !busy.contains(id), let index = playlists.firstIndex(where: { $0.id == id }),
              isOwn(playlists[index]), !name.isEmpty, name != playlists[index].name else { return }
        let account = account
        let old = playlists[index].name
        playlists[index].name = name
        busy.insert(id)
        Task {
            do {
                try await api.renamePlaylist(id, to: name)
            } catch {
                guard account == self.account else { return }
                if let index = playlists.firstIndex(where: { $0.id == id }) { playlists[index].name = old }
                notices.report("Could not rename “\(old)”: \(error.localizedDescription)")
            }
            if account == self.account { busy.remove(id) }
        }
    }

    /// Updates a playlist's name and description; only the owner may edit details.
    func updateDetails(_ id: String, name: String, description: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard playlistsLoaded, !busy.contains(id), let index = playlists.firstIndex(where: { $0.id == id }),
              isOwn(playlists[index]), !name.isEmpty else { return }
        let oldName = playlists[index].name
        let oldDescription = playlists[index].description
        let oldPlainDescription = playlists[index].plainDescription ?? ""
        let newDescription: String? = description.isEmpty ? nil : description
        guard name != oldName || description != oldPlainDescription else { return }
        let account = account
        playlists[index].name = name
        playlists[index].description = newDescription
        busy.insert(id)
        Task {
            do {
                try await api.updatePlaylist(id, name: name, description: description)
            } catch {
                guard account == self.account else { return }
                if let index = playlists.firstIndex(where: { $0.id == id }) {
                    playlists[index].name = oldName
                    playlists[index].description = oldDescription
                }
                notices.report("Could not update “\(oldName)”: \(error.localizedDescription)")
            }
            if account == self.account { busy.remove(id) }
        }
    }

    /// Saves or removes a playlist the listener does not own, keeping its page
    /// open so the listener can undo a misclick.
    func toggleSave(_ playlist: Playlist) {
        guard playlistsLoaded, !busy.contains(playlist.id), !isOwn(playlist) else { return }
        let account = account
        knownPlaylists[playlist.id] = playlist
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            let removed = playlists.remove(at: index)
            busy.insert(playlist.id)
            Task {
                do {
                    try await api.remove([removed.uri])
                } catch {
                    guard account == self.account else { return }
                    playlists.insert(removed, at: min(index, playlists.count))
                    notices.report("Could not remove “\(removed.name)”: \(error.localizedDescription)")
                }
                if account == self.account { busy.remove(playlist.id) }
            }
        } else {
            playlists.insert(playlist, at: 0)
            recents.note(playlist.uri)
            busy.insert(playlist.id)
            Task {
                do {
                    try await api.save([playlist.uri])
                } catch {
                    guard account == self.account else { return }
                    playlists.removeAll { $0.id == playlist.id }
                    notices.report("Could not save “\(playlist.name)”: \(error.localizedDescription)")
                }
                if account == self.account { busy.remove(playlist.id) }
            }
        }
    }

    /// Reorders one track inside an owned playlist optimistically using server
    /// slot indices (`TrackRow.id`), rolling back if Spotify refuses the move.
    func reorderTrack(from sourceIndex: Int, insertBefore: Int, uri: String, in playlist: Playlist, list: TrackList) {
        let rows = list.rows
        guard isOwn(playlist), !busy.contains(playlist.id),
              rows.indices.contains(sourceIndex), rows[sourceIndex].uri == uri,
              insertBefore >= 0, insertBefore <= rows.count,
              sourceIndex != insertBefore, sourceIndex + 1 != insertBefore
        else { return }

        let rangeStart = rows[sourceIndex].id
        let serverInsertBefore = insertBefore < rows.count
            ? rows[insertBefore].id
            : (rows.last?.id ?? -1) + 1
        guard rangeStart != serverInsertBefore, rangeStart + 1 != serverInsertBefore else { return }

        let snapshot = list.pages.snapshot()
        var updated = rows
        let moved = updated.remove(at: sourceIndex)
        let arrayDestination = insertBefore > sourceIndex ? insertBefore - 1 : insertBefore
        updated.insert(moved, at: arrayDestination)
        // Keep each row's server slot index (`id`) in sync with Spotify's reorder semantics.
        let movedServerID = serverInsertBefore > rangeStart ? serverInsertBefore - 1 : serverInsertBefore
        updated = updated.enumerated().map { index, row in
            if index == arrayDestination {
                return row.withID(movedServerID)
            }
            if serverInsertBefore > rangeStart, row.id > rangeStart && row.id < serverInsertBefore {
                return row.withID(row.id - 1)
            }
            if serverInsertBefore < rangeStart, row.id >= serverInsertBefore && row.id < rangeStart {
                return row.withID(row.id + 1)
            }
            return row
        }
        list.pages.replaceItems(updated)

        let account = account
        busy.insert(playlist.id)
        Task {
            do {
                try await api.reorderPlaylistItems(playlist.id, rangeStart: rangeStart, insertBefore: serverInsertBefore)
            } catch {
                guard account == self.account else { return }
                list.pages.restore(snapshot)
                notices.report("Could not reorder “\(playlist.name)”: \(error.localizedDescription)")
            }
            if account == self.account { busy.remove(playlist.id) }
        }
    }

    /// Removes tracks from an editable playlist optimistically, rolling back on failure.
    func removeTracks(_ rows: [TrackRow], from playlist: Playlist, list: TrackList) {
        guard canEditTracks(playlist), !busy.contains(playlist.id) else { return }
        var seen = Set<String>()
        let uris = rows.map(\.uri).filter { seen.insert($0).inserted }
        guard !uris.isEmpty else { return }
        let account = account
        let hadMore = list.pages.hasMore
        let removal = list.pages.remove { seen.contains($0.uri) }
        busy.insert(playlist.id)
        Task {
            var removedAny = false
            var remaining = Set(uris)
            do {
                for start in stride(from: 0, to: uris.count, by: 100) {
                    let batch = Array(uris[start ..< min(start + 100, uris.count)])
                    try await api.removeFromPlaylist(playlist.id, uris: batch)
                    removedAny = true
                    remaining.subtract(batch)
                }
                if account == self.account {
                    if hadMore || list.pages.wasReloaded(since: removal) {
                        // Server offsets shifted for unloaded pages, or a reload ran
                        // while the delete was in flight; reconcile cleanly.
                        list.pages.reload()
                    } else {
                        // Keep remaining rows' server slot IDs accurate for future reorders.
                        Self.reindexAfterRemoval(in: list, removedIDs: removal.removedItems.map(\.id))
                    }
                }
            } catch {
                guard account == self.account else { return }
                if removedAny {
                    if hadMore || list.pages.wasReloaded(since: removal) {
                        list.pages.reload()
                    } else {
                        list.pages.restore(removal) { remaining.contains($0.uri) }
                        let deletedIDs = removal.removedItems
                            .filter { !remaining.contains($0.uri) }
                            .map(\.id)
                        Self.reindexAfterRemoval(in: list, removedIDs: deletedIDs)
                    }
                } else {
                    list.pages.restore(removal)
                }
                notices.report("Could not remove tracks from “\(playlist.name)”: \(error.localizedDescription)")
            }
            if account == self.account { busy.remove(playlist.id) }
        }
    }

    private static func reindexAfterRemoval(in list: TrackList, removedIDs: [Int]) {
        guard !removedIDs.isEmpty else { return }
        let sortedRemoved = removedIDs.sorted()
        var shift = 0
        let count = sortedRemoved.count
        let updated = list.rows.map { row in
            while shift < count && sortedRemoved[shift] < row.id {
                shift += 1
            }
            return shift > 0 ? row.withID(row.id - shift) : row
        }
        list.pages.replaceItems(updated)
    }

    /// Removes a playlist from the listener's library; for their own ones
    /// this is what Spotify calls deleting.
    func remove(_ playlist: Playlist) {
        guard playlistsLoaded, !busy.contains(playlist.id),
              let index = playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
        let playlist = playlists.remove(at: index)
        busy.insert(playlist.id)
        if edit == .rename(id: playlist.id) { edit = nil }
        let account = account
        Task {
            do {
                try await api.remove([playlist.uri])
                pages[.playlist(id: playlist.id)] = nil
            } catch {
                guard account == self.account else { return }
                playlists.insert(playlist, at: min(index, playlists.count))
                notices.report("Could not remove “\(playlist.name)”: \(error.localizedDescription)")
            }
            if account == self.account { busy.remove(playlist.id) }
        }
    }

    func add(_ uris: [String], to playlist: Playlist, expectedAccount: Int? = nil) {
        guard !uris.isEmpty, username != nil,
              expectedAccount == nil || expectedAccount == account,
              playlists.contains(where: { $0.id == playlist.id && canEditTracks($0) })
        else { return }
        let account = account
        let needsCover = playlist.images?.isEmpty ?? true
        Task {
            do {
                try await api.addToPlaylist(playlist.id, uris: uris)
                guard account == self.account else { return }
                // Reload in place so an open playlist refreshes instead of going blank.
                if case .tracks(let list)? = pages[.playlist(id: playlist.id)] {
                    list.pages.reload()
                }
                if needsCover, let images = try? await api.playlistImages(playlist.id), !images.isEmpty,
                   account == self.account,
                   let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
                    playlists[index].images = images
                }
            } catch {
                guard account == self.account else { return }
                notices.report("Could not add to “\(playlist.name)”: \(error.localizedDescription)")
            }
        }
    }

    private func applySessionMetadata(id: String, page: SessionPlaylistPage) {
        func merge(into playlist: inout Playlist) {
            if playlist.name.isEmpty, let name = page.name, !name.isEmpty {
                playlist.name = name
            }
            if playlist.description?.isEmpty != false, let description = page.description, !description.isEmpty {
                playlist.description = description
            }
            if playlist.images?.isEmpty != false, let images = page.images, !images.isEmpty {
                playlist.images = images
            }
        }
        if let index = playlists.firstIndex(where: { $0.id == id }) {
            merge(into: &playlists[index])
        } else if var known = knownPlaylists[id] {
            merge(into: &known)
            knownPlaylists[id] = known
        } else {
            // Opened directly (e.g. from a pasted Spotify link) before appearing
            // in the library or any shelf: synthesize an entry so PlaylistPage
            // shows its title, cover, description, and "Add to Library".
            knownPlaylists[id] = Playlist(
                id: id,
                name: page.name ?? "",
                uri: "spotify:playlist:\(id)",
                description: page.description,
                images: page.images,
                owner: PlaylistOwner(id: "", display_name: nil)
            )
        }
    }

    func didRecordPlay() {
        if case .whatsNew(let model) = pages[.whatsNew] {
            model.didRecordPlay()
        }
    }

    func content(for route: Route) -> PageContent? {
        _ = contentVersion
        return pages[route]
    }

    /// Drops cached pages and reloads the currently visible page and sidebar
    /// playlists after a metadata language change.
    func reloadForLanguageChange(showing route: Route) {
        guard username != nil else { return }
        pages = [:]
        pageOrder = []
        knownPlaylists = [:]
        contentVersion += 1
        prepare(route)
        if edit == nil && creating == nil && busy.isEmpty {
            startLoadingPlaylists()
        }
        if albumsBusy.isEmpty {
            startLoadingAlbums()
        }
    }

    /// Reloads a cached Saved Albums or Followed Artists page in place so the
    /// currently visible page never goes blank if the user already went back.
    func reloadLibraryPage(_ route: Route) {
        switch pages[route] {
        case .albums?: startLoadingAlbums()
        case .artists(let pager)?: pager.reload()
        default: break
        }
    }

    /// Creates the content for `route` the first time it is shown.
    func prepare(_ route: Route) {
        if pages[route] != nil {
            touchPage(route)
            return
        }
        guard let username else { return }
        let account = self.account
        let isCurrentAccount: () -> Bool = { [weak self] in self?.account == account }
        let content: PageContent
        switch route {
        case .whatsNew:
            content = .whatsNew(WhatsNewModel(
                api: api, session: session, history: history,
                onRemoteHistory: { [weak self] plays in
                    guard isCurrentAccount() else { return }
                    self?.recents.merge(plays)
                }
            ) { [weak self] playlists in
                guard isCurrentAccount() else { return }
                self?.remember(playlists)
            })
        case .likedSongs: content = .tracks(.liked(api: api, username: username, stars: stars))
        case .playlist(let id):
            // Development Mode grants read only the listener's own playlists;
            // the session reads any, so it takes every one not known as own.
            let owned = playlists.contains { $0.id == id && isOwn($0) }
            content = .tracks(owned
                ? .playlist(api: api, id: id)
                : .sessionPlaylist(session: session, id: id) { [weak self] page in
                    guard isCurrentAccount() else { return }
                    self?.applySessionMetadata(id: id, page: page)
                })
        case .album(let id):
            let knownSaved: Bool? = if albumsLoaded && albumsError == nil {
                isSaved(albumID: id)
            } else if isSaved(albumID: id) {
                true
            } else {
                nil
            }
            content = .album(AlbumDetail(
                id: id, api: api, notices: notices,
                initialSaved: knownSaved,
                isCurrentAccount: isCurrentAccount,
                onSavedChange: { [weak self] album, saved in
                    guard isCurrentAccount() else { return }
                    self?.albumSaveChanged(album, saved: saved)
                }
            ) { [weak self] in
                guard let self else { return }
                self.saveSnapshotAsync()
                // Pages still loading predate the change and would undo it.
                if !albumsLoaded { startLoadingAlbums() }
            })
        case .artist(let id):
            content = .artist(ArtistDetail(id: id, api: api, session: session, notices: notices, isCurrentAccount: isCurrentAccount) { [weak self] in
                self?.reloadLibraryPage(.artists)
            })
        case .search(let query):
            content = .search(SearchResultsModel(query: query, api: api) { [weak self] playlists in
                guard isCurrentAccount() else { return }
                self?.remember(playlists)
            })
        case .albums:
            // Reuse `savedAlbums` already loaded for the sidebar instead of
            // fetching `/me/albums` a second time.
            let albums = savedAlbums.map(\.album)
            let total: Int? = albumsLoading && albums.isEmpty ? nil : albums.count
            content = .albums(Pager(
                items: albums,
                total: total,
                isLoading: albumsLoading,
                error: albumsError,
                onRetry: { [weak self] in self?.startLoadingAlbums() }
            ))
        case .artists: content = .artists(.followedArtists(api: api))
        case .queue: return
        }
        pages[route] = content
        touchPage(route)
        evictOldPages(preserving: route)
    }

    private func touchPage(_ route: Route) {
        if let index = pageOrder.firstIndex(of: route) {
            pageOrder.remove(at: index)
        }
        pageOrder.append(route)
    }

    private func evictOldPages(preserving current: Route) {
        guard pages.count > Self.maxCachedPages else { return }
        let pinned: Set<Route> = [.whatsNew, .likedSongs, .albums, .artists, current]
        var index = 0
        while pages.count > Self.maxCachedPages && index < pageOrder.count {
            let candidate = pageOrder[index]
            if pinned.contains(candidate) {
                index += 1
            } else {
                pageOrder.remove(at: index)
                pages.removeValue(forKey: candidate)
            }
        }
    }
}

#if DEBUG
extension Library {
    func showDemo(playlists: [Playlist], savedAlbums: [SavedAlbum], pages: [Route: PageContent]) {
        self.playlists = playlists
        self.savedAlbums = savedAlbums
        albumsLoaded = true
        self.pages = pages
    }
}
#endif
