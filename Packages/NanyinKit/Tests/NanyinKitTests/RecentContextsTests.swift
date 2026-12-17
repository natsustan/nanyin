import Foundation
import Testing
@testable import NanyinKit

@MainActor
struct RecentContextsTests {
    private func makeStore() -> (RecentContextsStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "recent-contexts-\(UUID().uuidString)")
        let store = RecentContextsStore(directory: directory)
        store.load(for: "listener")
        return (store, directory)
    }

    private func play(_ context: String?, at: String) -> PlayHistory {
        PlayHistory(
            track: Track(name: "t", uri: "spotify:track:t", duration_ms: 1000, artists: []),
            played_at: at,
            context: context.map(PlayContext.init(uri:))
        )
    }

    @Test func latestPlayComesFirst() {
        let (store, _) = makeStore()
        store.note("spotify:playlist:a", at: Date(timeIntervalSince1970: 100))
        store.note("spotify:album:b", at: Date(timeIntervalSince1970: 200))
        store.note("spotify:playlist:a", at: Date(timeIntervalSince1970: 300))
        #expect(store.entries.map(\.uri) == ["spotify:playlist:a", "spotify:album:b"])
    }

    @Test func remotePlaysKeepTheirTimes() {
        let (store, _) = makeStore()
        store.note("spotify:playlist:local", at: Date(timeIntervalSince1970: 1_800_000_000))
        store.merge([
            play("spotify:album:newer", at: "2027-01-15T08:00:00Z"),
            play("spotify:album:older", at: "2020-01-01T00:00:00.123Z"),
            play(nil, at: "2027-01-15T09:00:00Z"),
            play("spotify:artist:x", at: "2027-01-15T09:00:00Z"),
            play("spotify:user:me:collection", at: "2027-01-15T09:00:00Z"),
        ])
        #expect(store.entries.map(\.uri) == [
            "spotify:album:newer",
            "spotify:playlist:local",
            "spotify:album:older",
        ])
    }

    @Test func persistsPerAccount() {
        let (store, directory) = makeStore()
        store.note("spotify:album:b")
        let reopened = RecentContextsStore(directory: directory)
        reopened.load(for: "listener")
        #expect(reopened.entries.map(\.uri) == ["spotify:album:b"])
        reopened.load(for: "someone else")
        #expect(reopened.entries.isEmpty)
    }

    @Test func nothingIsKeptWhileSignedOut() {
        let store = RecentContextsStore(directory: FileManager.default.temporaryDirectory)
        store.note("spotify:album:b")
        #expect(store.entries.isEmpty)
    }

    @Test func decodesRecentlyPlayedContext() throws {
        let json = """
        {"track": {"name": "t", "uri": "spotify:track:t", "duration_ms": 1, "artists": []},
         "played_at": "2026-12-01T00:00:00Z",
         "context": {"type": "album", "uri": "spotify:album:a", "href": null}}
        """
        let play = try JSONDecoder().decode(PlayHistory.self, from: Data(json.utf8))
        #expect(play.context?.uri == "spotify:album:a")
    }

    @Test func playedItemsLeadThenListsInterleave() {
        let order = LibraryOrder.mix(
            playlists: ["p1", "p2", "p3", "p4"],
            albums: ["a1", "a2"],
            recent: ["a2", "x", "p3"]
        )
        #expect(order == ["a2", "p3", "p1", "p2", "a1", "p4"])
    }

    @Test func mixKeepsEveryItemOnce() {
        let order = LibraryOrder.mix(playlists: ["p1"], albums: ["a1", "a2", "a3"], recent: [])
        #expect(order == ["a1", "p1", "a2", "a3"])
        #expect(LibraryOrder.mix(playlists: [], albums: [], recent: ["p"]).isEmpty)
        #expect(LibraryOrder.mix(playlists: ["p1", "p1"], albums: ["a1", "a1", "p1"], recent: ["a1"]) == ["a1", "p1"])
    }

    @Test func loadAsyncPreservesDiskEntriesWhenNotingDuringLoad() async {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "recent-contexts-async-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let seed = RecentContextsStore(directory: directory)
        seed.load(for: "listener")
        seed.note("spotify:playlist:old", at: Date(timeIntervalSince1970: 100))

        let asyncStore = RecentContextsStore(directory: directory, asyncIO: true)
        asyncStore.loadAsync(for: "listener")
        asyncStore.note("spotify:album:new", at: Date(timeIntervalSince1970: 200))
        await asyncStore.flushIO()
        try? await Task.sleep(for: .milliseconds(30))
        await asyncStore.flushIO()

        #expect(asyncStore.entries.map(\.uri) == ["spotify:album:new", "spotify:playlist:old"])

        let verified = RecentContextsStore(directory: directory)
        verified.load(for: "listener")
        #expect(verified.entries.map(\.uri) == ["spotify:album:new", "spotify:playlist:old"])
    }
}
