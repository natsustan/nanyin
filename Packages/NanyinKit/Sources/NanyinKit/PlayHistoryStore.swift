import CryptoKit
import Foundation

/// Merges local playback history with Spotify's `/me/player/recently-played`.
///
/// Spotify does not record playback from librespot clients. Nanyin records
/// local plays once a track has been listened to long enough, and merges them
/// with Spotify's remote history (from phones, web, speakers) without showing
/// the same listen twice.
public enum PlayHistoryMerger {
    /// A play counts after 30 seconds, or halfway through a shorter track,
    /// always requiring at least 1 second.
    public static func countsAfter(durationMs: Int) -> TimeInterval {
        let half = Double(max(durationMs, 0)) / 2000.0
        return max(1.0, min(30.0, half))
    }

    /// Window around a local play within which a remote report of the same
    /// track is considered the same listen (Spotify dates a play at its end,
    /// so a remote report may also follow by up to the track's length).
    private static let samePlayMargin: TimeInterval = 60

    /// Merges local and remote plays, newest first.
    ///
    /// A play reported by both sources within the duplicate window appears once.
    /// Separate plays from the same source remain separate entries. Entries
    /// with unparseable timestamps sort to the end.
    public static func merge(local: [PlayHistory], remote: [PlayHistory]) -> [PlayHistory] {
        var unmatched: [String: [TimeInterval]] = [:]
        var out: [(time: TimeInterval?, play: PlayHistory)] = []
        out.reserveCapacity(local.count + remote.count)

        for play in local {
            let at = parseTimestamp(play.played_at)
            if let at {
                unmatched[play.track.uri, default: []].append(at)
            }
            out.append((at, play))
        }

        // Pair remote reports oldest-first with the earliest matching local play
        // so back-to-back listens of the same song match in order.
        let reports = remote
            .map { (time: parseTimestamp($0.played_at), play: $0) }
            .sorted { ($0.time ?? -.infinity) < ($1.time ?? -.infinity) }

        for (at, play) in reports {
            let lag = Double(max(play.track.duration_ms, 0)) / 1000.0 + samePlayMargin
            if let at,
               var times = unmatched[play.track.uri],
               let matchIndex = times.enumerated()
                   .filter({ _, held in
                       let delta = at - held
                       return delta >= -samePlayMargin && delta <= lag
                   })
                   .min(by: { $0.element < $1.element })?
                   .offset {
                times.remove(at: matchIndex)
                unmatched[play.track.uri] = times
                continue
            }
            out.append((at, play))
        }

        out.sort { lhs, rhs in
            switch (lhs.time, rhs.time) {
            case let (a?, b?): a > b
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): false
            }
        }
        return out.map(\.play)
    }

    private static let parserLock = NSLock()
    private nonisolated(unsafe) static let isoWithFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private nonisolated(unsafe) static let isoWithoutFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func formatTimestamp(_ date: Date) -> String {
        parserLock.withLock { isoWithoutFractional.string(from: date) }
    }

    public static func parseTimestamp(_ text: String) -> TimeInterval? {
        parserLock.withLock {
            if let date = isoWithFractional.date(from: text) {
                return date.timeIntervalSince1970
            }
            if let date = isoWithoutFractional.date(from: text) {
                return date.timeIntervalSince1970
            }
            return nil
        }
    }
}

/// Per-account local play history stored as JSON with owner-only permissions.
@MainActor
public final class PlayHistoryStore {
    public nonisolated static let maxEntries = 500

    public private(set) var plays: [PlayHistory] = []
    private let directory: URL
    private let asyncIO: Bool
    private var fileURL: URL?
    private var loadGeneration = 0
    private var isLoadingAsync = false
    private var needsSaveAfterLoad = false
    private let ioQueue = DispatchQueue(label: "com.cosmoss.nanyin.history-io", qos: .utility)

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
        return "history-\(digest).json"
    }

    public func load(for accountID: String) {
        loadGeneration += 1
        isLoadingAsync = false
        needsSaveAfterLoad = false
        let url = directory.appending(path: Self.filename(for: accountID))
        fileURL = url
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([PlayHistory].self, from: data)
        else {
            plays = []
            return
        }
        plays = Array(decoded.prefix(Self.maxEntries))
    }

    /// Loads persisted history off the main actor so app launch never blocks on disk I/O.
    /// Defers writes triggered while loading until the disk snapshot is merged.
    public func loadAsync(for accountID: String) {
        loadGeneration += 1
        let gen = loadGeneration
        isLoadingAsync = true
        needsSaveAfterLoad = false
        let url = directory.appending(path: Self.filename(for: accountID))
        fileURL = url
        plays = []
        ioQueue.async { [weak self] in
            let decoded: [PlayHistory]
            if let data = try? Data(contentsOf: url),
               let items = try? JSONDecoder().decode([PlayHistory].self, from: data)
            {
                decoded = Array(items.prefix(Self.maxEntries))
            } else {
                decoded = []
            }
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.isLoadingAsync = false
                if self.plays.isEmpty {
                    self.plays = decoded
                } else if !decoded.isEmpty {
                    self.plays = Array((self.plays + decoded).prefix(Self.maxEntries))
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
        plays = []
    }

    public func record(_ track: Track, at date: Date = .now) {
        guard fileURL != nil else { return }
        let entry = PlayHistory(track: track, played_at: PlayHistoryMerger.formatTimestamp(date))
        plays.insert(entry, at: 0)
        if plays.count > Self.maxEntries {
            plays.removeSubrange(Self.maxEntries ..< plays.count)
        }
        save()
    }

    /// Waits for all queued background I/O to complete (used in tests).
    public func flushIO() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            ioQueue.async { continuation.resume() }
        }
    }

    private func save() {
        guard let fileURL else { return }
        if isLoadingAsync {
            needsSaveAfterLoad = true
            return
        }
        let snapshot = plays
        let dir = directory
        if asyncIO {
            ioQueue.async {
                Self.write(snapshot, to: fileURL, directory: dir)
            }
        } else {
            Self.write(snapshot, to: fileURL, directory: dir)
        }
    }

    private nonisolated static func write(_ entries: [PlayHistory], to fileURL: URL, directory: URL) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path(percentEncoded: false))
    }
}
