import Foundation
import Synchronization

public enum WebAPIError: Error, Equatable, LocalizedError {
    /// Spotify asked to wait. Nothing is sent before `until`.
    case rateLimited(until: Date)
    case signedOut
    case http(Int, String)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .rateLimited(let until):
            "Spotify asked Nanyin to slow down. Try again \(until.formatted(.relative(presentation: .named)))."
        case .signedOut: "Not signed in to Spotify."
        case .http(let status, let message): "Spotify answered \(status)\(message.isEmpty ? "" : ": \(message)")."
        case .decoding(let detail): "Unexpected answer from Spotify (\(detail))."
        }
    }
}

/// Remembers a `Retry-After` hold across launches: relaunching must not be a
/// way around it.
public protocol CooldownStore: Sendable {
    func load() -> Date?
    func save(_ until: Date?)
}

public struct DefaultsCooldownStore: CooldownStore, @unchecked Sendable {
    let defaults: UserDefaults
    let key: String

    public init(defaults: UserDefaults = .standard, key: String = "WebAPICooldownUntil") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> Date? { defaults.object(forKey: key) as? Date }
    public func save(_ until: Date?) { defaults.set(until, forKey: key) }
}

/// The Spotify Web API over the listener's own app.
///
/// Traffic rules: at most `maxConcurrent` requests in flight; a 429 stops
/// every request until its `Retry-After` has passed (never replayed
/// automatically); a 401 renews the token once and retries once.
public actor SpotifyWebAPI {
    public static let baseURL = URL(string: "https://api.spotify.com/v1")!
    /// Spotify sometimes sends hours. Respect it, but a value beyond a day is
    /// treated as a day so a bad header cannot lock the app forever.
    static let longestCooldown: TimeInterval = 24 * 3600

    private let auth: WebAPIAuth
    private let transport: HTTPTransport
    private let cooldownStore: any CooldownStore
    private let maxConcurrent: Int
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var acceptLanguage: String
    private var inFlight = 0
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var cooldownUntil: Date?
    private let suspended = Mutex(false)

    public init(
        auth: WebAPIAuth,
        session: URLSession = .shared,
        cooldownStore: any CooldownStore = DefaultsCooldownStore(),
        maxConcurrent: Int = 4,
        acceptLanguage: String = MetadataLanguage.system.acceptLanguageHeader()
    ) {
        self.init(
            auth: auth,
            transport: HTTPTransport(session: session),
            cooldownStore: cooldownStore,
            maxConcurrent: maxConcurrent,
            acceptLanguage: acceptLanguage
        )
    }

    public init(
        auth: WebAPIAuth,
        transport: HTTPTransport,
        cooldownStore: any CooldownStore = DefaultsCooldownStore(),
        maxConcurrent: Int = 4,
        acceptLanguage: String = MetadataLanguage.system.acceptLanguageHeader()
    ) {
        self.auth = auth
        self.transport = transport
        self.cooldownStore = cooldownStore
        self.maxConcurrent = maxConcurrent
        self.acceptLanguage = acceptLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        cooldownUntil = cooldownStore.load()
    }

    public func setAcceptLanguage(_ value: String) {
        acceptLanguage = value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// While it is suspended, no request begins, whoever asks: they fail as if
    /// they were cancelled. Takes effect before this returns, because another
    /// copy of Nanyin may go on right after it. What is on its way still arrives.
    public nonisolated func setSuspended(_ isSuspended: Bool) {
        suspended.withLock { $0 = isSuspended }
    }

    private func checkSuspension() throws {
        if suspended.withLock({ $0 }) { throw CancellationError() }
    }

    public var cooldown: Date? {
        guard let cooldownUntil, cooldownUntil > .now else { return nil }
        return cooldownUntil
    }

    public func get<T: Decodable & Sendable>(
        _ path: String,
        query: [String: String] = [:],
        as type: T.Type = T.self
    ) async throws -> T {
        let data = try await send("GET", path, query: query, body: nil)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw WebAPIError.decoding("\(path): \(error)")
        }
    }

    @discardableResult
    public func send(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        body: (any Encodable & Sendable)? = nil
    ) async throws -> Data {
        var request = URLRequest(url: Self.url(path, query: query), timeoutInterval: 20)
        request.httpMethod = method
        if let body {
            request.httpBody = try encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try checkSuspension()
        if let cooldown { throw WebAPIError.rateLimited(until: cooldown) }
        try await enterSlot()
        defer { leaveSlot() }
        try Task.checkCancellation()
        try checkSuspension()
        if let cooldown { throw WebAPIError.rateLimited(until: cooldown) }

        var token = try await accessToken()
        var (data, response) = try await perform(request, token: token)
        if response.statusCode == 401 {
            try checkSuspension()
            token = try await auth.tokenAfterRejection(of: token)
            (data, response) = try await perform(request, token: token)
        }
        switch response.statusCode {
        case 200 ..< 300:
            return data
        case 429:
            let until = Date.now.addingTimeInterval(Self.retryAfter(response))
            if until > (cooldownUntil ?? .distantPast) {
                cooldownUntil = until
                cooldownStore.save(until)
            }
            throw WebAPIError.rateLimited(until: until)
        default:
            throw WebAPIError.http(response.statusCode, Self.message(in: data))
        }
    }

    /// At most `maxConcurrent` requests in flight, first come first served.
    /// Cancelled tasks leave the queue at once instead of blocking active callers.
    private func enterSlot() async throws {
        try Task.checkCancellation()
        if inFlight < maxConcurrent {
            inFlight += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if inFlight < maxConcurrent {
                    inFlight += 1
                    continuation.resume()
                    return
                }
                waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiting.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func leaveSlot() {
        if waiting.isEmpty {
            inFlight -= 1
        } else {
            waiting.removeFirst().continuation.resume()
        }
    }

    private func accessToken() async throws -> String {
        do {
            return try await auth.accessToken()
        } catch WebAPIAuth.Failure.signedOut {
            throw WebAPIError.signedOut
        }
    }

    private func perform(_ request: URLRequest, token: String) async throws -> (Data, HTTPURLResponse) {
        // Renewing the token may have taken a while.
        try checkSuspension()
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if !acceptLanguage.isEmpty {
            request.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        }
        let session = try transport.currentSession()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WebAPIError.http(0, "no HTTP response")
        }
        return (data, http)
    }

    static func url(_ path: String, query: [String: String]) -> URL {
        var components = URLComponents(
            url: baseURL.appending(path: path.hasPrefix("/") ? String(path.dropFirst()) : path),
            resolvingAgainstBaseURL: false
        )!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return components.url!
    }

    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval {
        let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) ?? 30
        return min(max(seconds, 1), longestCooldown)
    }

    static func message(in data: Data) -> String {
        struct Body: Decodable {
            struct Inner: Decodable { let message: String? }
            let error: Inner?
        }
        return (try? JSONDecoder().decode(Body.self, from: data))?.error?.message ?? ""
    }
}
