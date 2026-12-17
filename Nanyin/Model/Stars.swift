import Foundation
import NanyinKit
import Observation

/// Which tracks the listener has starred (saved to Liked Songs). Asking
/// about an unknown track looks it up soon, batched with the other tracks
/// drawn meanwhile; a toggle shows at once and reverts if Spotify refuses.
@MainActor
@Observable
final class Stars {
    /// Bumped whenever any answer changes, so tables know to redraw stars.
    private(set) var version = 0
    @ObservationIgnored private var known: [String: Bool] = [:]
    /// Asked about since the last lookup, oldest first.
    @ObservationIgnored private var wanted: [String] = []
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var generation = 0
    /// Tracks a poller has had looked up once already (`isStarredAskingOnce`).
    @ObservationIgnored private var askedOnce: Set<String> = []
    private let api: SpotifyWebAPI

    /// The contains endpoint's batch limit.
    private static let batch = 40

    init(api: SpotifyWebAPI) {
        self.api = api
    }

    /// The answer if known; otherwise nil, and the answer is on its way.
    func isStarred(_ uri: String) -> Bool? {
        if let answer = known[uri] { return answer }
        want(uri)
        return nil
    }

    /// Like `isStarred`, but looks a track up at most once however often it
    /// is asked, for callers that poll (scripts): a failing lookup is not
    /// retried every poll.
    func isStarredAskingOnce(_ uri: String) -> Bool? {
        if let answer = known[uri] { return answer }
        if askedOnce.insert(uri).inserted { want(uri) }
        return nil
    }

    /// Records answers that came with other data (Liked Songs rows).
    func learn(_ uris: [String], starred: Bool) {
        for uri in uris { known[uri] = starred }
        version += 1
    }

    func toggle(_ uri: String) {
        set(uri, starred: !(known[uri] ?? false))
    }

    /// Always asks Spotify, even when the answer looks known already: it may
    /// have changed on another device since. Shows the change at once; the
    /// returned task answers whether Spotify took it (false: reverted).
    @discardableResult
    func set(_ uri: String, starred: Bool) -> Task<Bool, Never> {
        let previous = known[uri]
        known[uri] = starred
        version += 1
        return Task {
            do {
                if starred { try await api.save([uri]) } else { try await api.remove([uri]) }
                return true
            } catch {
                known[uri] = previous
                version += 1
                return false
            }
        }
    }

    func reset() {
        generation &+= 1
        debounceTask?.cancel()
        debounceTask = nil
        for task in inFlightTasks.values { task.cancel() }
        inFlightTasks.removeAll()
        known = [:]
        askedOnce = []
        wanted = []
        pending = []
        version += 1
    }

    /// Waits for scrolling to settle, then asks only about the tracks drawn
    /// last (what is on screen); in-flight lookups are kept alive so continued
    /// scrolling never cancels requests already on the wire.
    private func want(_ uri: String) {
        guard uri.hasPrefix("spotify:track:"), pending.insert(uri).inserted else { return }
        wanted.append(uri)
        debounceTask?.cancel()
        let gen = generation
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            let uris = Array(self.wanted.suffix(Self.batch * 2))
            self.pending.subtract(self.wanted.dropLast(uris.count))
            self.wanted = []
            guard !uris.isEmpty else { return }
            let id = UUID()
            let task = Task { [weak self] in
                await self?.lookUp(uris, generation: gen)
                if let self, self.generation == gen {
                    self.inFlightTasks.removeValue(forKey: id)
                }
            }
            self.inFlightTasks[id] = task
        }
    }

    private func lookUp(_ uris: [String], generation gen: Int) async {
        defer {
            if self.generation == gen {
                pending.subtract(uris)
            }
        }
        for start in stride(from: 0, to: uris.count, by: Self.batch) {
            guard !Task.isCancelled, self.generation == gen else { return }
            let batch = Array(uris[start ..< min(start + Self.batch, uris.count)])
            let answers = try? await api.libraryContains(batch)
            guard !Task.isCancelled, self.generation == gen else { return }
            if let answers, answers.count == batch.count {
                for (uri, starred) in zip(batch, answers) where known[uri] == nil {
                    known[uri] = starred
                }
                version += 1
            }
        }
    }
}
