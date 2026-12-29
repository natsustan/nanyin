import AppKit
import Foundation
import Observation

/// A lock that only one process can hold. The kernel drops it with the process,
/// however that ends, so there is never a stale one.
final class ProcessLock {
    private let url: URL
    private var file: Int32 = -1

    init(url: URL) { self.url = url }

    deinit { release() }

    var isHeld: Bool { file >= 0 }

    /// False only if someone else holds it. A disk that cannot keep the file is
    /// no reason to refuse to play music.
    func acquire() -> Bool {
        if isHeld { return true }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Never inherited: a helper that the host starts may outlive it, and
        // would go on holding the lock.
        let opened = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard opened >= 0 else { return true }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            let isTaken = errno == EWOULDBLOCK
            close(opened)
            return !isTaken
        }
        file = opened
        let owner = Array("\(getpid())\n".utf8)
        ftruncate(opened, 0)
        _ = pwrite(opened, owner, owner.count, 0)
        return true
    }

    func release() {
        guard isHeld else { return }
        close(file)
        file = -1
    }

    /// Who wrote its number last: the holder, as long as the lock is held.
    var owner: pid_t? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

/// The one place at Spotify that all copies of Nanyin share: the app itself and
/// the one inside Lody X. Two at once would be two sessions of one account that
/// play over each other. Whoever comes second waits until the listener asks for
/// the place, and whoever has it then gives it up.
@MainActor
@Observable
public final class SpotifySeat {
    /// Another process that has the place.
    public struct Holder: Equatable, Sendable {
        public let pid: pid_t
        /// Nil for one that macOS does not know as an app, or not yet.
        public let name: String?
        /// Nanyin itself, which quits when it gives up the place. A host goes on.
        public let isNanyin: Bool

        public init(pid: pid_t, name: String?, isNanyin: Bool) {
            self.pid = pid
            self.name = name
            self.isNanyin = isNanyin
        }
    }

    /// Nil while the place is ours.
    public private(set) var holder: Holder?
    public private(set) var isTakingOver = false
    public private(set) var problem: String?
    @ObservationIgnored public var onGained: () -> Void = {}
    /// Has to end the session at once: someone else begins one next.
    @ObservationIgnored public var onLost: () -> Void = {}

    @ObservationIgnored private let lock: ProcessLock
    @ObservationIgnored private let request: Notification.Name
    @ObservationIgnored private let requester = UUID().uuidString
    @ObservationIgnored private let others: @MainActor () -> [Holder]
    @ObservationIgnored private let describe: @MainActor (pid_t) -> Holder?
    @ObservationIgnored private let quit: @MainActor (pid_t) -> Void
    @ObservationIgnored private let patience: Duration
    @ObservationIgnored private var hasLeft = false
    @ObservationIgnored private nonisolated(unsafe) var observer: (any NSObjectProtocol)?

    /// - Parameters:
    ///   - name: Copies with the same one share a place.
    ///   - others: Running copies that may not know about the lock, because
    ///     they are older than it.
    public init(
        name: String,
        folder: URL = .applicationSupportDirectory.appending(path: "com.cosmoss.nanyin"),
        others: @escaping @MainActor () -> [Holder] = { [] },
        describe: @escaping @MainActor (pid_t) -> Holder? = SpotifySeat.runningApplication,
        quit: @escaping @MainActor (pid_t) -> Void = { NSRunningApplication(processIdentifier: $0)?.terminate() },
        patience: Duration = .seconds(6)
    ) {
        lock = ProcessLock(url: folder.appending(path: "\(name).lock"))
        request = Notification.Name("com.cosmoss.nanyin.\(name).request")
        self.others = others
        self.describe = describe
        self.quit = quit
        self.patience = patience
        observer = DistributedNotificationCenter.default().addObserver(forName: request, object: nil, queue: .main) { [weak self] note in
            let from = note.object as? String
            MainActor.assumeIsolated { self?.giveUp(to: from) }
        }
        take()
    }

    deinit { observer.map(DistributedNotificationCenter.default().removeObserver) }

    public var isOurs: Bool { holder == nil }

    /// Gives up the place for good, for a copy that ends before its process does.
    public func leave() {
        hasLeft = true
        observer.map(DistributedNotificationCenter.default().removeObserver)
        observer = nil
        guard isOurs else { return }
        holder = Holder(pid: 0, name: nil, isNanyin: false)
        onLost()
        lock.release()
    }

    /// Only on a click: it ends what plays elsewhere.
    public func takeOver() async {
        guard !isOurs, !isTakingOver, !hasLeft else { return }
        isTakingOver = true
        problem = nil
        defer { isTakingOver = false }
        let deadline = ContinuousClock.now + patience
        var asked: Set<pid_t> = []
        while !take() {
            guard !hasLeft else { return }
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                problem = "\(holder?.name ?? "The other app") is still using Spotify. Quit it, then try again."
                return
            }
            // Behind the first one there may be another.
            if let holder, asked.insert(holder.pid).inserted {
                if holder.isNanyin {
                    quit(holder.pid)
                } else {
                    // At once, because macOS holds these back from apps that are not in front.
                    DistributedNotificationCenter.default().postNotificationName(
                        request, object: requester, userInfo: nil, deliverImmediately: true)
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        onGained()
    }

    @discardableResult
    private func take() -> Bool {
        if hasLeft { return false }
        if let other = others().first {
            holder = other
        } else if lock.acquire() {
            holder = nil
        } else {
            holder = lock.owner.flatMap(describe) ?? Holder(pid: lock.owner ?? 0, name: nil, isNanyin: false)
        }
        return isOurs
    }

    private func giveUp(to other: String?) {
        guard other != requester, isOurs else { return }
        // Until it has the lock and says who it is.
        holder = Holder(pid: 0, name: nil, isNanyin: false)
        onLost()
        lock.release()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !isOurs, !isTakingOver, let owner = lock.owner, let known = describe(owner) else { return }
            holder = known
        }
    }

    public static func runningApplication(_ pid: pid_t) -> Holder? {
        NSRunningApplication(processIdentifier: pid).map(Holder.init)
    }

    /// Running copies of Nanyin.app other than this process.
    public static func runningNanyins() -> [Holder] {
        nanyins.flatMap(NSRunningApplication.runningApplications(withBundleIdentifier:))
            .filter { !$0.isTerminated && $0.processIdentifier != getpid() }
            .map(Holder.init)
    }

    fileprivate static let nanyins = ["com.cosmoss.nanyin", "com.cosmoss.nanyin.dev"]
}

private extension SpotifySeat.Holder {
    @MainActor init(_ app: NSRunningApplication) {
        self.init(
            pid: app.processIdentifier,
            name: app.localizedName,
            isNanyin: app.bundleIdentifier.map(SpotifySeat.nanyins.contains) ?? false)
    }
}
