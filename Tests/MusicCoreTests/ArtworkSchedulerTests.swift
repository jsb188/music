import XCTest
import CoreGraphics
@testable import MusicCore

final class ArtworkSchedulerTests: XCTestCase {
    private enum CoordinationError: Error { case timedOut }

    private func waitForConsumers(_ count: Int, key: String, scheduler: ArtworkScheduler<String>) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await scheduler.consumerCount(for: key) != count {
            guard ContinuousClock.now < deadline else { throw CoordinationError.timedOut }
            await Task.yield()
        }
    }

    func testSharedJobSurvivesOneConsumerCancellation() async throws {
        let scheduler = ArtworkScheduler<String>(concurrency: 1)
        let loader = ControlledArtworkLoader()
        let first = Task { await scheduler.value(for: "cover", priority: .visible) { await loader.load("cover") } }
        await loader.waitForStart("cover")
        let second = Task { await scheduler.value(for: "cover", priority: .playing) { await loader.load("duplicate") } }
        try await waitForConsumers(2, key: "cover", scheduler: scheduler)
        first.cancel()
        let cancelled = await first.value
        XCTAssertNil(cancelled)
        try await waitForConsumers(1, key: "cover", scheduler: scheduler)
        await loader.release("cover")
        let result = await second.value
        XCTAssertEqual(result, "cover")
        let starts = await loader.started
        XCTAssertEqual(starts, ["cover"], "A second consumer must share the original operation")
    }

    func testPlayingRequestRunsBeforeQueuedRowsAndCancelledQueuedJobNeverStarts() async throws {
        let scheduler = ArtworkScheduler<String>(concurrency: 1)
        let loader = ControlledArtworkLoader()
        let active = Task { await scheduler.value(for: "active", priority: .visible) { await loader.load("active") } }
        await loader.waitForStart("active")
        let row = Task { await scheduler.value(for: "row", priority: .visible) { await loader.load("row") } }
        try await waitForConsumers(1, key: "row", scheduler: scheduler)
        let abandoned = Task { await scheduler.value(for: "abandoned", priority: .visible) { await loader.load("abandoned") } }
        try await waitForConsumers(1, key: "abandoned", scheduler: scheduler)
        abandoned.cancel()
        let cancelled = await abandoned.value
        XCTAssertNil(cancelled)
        let playing = Task { await scheduler.value(for: "playing", priority: .playing) { await loader.load("playing") } }
        try await waitForConsumers(1, key: "playing", scheduler: scheduler)
        await loader.release("active")
        _ = await active.value
        await loader.waitForStart("playing")
        let before = await loader.started
        XCTAssertEqual(before, ["active", "playing"])
        await loader.release("playing")
        _ = await playing.value
        await loader.waitForStart("row")
        await loader.release("row")
        _ = await row.value
        let after = await loader.started
        XCTAssertEqual(after, ["active", "playing", "row"])
    }

    func testCancelledActiveJobHoldsSlotAndCannotCompleteNewJobWithSameKey() async throws {
        let scheduler = ArtworkScheduler<String>(concurrency: 1)
        let loader = ControlledArtworkLoader()
        let old = Task { await scheduler.value(for: "same", priority: .visible) { await loader.load("old") } }
        await loader.waitForStart("old")
        old.cancel()
        let cancelled = await old.value
        XCTAssertNil(cancelled)
        let replacement = Task { await scheduler.value(for: "same", priority: .playing) { await loader.load("new") } }
        try await waitForConsumers(1, key: "same", scheduler: scheduler)
        let starts = await loader.started
        XCTAssertEqual(starts, ["old"], "Cancellation must not release a decode slot before the underlying work exits")
        await loader.release("old")
        await loader.waitForStart("new")
        await loader.release("new")
        let result = await replacement.value
        XCTAssertEqual(result, "new", "A cancelled generation must not resolve a replacement's consumers")
    }

    func testPlayingRequestCanDisplaceQueuedRowAtCapacity() async throws {
        let scheduler = ArtworkScheduler<String>(concurrency: 1, capacity: 2)
        let loader = ControlledArtworkLoader()
        let active = Task { await scheduler.value(for: "active", priority: .visible) { await loader.load("active") } }
        await loader.waitForStart("active")
        let queued = Task { await scheduler.value(for: "queued", priority: .visible) { await loader.load("queued") } }
        try await waitForConsumers(1, key: "queued", scheduler: scheduler)
        let overflow = await scheduler.value(for: "overflow", priority: .visible) { "unexpected" }
        XCTAssertNil(overflow)
        let playing = Task { await scheduler.value(for: "playing", priority: .playing) { await loader.load("playing") } }
        try await waitForConsumers(1, key: "playing", scheduler: scheduler)
        let displaced = await queued.value
        XCTAssertNil(displaced)
        await loader.release("active")
        _ = await active.value
        await loader.waitForStart("playing")
        await loader.release("playing")
        let result = await playing.value
        XCTAssertEqual(result, "playing")
    }

    private func repositoryFixture() throws -> (URL, ArtworkImage) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture.mp3")
        try Data([1]).write(to: file)
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return (file, ArtworkImage(try XCTUnwrap(context.makeImage())))
    }

    func testSourceChangeDuringDecodeRejectsStaleResultAndAllowsRetry() async throws {
        let (file, image) = try repositoryFixture()
        let loader = ControlledArtworkLoader()
        let repository = ArtworkRepository(memoryLimit: 1_048_576, directory: nil, diskLimit: 0) { _, _, _ in
            let key = await loader.nextKey()
            _ = await loader.load(key)
            return DecodedArtwork(image: image)
        }
        let first = Task { await repository.image(for: file, pixels: 80, generation: 0) }
        await loader.waitForStart("decode1")
        try Data([1, 2]).write(to: file, options: .atomic)
        await loader.release("decode1")
        let stale = await first.value
        XCTAssertNil(stale)
        let second = Task { await repository.image(for: file, pixels: 80, generation: 0) }
        await loader.waitForStart("decode2")
        await loader.release("decode2")
        let current = await second.value
        XCTAssertNotNil(current)
    }

    func testMemoryInvalidationRejectsOldGenerationWithoutPoisoningNewRequest() async throws {
        let (file, image) = try repositoryFixture()
        let loader = ControlledArtworkLoader()
        let repository = ArtworkRepository(memoryLimit: 1_048_576, directory: nil, diskLimit: 0) { _, _, _ in
            let key = await loader.nextKey()
            _ = await loader.load(key)
            return DecodedArtwork(image: image)
        }
        let old = Task { await repository.image(for: file, pixels: 80, generation: 0) }
        await loader.waitForStart("decode1")
        let new = Task { await repository.image(for: file, pixels: 80, generation: 1) }
        await loader.waitForStart("decode2")
        await loader.release("decode2")
        let current = await new.value
        XCTAssertNotNil(current)
        await loader.release("decode1")
        let stale = await old.value
        XCTAssertNil(stale)
        let cached = await repository.image(for: file, pixels: 80, generation: 1)
        XCTAssertTrue(cached === current)
        let starts = await loader.started
        XCTAssertEqual(starts, ["decode1", "decode2"])
    }

}

/// Barriers control exact start/finish order; no sleeps or codec services are used.
private actor ControlledArtworkLoader {
    private(set) var started: [String] = []
    private var running: [String: CheckedContinuation<String, Never>] = [:]
    private var starts: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var counter = 0

    func nextKey() -> String { counter += 1; return "decode\(counter)" }

    func load(_ key: String) async -> String {
        await withCheckedContinuation { continuation in
            started.append(key)
            running[key] = continuation
            for waiter in starts.removeValue(forKey: key) ?? [] { waiter.resume() }
        }
    }
    func waitForStart(_ key: String) async {
        if started.contains(key) { return }
        await withCheckedContinuation { starts[key, default: []].append($0) }
    }
    func release(_ key: String) { running.removeValue(forKey: key)?.resume(returning: key) }
}
