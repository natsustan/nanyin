import AppKit
import ImageIO
import NanyinKit

/// Cover art, downsampled and pre-decoded off the main actor, kept in a
/// byte-bounded memory cache shared by every view and Now Playing.
/// Downloads go through `URLCache.nanyin` and the app's configured `HTTPTransport`.
@MainActor
final class ImageLoader {
    static let shared = ImageLoader()

    var transport: HTTPTransport = .shared
    private let cache = NSCache<NSString, NSImage>()
    private let pipeline = ImageFetchPipeline(maxConcurrent: 8)

    private static let buckets = [96, 192, 384, 640]

    private init() {
        cache.countLimit = 500
        // A guest's covers count as memory of its host.
        cache.totalCostLimit = (Bundle.isStandalone ? 128 : 64) << 20
    }

    func cached(_ url: URL, maxPixelSize: Int = 640) -> NSImage? {
        let bucket = Self.bucket(for: maxPixelSize)
        if let exact = cache.object(forKey: Self.cacheKey(url, bucket: bucket)) {
            return exact
        }
        // Reuse an already-decoded larger variant rather than fetching again.
        for larger in Self.buckets where larger > bucket {
            if let hit = cache.object(forKey: Self.cacheKey(url, bucket: larger)) {
                return hit
            }
        }
        return nil
    }

    func clearMemoryCache() {
        cache.removeAllObjects()
    }

    /// The image at `url` downsampled to fit `maxPixelSize`; concurrent requests
    /// share one download, and cancelling every waiter cancels the underlying fetch.
    func image(_ url: URL, maxPixelSize: Int = 640) async -> NSImage? {
        if let hit = cached(url, maxPixelSize: maxPixelSize) { return hit }
        let bucket = Self.bucket(for: maxPixelSize)
        let transport = self.transport
        guard let decoded = await pipeline.fetch(url: url, maxPixelSize: bucket, transport: transport) else {
            return nil
        }
        let image = NSImage(
            cgImage: decoded.cgImage,
            size: NSSize(width: decoded.cgImage.width, height: decoded.cgImage.height)
        )
        cache.setObject(image, forKey: Self.cacheKey(url, bucket: bucket), cost: decoded.cost)
        return image
    }

    private static func bucket(for maxPixelSize: Int) -> Int {
        for candidate in buckets where maxPixelSize <= candidate {
            return candidate
        }
        return buckets.last ?? 640
    }

    private static func cacheKey(_ url: URL, bucket: Int) -> NSString {
        "\(url.absoluteString)#\(bucket)" as NSString
    }
}

private struct DecodedImage: Sendable {
    let cgImage: CGImage
    let cost: Int
}

/// Coordinates bounded-concurrency downloads, off-main-actor ImageIO downsampling,
/// in-flight request coalescing, and reference-counted cancellation.
private actor ImageFetchPipeline {
    private struct Key: Hashable, Sendable {
        let url: URL
        let maxPixelSize: Int
    }

    private struct InFlight {
        let id = UUID()
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<DecodedImage?, Never>] = [:]
    }

    private let maxConcurrent: Int
    private var active = 0
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var inFlight: [Key: InFlight] = [:]

    init(maxConcurrent: Int) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func fetch(url: URL, maxPixelSize: Int, transport: HTTPTransport) async -> DecodedImage? {
        guard !Task.isCancelled else { return nil }
        let key = Key(url: url, maxPixelSize: maxPixelSize)
        let waiterID = UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                if var existing = inFlight[key] {
                    existing.waiters[waiterID] = continuation
                    inFlight[key] = existing
                } else {
                    var entry = InFlight()
                    let taskID = entry.id
                    entry.waiters[waiterID] = continuation
                    let task = Task(priority: .utility) { [weak self] in
                        let result = await self?.runFetch(url: url, maxPixelSize: maxPixelSize, transport: transport)
                        await self?.complete(key: key, taskID: taskID, result: result)
                    }
                    entry.task = task
                    inFlight[key] = entry
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(key: key, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(key: Key, waiterID: UUID) {
        guard var entry = inFlight[key],
              let continuation = entry.waiters.removeValue(forKey: waiterID)
        else { return }
        if entry.waiters.isEmpty {
            inFlight.removeValue(forKey: key)
            entry.task?.cancel()
        } else {
            inFlight[key] = entry
        }
        continuation.resume(returning: nil)
    }

    private func complete(key: Key, taskID: UUID, result: DecodedImage?) {
        guard inFlight[key]?.id == taskID,
              let entry = inFlight.removeValue(forKey: key)
        else { return }
        for continuation in entry.waiters.values {
            continuation.resume(returning: result)
        }
    }

    private func runFetch(url: URL, maxPixelSize: Int, transport: HTTPTransport) async -> DecodedImage? {
        guard await acquireSlot() else { return nil }
        defer { releaseSlot() }
        guard !Task.isCancelled,
              let session = try? transport.currentSession(),
              let (data, _) = try? await session.data(from: url),
              !Task.isCancelled
        else { return nil }
        // Run ImageIO downsampling off the actor executor so concurrent downloads
        // decode in parallel without stalling `fetch`/`cancelWaiter` bookkeeping.
        return await Task.detached(priority: .utility) {
            Self.decode(data, maxPixelSize: maxPixelSize)
        }.value
    }

    private func acquireSlot() async -> Bool {
        if Task.isCancelled { return false }
        if active < maxConcurrent {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if active < maxConcurrent {
                    active += 1
                    continuation.resume(returning: true)
                    return
                }
                slotWaiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(id: id) }
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseSlot() {
        while !slotWaiters.isEmpty {
            let next = slotWaiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }

    private nonisolated static func decode(_ data: Data, maxPixelSize: Int) -> DecodedImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        let cost = max(1, cgImage.bytesPerRow * cgImage.height)
        return DecodedImage(cgImage: cgImage, cost: cost)
    }
}
