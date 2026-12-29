import Foundation
import NanyinCore

/// The Rust core, seen from Swift. One per process; `PlaybackSession` is
/// its only user.
///
/// Every `connect` starts a new generation. Events are delivered on the main
/// queue in order, and any that belong to an older generation are dropped,
/// so a replaced session can never update the interface. Requests are
/// awaited here; a new generation or the session's end fails those pending.
@MainActor
final class PlaybackEngine {
    static let shared = PlaybackEngine()

    var onEvent: (CoreEvent) -> Void = { _ in }
    private var generation: UInt64 = 0
    private let encoder = JSONEncoder()
    private var pending: [UInt64: Pending] = [:]
    private var lastRequest: UInt64 = 0

    private struct Pending {
        let resume: (Result<Data, any Error>) -> Void
        let timeout: Task<Void, Never>
    }

    struct RequestError: LocalizedError {
        let errorDescription: String?
    }

    private init() {
        Self.logURL.path.withCString { nanyin_init(receiveCoreEvent, nil, $0) }
    }

    /// `~/Library/Logs/<app name>/core.log`, rotated by the core at 5 MB.
    static var logURL: URL {
        let name = Bundle.nanyin.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Nanyin"
        return URL.libraryDirectory.appending(path: "Logs").appending(path: name).appending(path: "core.log")
    }

    func connect(_ config: CoreConfig) {
        failPending()
        guard let json = try? String(decoding: encoder.encode(config), as: UTF8.self) else { return }
        generation = json.withCString { nanyin_connect($0) }
    }

    /// Returns false when there is no session to take the command.
    func send(_ command: CoreCommand) -> Bool {
        guard let json = try? String(decoding: encoder.encode(command), as: UTF8.self) else { return false }
        return json.withCString { nanyin_command($0) } == 0
    }

    /// Plays through the output device of this Core Audio name, or the
    /// system default for nil. Needs no session and holds for later ones.
    func setOutput(deviceName: String?) {
        if let deviceName {
            deviceName.withCString { nanyin_set_output($0) }
        } else {
            nanyin_set_output(nil)
        }
    }

    func disconnect() {
        generation = 0
        failPending()
        nanyin_disconnect()
    }

    /// Asks the core and waits for its answer, decoded as `T` off the main actor.
    func request<T: Decodable & Sendable>(_ ask: CoreAsk, timeout: Duration = .seconds(45)) async throws -> T {
        lastRequest += 1
        let request = lastRequest
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            pending[request] = Pending(
                resume: { continuation.resume(with: $0) },
                timeout: Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled else { return }
                    self?.finish(request, .failure(RequestError(errorDescription: "Spotify did not answer in time.")))
                })
            let sent = (try? encoder.encode(CoreRequest(request: request, ask: ask)))
                .map { String(decoding: $0, as: UTF8.self).withCString { nanyin_request($0) } == 0 } ?? false
            if !sent {
                finish(request, .failure(RequestError(errorDescription: "Playback is not connected.")))
            }
        }
        let reply: CoreReply<T> = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(CoreReply<T>.self, from: data)
        }.value
        guard let ok = reply.ok else { throw RequestError(errorDescription: reply.error ?? "Spotify gave no answer.") }
        return ok
    }

    private func finish(_ request: UInt64, _ result: Result<Data, any Error>) {
        guard let entry = pending.removeValue(forKey: request) else { return }
        entry.timeout.cancel()
        entry.resume(result)
    }

    private func failPending() {
        for request in pending.keys {
            finish(request, .failure(RequestError(errorDescription: "The connection to Spotify was reset.")))
        }
    }

    fileprivate func receiveReply(_ eventGeneration: UInt64, _ request: UInt64, _ data: Data) {
        guard eventGeneration == generation, generation != 0 else { return }
        finish(request, .success(data))
    }

    fileprivate func receiveEvent(_ eventGeneration: UInt64, _ event: CoreEvent) {
        guard eventGeneration == generation, generation != 0 else { return }
        if case .sessionEnded = event { failPending() }
        onEvent(event)
    }
}

/// Serial background queue for decoding pushed core events off the main actor
/// while strictly preserving callback arrival order across Rust worker threads.
private let coreEventDecodeQueue = DispatchQueue(label: "com.cosmoss.nanyin.core-events", qos: .userInitiated)

/// The core's event callback. Rust calls it on its own worker threads, so it
/// must not be isolated to the main actor: a closure written inside
/// `PlaybackEngine` would inherit `@MainActor`, and Swift 6 checks that
/// isolation on entry (in Release the failed check traps).
private func receiveCoreEvent(
    _: UnsafeMutableRawPointer?,
    generation: UInt64,
    replyRequest: UInt64,
    json: UnsafePointer<UInt8>?,
    len: Int
) {
    guard let json, len > 0 else { return }
    let data = Data(bytes: json, count: len)
    if replyRequest != 0 {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { PlaybackEngine.shared.receiveReply(generation, replyRequest, data) }
        }
        return
    }
    coreEventDecodeQueue.async {
        do {
            let event = try JSONDecoder().decode(CoreEvent.self, from: data)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { PlaybackEngine.shared.receiveEvent(generation, event) }
            }
        } catch {
            let text = String(decoding: data, as: UTF8.self)
            NSLog("Nanyin: undecodable core event %@", text)
        }
    }
}

private struct CoreRequest: Encodable {
    let request: UInt64
    let ask: CoreAsk

    private enum Key: CodingKey { case request }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(request, forKey: .request)
        try ask.encode(to: encoder)
    }
}

private struct CoreReply<T: Decodable & Sendable>: Decodable, Sendable {
    let ok: T?
    let error: String?
}
