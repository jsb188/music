import XCTest
@testable import MusicCore

final class ListeningTimeAccumulatorTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    private let single = [ListeningTimeAccumulator.Segment(start: 0, trackID: "A", occurrence: 0)]

    func testPeriodicallyFlushesActualAudioAndRetainsRemainder() {
        var tracker = ListeningTimeAccumulator()
        var records: [ListeningTimeAccumulator.Record] = []
        for second in 0...35 {
            records += tracker.observe(position: Double(second), segments: single,
                monotonic: Double(second), date: epoch.addingTimeInterval(Double(second)), active: true)
        }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].trackID, "A")
        XCTAssertEqual(records[0].seconds, 30, accuracy: 0.000001)
        let remainder = tracker.finish()
        XCTAssertEqual(remainder.first?.seconds, 5)
        XCTAssertTrue(tracker.finish().isEmpty)
    }

    func testPauseAndSeekResetBaselineWithoutCountingSkippedAudio() {
        var tracker = ListeningTimeAccumulator()
        _ = tracker.observe(position: 0, segments: single, monotonic: 0, date: epoch, active: true)
        _ = tracker.observe(position: 2, segments: single, monotonic: 2, date: epoch.addingTimeInterval(2), active: true)
        XCTAssertEqual(tracker.finish().first?.seconds, 2)
        // Resume at a newly sought position after a long pause.
        XCTAssertTrue(tracker.observe(position: 100, segments: single, monotonic: 500,
            date: epoch.addingTimeInterval(500), active: true).isEmpty)
        _ = tracker.observe(position: 101, segments: single, monotonic: 501,
            date: epoch.addingTimeInterval(501), active: true)
        XCTAssertEqual(tracker.finish().first?.seconds, 1)
    }

    func testGaplessBoundaryAttributesBothTracksAndFlushesAtExactBoundary() {
        var tracker = ListeningTimeAccumulator()
        let segments = [
            ListeningTimeAccumulator.Segment(start: 0, trackID: "A", occurrence: 0),
            .init(start: 1, trackID: "B", occurrence: 1)
        ]
        _ = tracker.observe(position: 0, segments: segments, monotonic: 0, date: epoch, active: true)
        let boundary = tracker.observe(position: 1, segments: segments, monotonic: 1, date: epoch.addingTimeInterval(1), active: true)
        XCTAssertEqual(boundary.map(\.trackID), ["A"])
        XCTAssertEqual(boundary.first?.seconds, 1)
        _ = tracker.observe(position: 1.5, segments: segments, monotonic: 1.5, date: epoch.addingTimeInterval(1.5), active: true)
        XCTAssertEqual(tracker.finish().first, .init(trackID: "B", seconds: 0.5, date: epoch.addingTimeInterval(1.5)))
    }

    func testRepeatedSameTrackIsASeparateAudibleOccurrence() {
        var tracker = ListeningTimeAccumulator()
        let segments = [
            ListeningTimeAccumulator.Segment(start: 0, trackID: "A", occurrence: 0),
            .init(start: 1, trackID: "A", occurrence: 1)
        ]
        _ = tracker.observe(position: 0.5, segments: segments, monotonic: 0, date: epoch, active: true)
        let records = tracker.observe(position: 1.5, segments: segments, monotonic: 1, date: epoch.addingTimeInterval(1), active: true)
        XCTAssertEqual(records.first?.seconds, 0.5)
        XCTAssertEqual(tracker.finish().first?.seconds, 0.5)
    }

    func testBuffersSleepAndUnexplainedAudioJumpsDoNotInflateTime() {
        var tracker = ListeningTimeAccumulator()
        _ = tracker.observe(position: 0, segments: single, monotonic: 0, date: epoch, active: true)
        // Buffering advances wall time only.
        _ = tracker.observe(position: 0, segments: single, monotonic: 1, date: epoch.addingTimeInterval(1), active: true)
        // An unexpectedly large render jump is capped to actual elapsed time.
        _ = tracker.observe(position: 100, segments: single, monotonic: 2, date: epoch.addingTimeInterval(2), active: true)
        let beforeSleep = tracker.observe(position: 700, segments: single, monotonic: 602,
            date: epoch.addingTimeInterval(602), active: true)
        XCTAssertEqual(beforeSleep.first?.seconds, 1)
        _ = tracker.observe(position: 701, segments: single, monotonic: 603,
            date: epoch.addingTimeInterval(603), active: true)
        XCTAssertEqual(tracker.finish().first?.seconds, 1)
        // Also detect sleep if the monotonic source excludes suspended time.
        _ = tracker.observe(position: 701, segments: single, monotonic: 604, date: epoch.addingTimeInterval(604), active: true)
        _ = tracker.observe(position: 800, segments: single, monotonic: 605, date: epoch.addingTimeInterval(1204), active: true)
        XCTAssertTrue(tracker.finish().isEmpty)
    }

    func testInvalidSamplesAreIgnoredAndStateRecovers() {
        var tracker = ListeningTimeAccumulator()
        _ = tracker.observe(position: 0, segments: single, monotonic: 0, date: epoch, active: true)
        _ = tracker.observe(position: .nan, segments: single, monotonic: 1, date: epoch, active: true)
        _ = tracker.observe(position: 10, segments: single, monotonic: 2, date: epoch, active: true)
        _ = tracker.observe(position: 11, segments: single, monotonic: 3, date: epoch, active: true)
        XCTAssertEqual(tracker.finish().first?.seconds, 1)
        _ = tracker.observe(position: 0, segments: single, monotonic: .infinity, date: epoch, active: true)
        XCTAssertTrue(tracker.finish().isEmpty)
    }

    func testRenderClockJitterDoesNotLoseTimeOnEveryObservation() {
        var tracker = ListeningTimeAccumulator()
        var records: [ListeningTimeAccumulator.Record] = []
        for step in 0...400 {
            let wallTime = Double(step) / 10
            let audioTime = wallTime + (step % 2 == 1 ? 0.01 : 0)
            records += tracker.observe(position: audioTime, segments: single, monotonic: wallTime,
                date: epoch.addingTimeInterval(wallTime), active: true)
        }
        records += tracker.finish()
        let total = records.reduce(0) { $0 + $1.seconds }
        XCTAssertGreaterThan(total, 39.98, "Independent per-sample clipping used to lose about two of these forty seconds")
        XCTAssertLessThanOrEqual(total, 40.000001, "Jitter compensation must not manufacture elapsed time")
    }

    func testPruningCompletedMarkersDoesNotLoseOrDuplicateBoundaryTime() {
        var tracker = ListeningTimeAccumulator()
        let segments: [ListeningTimeAccumulator.Segment] = [
            .init(start: 0, trackID: "A", occurrence: 0),
            .init(start: 1, trackID: "B", occurrence: 1),
            .init(start: 2, trackID: "C", occurrence: 2)
        ]
        _ = tracker.observe(position: 0, segments: segments, monotonic: 0, date: epoch, active: true)
        var records = tracker.observe(position: 1, segments: segments, monotonic: 1, date: epoch.addingTimeInterval(1), active: true)
        records += tracker.observe(position: 2, segments: Array(segments.dropFirst()), monotonic: 2, date: epoch.addingTimeInterval(2), active: true)
        records += tracker.observe(position: 3, segments: Array(segments.suffix(1)), monotonic: 3, date: epoch.addingTimeInterval(3), active: true)
        records += tracker.finish()
        XCTAssertEqual(records.map(\.trackID), ["A", "B", "C"])
        XCTAssertEqual(records.map(\.seconds), [1, 1, 1])
    }
}

@MainActor
final class ListeningTimeControllerTests: XCTestCase {
    private func track(_ id: String) -> Track { Track(id: id, path: id, title: id, duration: 10) }

    func testPauseFlushesOnlyRenderedTimeAndSeekDoesNotCountTheJump() async throws {
        let output = FakeAudioOutput()
        let time = TestListeningClock()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output,
            media: RecordingMediaSession(), listeningTimeSource: { time.now })
        defer { player.shutdown() }
        var records: [ListeningTimeAccumulator.Record] = []
        player.listeningTimeRecorded = { records.append(.init(trackID: $0, seconds: $1, date: $2)) }
        player.play(tracks: [track("A")])
        try await ready(output)
        time.advance(0.005); output.sampleTime = 240
        player.pause()
        XCTAssertEqual(records.map(\.trackID), ["A"])
        XCTAssertEqual(records.reduce(0) { $0 + $1.seconds }, 0.005, accuracy: 0.000001)
        time.advance(100)
        player.seek(to: 4)
        XCTAssertEqual(records.count, 1)
        player.resume()
        try await ready(output)
        time.advance(0.005); output.sampleTime = 240
        player.stop()
        XCTAssertEqual(records.reduce(0) { $0 + $1.seconds }, 0.01, accuracy: 0.000001)
    }

    func testReplacingQueueFlushesOldTrackAndCapsAtScheduledAudio() async throws {
        let output = FakeAudioOutput()
        let time = TestListeningClock()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output,
            media: RecordingMediaSession(), listeningTimeSource: { time.now })
        defer { player.shutdown() }
        var records: [ListeningTimeAccumulator.Record] = []
        player.listeningTimeRecorded = { records.append(.init(trackID: $0, seconds: $1, date: $2)) }
        player.play(tracks: [track("A")])
        try await ready(output)
        // Eight fake buffers contain only 0.08 seconds. An output clock running
        // beyond that during an underrun must not create listened time.
        time.advance(1); output.sampleTime = 48_000
        player.play(tracks: [track("B")])
        XCTAssertEqual(records.map(\.trackID), ["A"])
        XCTAssertEqual(records.first!.seconds, 0.08, accuracy: 0.000001)
        try await ready(output)
        time.advance(0.005); output.sampleTime = 240
        player.shutdown()
        XCTAssertEqual(records.map(\.trackID), ["A", "B"])
        XCTAssertEqual(records.last!.seconds, 0.005, accuracy: 0.000001)
    }

    func testInternallyStoppedOutputDoesNotCreditAnAdvancingClock() async throws {
        let output = FakeAudioOutput()
        let time = TestListeningClock()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output,
            media: RecordingMediaSession(), listeningTimeSource: { time.now })
        defer { player.shutdown() }
        var seconds = 0.0
        player.listeningTimeRecorded = { _, value, _ in seconds += value }
        player.play(tracks: [track("A")])
        try await ready(output)
        output.isPlaying = false
        time.advance(0.005); output.sampleTime = 240
        player.stop()
        XCTAssertEqual(seconds, 0)
    }

    func testFinalPlayedBackCallbackStillCountsWhenNodeHasStopped() async throws {
        let output = FakeAudioOutput()
        let time = TestListeningClock()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 1), output: output,
            media: RecordingMediaSession(), listeningTimeSource: { time.now })
        defer { player.shutdown() }
        var seconds = 0.0
        player.listeningTimeRecorded = { _, value, _ in seconds += value }
        player.play(tracks: [track("A")])
        try await ready(output, bufferCount: 1)
        time.advance(0.01)
        output.isPlaying = false
        output.completeNext()
        for _ in 0..<1_000 {
            if !player.isPlaying { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(seconds, 0.01, accuracy: 0.000001)
    }

    private func ready(_ output: FakeAudioOutput, bufferCount: Int = 8) async throws {
        for _ in 0..<1_000 {
            if output.buffers.count == bufferCount && output.isPlaying { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Fake output did not become ready")
        throw NSError(domain: "ListeningTestTimeout", code: 1)
    }
}

@MainActor
private final class TestListeningClock {
    private var seconds: TimeInterval = 0
    var now: (monotonic: TimeInterval, date: Date) {
        (seconds, Date(timeIntervalSince1970: 1_700_000_000 + seconds))
    }
    func advance(_ delta: TimeInterval) { seconds += delta }
}
