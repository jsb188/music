import Foundation
import Testing
@testable import MusicCore

struct LibraryMembershipTests {
    private func seed(_ store: LibraryStore) async throws {
        let tracks = [
            Track(id: "title", path: "/music/title.m4a", title: "Needle title", artist: "Other", album: "Other"),
            Track(id: "artist", path: "/music/artist.m4a", title: "Artist track", artist: "Needle artist", album: "Other"),
            Track(id: "album", path: "/music/album.m4a", title: "Album track", artist: "Other", album: "Needle album"),
            Track(id: "unavailable", path: "/music/missing.m4a", title: "Needle missing", artist: "Needle artist", isAvailable: false)
        ]
        try await store.importBatch(tracks.map {
            ScannedTrack(track: $0, fingerprint: FileFingerprint(path: $0.path, fileIdentity: $0.id, size: 1, modified: 1))
        }, root: "/music", generation: "seed")
    }

    @Test func membershipMatchesScopedSearchAndRankedFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMembershipSearch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store)
        #expect(try await store.containsTrack(id: "title"))
        #expect(try await store.containsTrack(id: "missing") == false)
        #expect(try await store.containsTrack(id: "' OR 1=1 --") == false)
        #expect(try await store.containsTrack(id: "unavailable") == false)
        for (scope, expected) in [(SearchScope.title, "title"), (.artist, "artist"), (.album, "album")] {
            let query = LibraryQuery(search: " \nNeEdLe\t ", searchScope: scope)
            for id in ["title", "artist", "album"] {
                #expect(try await store.containsTrack(id: id, query: query) == (id == expected))
            }
        }
        var query = LibraryQuery(search: "needle", searchScope: .artist, sort: .mostPlayed, ascending: false, mostPlayedIDs: ["title", "artist", "unavailable"])
        #expect(try await store.containsTrack(id: "artist", query: query))
        #expect(try await store.containsTrack(id: "title", query: query) == false)
        #expect(try await store.containsTrack(id: "unavailable", query: query) == false)
        query.mostPlayedIDs = ["title"]
        #expect(try await store.containsTrack(id: "artist", query: query) == false)
        query.mostPlayedIDs = []
        #expect(try await store.containsTrack(id: "title", query: query) == false)
    }

    @Test func membershipHonorsPlaylistTagAndAvailabilitySemantics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMembershipPlaylist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store)
        let tag = try await store.createTag(name: "Chosen")
        try await store.setTag(id: tag.id, trackIDs: ["artist", "unavailable"], present: true)
        let playlist = try await store.createPlaylist(name: "Chosen")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["title", "artist", "unavailable"])
        var query = LibraryQuery(search: "needle", searchScope: .artist, playlistID: playlist.id, tagID: tag.id)
        #expect(try await store.containsTrack(id: "artist", query: query))
        #expect(try await store.containsTrack(id: "title", query: query) == false)
        #expect(try await store.containsTrack(id: "album", query: query) == false)
        // Saved playlists deliberately keep missing tracks visible as placeholders.
        #expect(try await store.containsTrack(id: "unavailable", query: query))
        query.mostPlayedIDs = ["artist", "unavailable"]
        #expect(try await store.containsTrack(id: "artist", query: query))
        #expect(try await store.containsTrack(id: "unavailable", query: query) == false)
        query.playlistID = "missing-playlist"
        #expect(try await store.containsTrack(id: "artist", query: query) == false)
    }

    @Test func cancelledMembershipChecksDoNotReturnStaleResults() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicMembershipCancellation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await store.containsTrack(id: "artist", query: LibraryQuery(mostPlayedIDs: ["artist"]))
                Issue.record("Cancelled membership checks must throw")
            } catch is CancellationError { }
            catch { Issue.record("Unexpected membership error: \(error)") }
        }
        await cancelled.value
        #expect(try await store.containsTrack(id: "artist"))
    }
}
