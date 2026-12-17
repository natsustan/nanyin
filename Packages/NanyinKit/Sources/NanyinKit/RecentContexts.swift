import CryptoKit
import Foundation
import Observation

/// The playlists and albums the listener played most recently, newest
/// first, for the sidebar's order. Spotify keeps its own "Recents" order in
/// a private service; this rebuilds it from plays started here and the
/// contexts `/me/player/recently-played` reports for other devices.
/// Stored per account as JSON with owner-only permissions.
@MainActor
@Observable
public final class RecentContextsStore {
    public nonisolated static let maxEntries = 100

    public struct Entry: Codable, Sendable, Hashable {
        public let uri: String
        /// Seconds since 1970.
        public let playedAt: TimeInterval
    }

    /// Newest first, one entry per context.
    public private(set) var entries: [Entry] = []
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let asyncIO: Bool
    @ObservationIgnored private var fileURL: URL?
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var isLoadingAsync = false
    @ObservationIgnored private var needsSaveAfterLoad = false
    @ObservationIgnored private let ioQueue = DispatchQueue(label: "com.cosmoss.nanyin.recents-io", qos: .utility)

    public init(directory: URL, asyncIO: Bool = false) {
        self.directory = directory
        self.asyncIO = asyncIO
    }

    public convenience init(bundleID: String) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.init(directory: base.appending(path: bundleID), asyncIO: true)
    }

    public static func filename(for accountID: String) -> String {
        let digest = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
        return "recent-contexts-\(digest).json"
    }

    public func load(for accountID: String) {
        loadGeneration += 1
        isLoadingAsync = false
        needsSaveAfterLoad = false
        let url = directory.appending(path: Self.filename(for: accountID))
        fileURL = url
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data)
        else {
            entries = []
            return
        }
        entries = Self.normalized(decoded)
    }

    /// Loads persisted recent contexts off the main actor and merges with any
    /// entries recorded before the disk read finishes, deferring writes until merged.
    public func loadAsync(for accountID: String) {
        loadGeneration += 1
        let gen = loadGeneration
        isLoadingAsync = true
        needsSaveAfterLoad = false
        let url = directory.appending(path: Self.filename(for: accountID))
        fileURL = url
        entries = []
        ioQueue.async { [weak self] in
            let decoded: [Entry]
            if let data = try? Data(contentsOf: url),
               let items = try? JSONDecoder().decode([Entry].self, from: data)
            {
                decoded = Self.normalized(items)
            } else {
                decoded = []
            }
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.isLoadingAsync = false
                let merged = self.entries.isEmpty ? decoded : Self.normalized(self.entries + decoded)
                if merged != self.entries {
                    self.entries = merged
                }
                if self.needsSaveAfterLoad {
                    self.needsSaveAfterLoad = false
                    self.save()
                }
            }
        }
    }

    public func unload() {
        loadGeneration += 1
        isLoadingAsync = false
        needsSaveAfterLoad = false
        fileURL = nil
        entries = []
    }

    /// Waits for all queued background I/O to complete (used in tests).
    public func flushIO() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { continuation.resume() }
        }
    }

    /// Notes that `uri` started playing at `date`.
    public func note(_ uri: String, at date: Date = .now) {
        merge([Entry(uri: uri, playedAt: date.timeIntervalSince1970)])
    }

    /// Notes the context of each play Spotify reported.
    public func merge(_ plays: [PlayHistory]) {
        merge(plays.compactMap { play in
            guard let uri = play.context?.uri,
                  let at = PlayHistoryMerger.parseTimestamp(play.played_at) else { return nil }
            return Entry(uri: uri, playedAt: at)
        })
    }

    private func merge(_ new: [Entry]) {
        let candidates = new.filter { Self.isListed($0.uri) }
        guard fileURL != nil, !candidates.isEmpty else { return }
        let merged = Self.normalized(entries + candidates)
        guard merged != entries else { return }
        entries = merged
        save()
    }

    /// Whether the sidebar can list `uri`; nothing else needs a place.
    private static func isListed(_ uri: String) -> Bool {
        uri.hasPrefix("spotify:playlist:") || uri.hasPrefix("spotify:album:")
            || (uri.hasPrefix("spotify:user:") && uri.contains(":playlist:"))
    }

    /// Each context once, at its latest play, newest first.
    private nonisolated static func normalized(_ entries: [Entry]) -> [Entry] {
        var latest: [String: TimeInterval] = [:]
        for entry in entries where entry.playedAt > latest[entry.uri] ?? -.infinity {
            latest[entry.uri] = entry.playedAt
        }
        return latest
            .map { Entry(uri: $0.key, playedAt: $0.value) }
            .sorted { $0.playedAt != $1.playedAt ? $0.playedAt > $1.playedAt : $0.uri < $1.uri }
            .prefix(maxEntries)
            .map { $0 }
    }

    private func save() {
        guard let fileURL else { return }
        if isLoadingAsync {
            needsSaveAfterLoad = true
            return
        }
        let snapshot = entries
        let dir = directory
        if asyncIO {
            ioQueue.async {
                Self.write(snapshot, to: fileURL, directory: dir)
            }
        } else {
            Self.write(snapshot, to: fileURL, directory: dir)
        }
    }

    private nonisolated static func write(_ entries: [Entry], to fileURL: URL, directory: URL) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path(percentEncoded: false))
    }
}

/// The sidebar's single list of playlists and saved albums.
public enum LibraryOrder {
    /// Recently played items first, newest first. The rest keep their own
    /// order (playlists Spotify's, albums newest saved first) and are woven
    /// together evenly: the Web API dates neither a playlist's saving nor
    /// its position, so neither list may jump ahead of the other. Each URI
    /// appears once, at its first place.
    public static func mix(playlists: [String], albums: [String], recent: [String]) -> [String] {
        var listed = Set<String>()
        let playlists = playlists.filter { listed.insert($0).inserted }
        let albums = albums.filter { listed.insert($0).inserted }
        var rank: [String: Int] = [:]
        for (index, uri) in recent.enumerated() where rank[uri] == nil {
            rank[uri] = index
        }
        let played = (playlists + albums)
            .filter { rank[$0] != nil }
            .sorted { rank[$0]! < rank[$1]! }
        let restPlaylists = playlists.filter { rank[$0] == nil }
        let restAlbums = albums.filter { rank[$0] == nil }
        var woven: [String] = []
        woven.reserveCapacity(restPlaylists.count + restAlbums.count)
        var p = 0, a = 0
        while p < restPlaylists.count || a < restAlbums.count {
            // Each item sits at the middle of its share of its own list.
            let playlistKey = p < restPlaylists.count ? (Double(p) + 0.5) / Double(restPlaylists.count) : .infinity
            let albumKey = a < restAlbums.count ? (Double(a) + 0.5) / Double(restAlbums.count) : .infinity
            if playlistKey <= albumKey {
                woven.append(restPlaylists[p])
                p += 1
            } else {
                woven.append(restAlbums[a])
                a += 1
            }
        }
        return played + woven
    }
}
