import Foundation
import Testing
@testable import MusicCore

struct SearchScopeTests {
    @Test func albumSortKeepsDiscAndTrackOrderAcrossArtistsAndQueryAPIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, tracks: [
            Track(id: "b2", path: "/music/b2.m4a", title: "A", album: "Beta", trackNumber: 2),
            Track(id: "a10", path: "/music/a10.m4a", title: "B", artist: "A", album: "Alpha", albumArtist: "A", trackNumber: 10, discNumber: 1),
            Track(id: "a2", path: "/music/a2.m4a", title: "C", artist: "B", album: "alpha", albumArtist: "", trackNumber: 2, discNumber: 1),
            Track(id: "a1", path: "/music/a1.m4a", title: "Z", artist: "Z", album: "Alpha", albumArtist: "Z", trackNumber: 1, discNumber: 1),
            Track(id: "a-disc2", path: "/music/a-disc2.m4a", title: "D", album: "Alpha", trackNumber: 1, discNumber: 2),
            Track(id: "b1", path: "/music/b1.m4a", title: "Y", album: "Beta", trackNumber: 1)
        ])
        let alpha = ["a1", "a2", "a10", "a-disc2"]
        let beta = ["b1", "b2"]
        let cases: [(LibraryQuery, [String])] = [
            (LibraryQuery(sort: .album), alpha + beta),
            (LibraryQuery(sort: .album, ascending: false), beta + alpha),
            (LibraryQuery(search: "Alpha", searchScope: .album, sort: .album), alpha),
            (LibraryQuery(search: "a", searchScope: .album, sort: .album), alpha + beta)
        ]
        for (query, expected) in cases {
            let summary = try await store.searchSummary(query: query)
            #expect(summary.count == expected.count)
            #expect(summary.singleAlbum == (expected == alpha))
            #expect(try await store.trackIDs(query: query) == expected)
            let order = try await store.trackOrderSnapshot(query: query)
            #expect(order.ids == expected)
            let snapshot = TrackListSnapshot(ids: order.ids, query: query)
            for index in expected.indices {
                #expect(snapshot.playbackNeighbor(of: expected[index], movingForward: true, repeatAll: false)
                        == (index + 1 < expected.count ? expected[index + 1] : nil))
                #expect(snapshot.playbackNeighbor(of: expected[index], movingForward: false, repeatAll: false)
                        == expected[max(0, index - 1)])
            }
            #expect(try await store.queryTracks(query: query).map(\.id) == expected)
            #expect(try await store.queryTracks(query: query, offset: 1, limit: 2).map(\.id) == Array(expected[1...2]))
            #expect(try await store.queueTracks(query: query).map(\.id) == expected)
        }
    }

    private func seed(_ store: LibraryStore, tracks: [Track]) async throws {
        try await store.importBatch(tracks.map {
            ScannedTrack(track: $0, fingerprint: FileFingerprint(path: $0.path, fileIdentity: $0.id, size: 1, modified: 1))
        }, root: "/music", generation: "seed")
    }

    private var tracks: [Track] {
        [
            Track(id: "title", path: "/music/title.m4a", title: "Needle title", artist: "Other", album: "Other"),
            Track(id: "artist", path: "/music/artist.m4a", title: "Artist track", artist: "needle artist", album: "Other"),
            Track(id: "album", path: "/music/album.m4a", title: "Album track", artist: "Other", album: "NEEDLE album"),
            Track(id: "both", path: "/music/both.m4a", title: "Needle both", artist: "Needle artist", album: "Needle album"),
            Track(id: "none", path: "/music/none.m4a", title: "Other", artist: "Other", album: "Other")
        ]
    }

    @Test func unknownAlbumIncludesMissingMetadataAcrossQueryAPIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, tracks: [
            Track(id: "empty", path: "/music/empty.mp3", title: "Empty", album: ""),
            Track(id: "blank", path: "/music/blank.mp3", title: "Blank", album: " \t\n"),
            Track(id: "literal", path: "/music/literal.mp3", title: "Literal", album: "Unknown Album"),
            Track(id: "known", path: "/music/known.mp3", title: "Known", album: "Known")
        ])
        let expected: Set<String> = ["empty", "blank", "literal"]
        for scope: SearchScope in [.all, .album] {
            let query = LibraryQuery(search: "  uNkNoWn AlBuM  ", searchScope: scope)
            #expect(try await store.trackCount(query: query) == 3)
            #expect(Set(try await store.trackIDs(query: query)) == expected)
            #expect(Set(try await store.queryTracks(query: query).map(\.id)) == expected)
            #expect(Set(try await store.queueTracks(query: query).map(\.id)) == expected)
        }
        for scope: SearchScope in [.title, .artist] {
            #expect(try await store.trackCount(query: LibraryQuery(search: "Unknown Album", searchScope: scope)) == 0)
        }
    }

    @Test func fieldScopesAgreeAcrossCountsIDsPagesAndQueues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSearchScopes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, tracks: tracks)
        let cases: [(SearchScope, [String])] = [
            (.all, ["album", "artist", "both", "title"]),
            (.title, ["both", "title"]),
            (.album, ["album", "both"]),
            (.artist, ["artist", "both"])
        ]
        for (scope, expected) in cases {
            let query = LibraryQuery(search: " \nNeEdLe\t ", searchScope: scope)
            #expect(try await store.trackCount(query: query) == expected.count)
            #expect(try await store.trackIDs(query: query) == expected)
            #expect(try await store.queryTracks(query: query, offset: 1, limit: 1).map(\.id) == [expected[1]])
            #expect(try await store.queueTracks(query: query).map(\.id) == expected)
            #expect(try await store.trackCount(query: LibraryQuery(search: " \n\t ", searchScope: scope)) == tracks.count)
        }
        #expect(try await store.trackIDs(query: LibraryQuery(search: "needle")) == cases[0].1)
    }

    @Test func wildcardEscapeAndBoundSearchTextWorkInEveryScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSearchLiterals-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        let literal = "100%_mix\\name"
        try await seed(store, tracks: [
            Track(id: "title", path: "/music/title.m4a", title: literal),
            Track(id: "artist", path: "/music/artist.m4a", title: "Artist", artist: literal),
            Track(id: "album", path: "/music/album.m4a", title: "Album", album: literal),
            Track(id: "decoy", path: "/music/decoy.m4a", title: "100xxmixname", artist: "100xxmixname", album: "100xxmixname")
        ])
        for scope in SearchScope.allCases {
            let expected = scope == .all ? Set(["title", "artist", "album"]) : Set([scope.rawValue])
            for text in [literal, "%", "_", "\\"] {
                #expect(Set(try await store.trackIDs(query: LibraryQuery(search: text, searchScope: scope))) == expected)
            }
            #expect(try await store.trackCount(query: LibraryQuery(search: "' OR 1=1 --", searchScope: scope)) == 0)
        }
    }

    @Test func fieldSearchIntersectsPlaylistTagAndMostPlayedMembership() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicSearchIntersection-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, tracks: tracks)
        let tag = try await store.createTag(name: "Selected")
        try await store.setTag(id: tag.id, trackIDs: ["artist", "both", "title"], present: true)
        let playlist = try await store.createPlaylist(name: "Selected")
        try await store.addToPlaylist(id: playlist.id, trackIDs: ["artist", "both", "album"])
        var query = LibraryQuery(search: "needle", searchScope: .artist, playlistID: playlist.id, tagID: tag.id, sort: .mostPlayed, ascending: false, mostPlayedIDs: ["both", "artist", "title", "album"])
        #expect(try await store.trackCount(query: query) == 2)
        #expect(try await store.trackIDs(query: query) == ["both", "artist"])
        #expect(try await store.queryTracks(query: query, limit: 1).map(\.id) == ["both"])
        #expect(try await store.queueTracks(query: query).map(\.id) == ["both", "artist"])
        query.searchScope = .album
        #expect(try await store.trackIDs(query: query) == ["both"])
        query.searchScope = .title
        #expect(try await store.trackIDs(query: query) == ["both"])
        query.mostPlayedIDs = ["title", "album"]
        #expect(try await store.trackCount(query: query) == 0)
    }

    @Test func scopeChangesInvalidateSnapshotsAndViewIdentity() {
        let original = LibraryQuery(search: "needle", searchScope: .artist, sort: .mostPlayed, ascending: false, mostPlayedIDs: ["A", "B"])
        var reranked = original
        reranked.mostPlayedIDs = ["B", "A"]
        #expect(original != reranked)
        #expect(original.isSameView(as: reranked))
        var differentScope = original
        differentScope.searchScope = .title
        #expect(original != differentScope)
        #expect(!original.isSameView(as: differentScope))
        #expect(!original.isSameView(as: nil))
        #expect(LibraryQuery().searchScope == .all)
    }

    @Test func supersededSearchReadsHonorCancellationAcrossQueryAPIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MusicCancelledSearch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        try await seed(store, tracks: tracks)
        let query = LibraryQuery(search: "needle", searchScope: .artist, sort: .mostPlayed, ascending: false, mostPlayedIDs: ["both", "artist"])
        let obsolete = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            for operation in 0..<4 {
                do {
                    switch operation {
                    case 0: _ = try await store.trackCount(query: query)
                    case 1: _ = try await store.trackIDs(query: query)
                    case 2: _ = try await store.queryTracks(query: query)
                    default: _ = try await store.queueTracks(query: query)
                    }
                    Issue.record("Superseded search read should throw cancellation")
                } catch is CancellationError { }
                catch { Issue.record("Unexpected search error: \(error)") }
            }
        }
        await obsolete.value
        #expect(try await store.trackIDs(query: query) == ["both", "artist"])
    }

}
