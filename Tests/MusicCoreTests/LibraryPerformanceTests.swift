import Foundation
import Testing
@testable import MusicCore

struct LibraryPerformanceTests {
    /// Explicitly opt in: reads original media, writes only an isolated temporary index.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CADENCE_BENCHMARK_ROOT"] != nil))
    func realLibraryReadOnlyBenchmark() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["CADENCE_BENCHMARK_ROOT"]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CadenceBenchmark-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try LibraryStore(url: directory.appendingPathComponent("Library.sqlite"))
        let scanner = LibraryScanner(store: store)
        let firstStart = Date()
        let first = try await scanner.scan(root: root)
        let firstDuration = Date().timeIntervalSince(firstStart)
        let secondStart = Date()
        let second = try await scanner.scan(root: root)
        let secondDuration = Date().timeIntervalSince(secondStart)
        let pageStart = Date()
        let page = try await store.queryTracks(offset: 5_000, limit: 200)
        let pageDuration = Date().timeIntervalSince(pageStart)
        let searchStart = Date()
        let count = try await store.trackCount(query: LibraryQuery(search: "love"))
        let search = try await store.queryTracks(query: LibraryQuery(search: "love"), limit: 200)
        let searchDuration = Date().timeIntervalSince(searchStart)
        let queueStart = Date()
        let queue = try await store.queueTracks()
        let queueDuration = Date().timeIntervalSince(queueStart)
        print("CADENCE_BENCHMARK discovered=\(first.discovered) indexed=\(queue.count) warnings=\(first.warnings.count) initialSeconds=\(firstDuration) reconcileSeconds=\(secondDuration) unchangedUpdated=\(second.updated) pageCount=\(page.count) pageSeconds=\(pageDuration) searchCount=\(count) searchPage=\(search.count) searchSeconds=\(searchDuration) queueSeconds=\(queueDuration)")
        #expect(first.complete)
        #expect(second.complete)
        #expect(!queue.isEmpty)
    }
}
