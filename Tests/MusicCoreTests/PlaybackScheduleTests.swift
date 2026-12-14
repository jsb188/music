import AVFoundation
import CoreServices
import XCTest
@testable import MusicCore

final class PlaybackScheduleTests: XCTestCase {
    func testTimelineChangesTrackExactlyAtScheduledBoundary() {
        var schedule = PlaybackSchedule()
        schedule.reset(index: 0, offset: 1)
        let first = schedule.scheduled(frames: 4_800, sampleRate: 48_000)
        XCTAssertEqual(first.offset, 1)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 2, repeatMode: .off))
        let second = schedule.scheduled(frames: 2_400, sampleRate: 48_000)
        XCTAssertEqual(second.sample, 4_800)
        XCTAssertEqual(second.offset, 0)
        XCTAssertEqual(schedule.audible(at: 4_799)?.index, 0)
        XCTAssertEqual(schedule.audible(at: 4_800)?.index, 1)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 2, repeatMode: .off))
        XCTAssertTrue(schedule.exhausted)
        XCTAssertEqual(schedule.pendingBuffers, 2)
    }

    func testRepeatUsesDistinctOccurrencesAndEmptyTrackTerminates() {
        var schedule = PlaybackSchedule()
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .one))
        let repeated = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertEqual(repeated.index, 0)
        XCTAssertEqual(repeated.serial, 1)
        XCTAssertEqual(repeated.sample, 480)
        schedule.reset(index: 0, offset: 0)
        XCTAssertFalse(schedule.reachedEnd(queueCount: 100, repeatMode: .one))
        XCTAssertTrue(schedule.exhausted)
    }

    func testStaleCompletionCannotDrainReplacementSchedule() {
        var schedule = PlaybackSchedule()
        let oldGeneration = schedule.generation
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        schedule.reset(index: 1, offset: 12)
        let current = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertFalse(schedule.completed(generation: oldGeneration, sample: 0))
        XCTAssertEqual(schedule.pendingBuffers, 1)
        XCTAssertEqual(schedule.audible(at: 0), current)
    }

    func testQueueAppendRevivesExhaustedTimelineWithoutDiscardingBuffers() {
        var schedule = PlaybackSchedule()
        let generation = schedule.generation
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 1, repeatMode: .off))
        XCTAssertTrue(schedule.appended(after: 1, repeatMode: .off))
        XCTAssertFalse(schedule.exhausted)
        XCTAssertEqual(schedule.generation, generation)
        XCTAssertEqual(schedule.pendingBuffers, 1)
        let added = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertEqual(added.index, 1)
        XCTAssertEqual(added.sample, 480)
        XCTAssertFalse(schedule.appended(after: 2, repeatMode: .all))
    }

    func testRemovalMapsEveryDuplicateAndPreservesRemainingOrder() {
        let tracks = ["A", "B", "C", "B", "D"].map { Track(id: $0, path: $0, title: $0) }
        let removal = PlaybackQueueRemoval(tracks: tracks, removingIDs: ["B", "missing"])
        XCTAssertTrue(removal.removedTracks)
        XCTAssertEqual(removal.tracks.map(\.id), ["A", "C", "D"])
        XCTAssertEqual(removal.newIndices, [0, nil, 1, nil, 2])
    }

    func testRemovalRemapsBufferedTimelineAndDiscardsOnlyPastDeletedMarkers() {
        var schedule = PlaybackSchedule()
        let generation = schedule.generation
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .off))
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.remapQueueIndices([nil, 0, 1], at: 480))
        XCTAssertEqual(schedule.generation, generation)
        XCTAssertEqual(schedule.pendingBuffers, 2)
        XCTAssertEqual(schedule.decodeIndex, 0)
        XCTAssertEqual(schedule.decodeOffset, 0.01)
        XCTAssertEqual(schedule.scheduledFrames, 960)
        XCTAssertEqual(schedule.audible(at: 480)?.index, 0)
        XCTAssertEqual(schedule.markers.count, 1)
    }

    func testRemovalRejectsDeletedPrefetchWithoutPartiallyRemappingTimeline() {
        var schedule = PlaybackSchedule()
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .off))
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .off))
        let markers = schedule.markers
        XCTAssertFalse(schedule.remapQueueIndices([0, nil, 1], at: 0))
        XCTAssertEqual(schedule.markers, markers)
        XCTAssertEqual(schedule.decodeIndex, 2)
    }

    func testRemovalRestartsEmptyTrackPassBeforeRepeatingSurvivingAudio() {
        var schedule = PlaybackSchedule()
        let generation = schedule.generation
        _ = schedule.scheduled(frames: 480, sampleRate: 48_000) // A has audio.
        XCTAssertTrue(schedule.reachedEnd(queueCount: 5, repeatMode: .all))
        XCTAssertTrue(schedule.reachedEnd(queueCount: 5, repeatMode: .all)) // B is empty.
        XCTAssertTrue(schedule.reachedEnd(queueCount: 5, repeatMode: .all)) // C is empty.
        XCTAssertEqual(schedule.decodeIndex, 3)

        XCTAssertTrue(schedule.remapQueueIndices([0, nil, nil, 1, 2], at: 0))
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .all)) // D is empty.
        XCTAssertEqual(schedule.decodeIndex, 2)
        XCTAssertTrue(schedule.reachedEnd(queueCount: 3, repeatMode: .all)) // E is empty.
        XCTAssertEqual(schedule.decodeIndex, 0)
        XCTAssertFalse(schedule.exhausted)
        XCTAssertEqual(schedule.generation, generation)
        let repeated = schedule.scheduled(frames: 480, sampleRate: 48_000)
        XCTAssertEqual(repeated.index, 0)
        XCTAssertEqual(repeated.sample, 480)
        XCTAssertEqual(schedule.pendingBuffers, 2)
    }
}

@MainActor
final class PlaybackControllerAdapterTests: XCTestCase {
    private func track(_ id: String) -> Track { Track(id: id, path: id, title: id, duration: 10) }

    func testInterruptionEventPausesOutputAndResumesAtTheSamePosition() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output, media: RecordingMediaSession())
        let media = SystemMediaSession()
        media.connect(to: player)
        defer { withExtendedLifetime(media) { player.shutdown() } }
        let hold = UUID()
        func sendInterruption(_ interrupted: Bool, id: UUID) throws {
            let event = NSAppleEventDescriptor(eventClass: 0x43646E63, eventID: 0x496E7472,
                                              targetDescriptor: .currentProcess(), returnID: -1, transactionID: 0)
            event.setParam(NSAppleEventDescriptor(string: id.uuidString), forKeyword: keyDirectObject)
            event.setParam(NSAppleEventDescriptor(boolean: interrupted), forKeyword: 0x686F6C64)
            let reply = try event.sendEvent(options: .waitForReply, timeout: 2)
            XCTAssertEqual(reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0, 0)
        }
        player.play(tracks: [track("A"), track("B")])
        try await eventually { output.isPlaying }
        output.sampleTime = 240

        try sendInterruption(true, id: hold)
        try sendInterruption(true, id: hold)
        try sendInterruption(false, id: UUID())
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.isPlaying)
        XCTAssertEqual(player.elapsed, 0.005, accuracy: 0.000001)

        try sendInterruption(false, id: hold)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(output.isPlaying)
        XCTAssertEqual(output.sampleTime, 240)
        XCTAssertEqual(player.currentTrack?.id, "A")
    }

    func testInterruptionDoesNotResumeAManualPause() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        let hold = UUID()
        player.play(tracks: [track("A")])
        try await eventually { output.isPlaying }

        player.pause()
        player.setPlaybackInterrupted(true, id: hold)
        player.setPlaybackInterrupted(false, id: hold)
        XCTAssertFalse(output.isPlaying)

        player.resume()
        player.setPlaybackInterrupted(true, id: hold)
        player.resume()
        player.pause()
        player.setPlaybackInterrupted(false, id: hold)
        XCTAssertFalse(output.isPlaying)
    }

    func testSongShuffleReturnsAfterAlbumSortAndSearchBothEnd() {
        let defaults = MemoryDefaults()
        let player = PlaybackController(defaults: defaults, reader: StubAudioDecoder(), output: FakeAudioOutput(), media: RecordingMediaSession())
        defer { player.shutdown() }
        player.shuffleMode = .tracks

        player.updateShuffleAvailability(for: LibraryQuery(sort: .album))
        XCTAssertEqual(player.shuffleMode, .albums)
        XCTAssertFalse(player.canSelectShuffleMode(.tracks))
        player.updateShuffleAvailability(for: LibraryQuery(search: "An Album", searchScope: .album, sort: .album))
        player.updateShuffleAvailability(for: LibraryQuery(search: "An Album", searchScope: .album))
        player.shuffleMode = .tracks
        XCTAssertEqual(player.shuffleMode, .albums)
        XCTAssertEqual(defaults.string(forKey: "cadence.playback.shuffle"), ShuffleMode.tracks.rawValue)

        player.shuffleMode = .off
        XCTAssertEqual(player.nextShuffleMode, .albums)
        player.updateShuffleAvailability(for: LibraryQuery(search: "  ", searchScope: .album))
        XCTAssertEqual(player.shuffleMode, .tracks)
        XCTAssertTrue(player.canSelectShuffleMode(.tracks))
    }

    func testSingleAlbumSearchIgnoresShuffleAndRestoresPreference() {
        let defaults = MemoryDefaults()
        let player = PlaybackController(defaults: defaults, reader: StubAudioDecoder(), output: FakeAudioOutput(), media: RecordingMediaSession())
        defer { player.shutdown() }
        let query = LibraryQuery(search: "Alpha", searchScope: .album, sort: .album)
        for preference in [ShuffleMode.tracks, .albums] {
            player.shuffleMode = preference
            player.updateShuffleAvailability(for: query, singleAlbum: true)
            XCTAssertFalse(player.canSelectShuffleMode(.tracks))
            XCTAssertFalse(player.canSelectShuffleMode(.albums))
            XCTAssertEqual(player.nextShuffleMode, .off)
            player.shuffleMode = .albums
            XCTAssertEqual(player.shuffleMode, .off)
            XCTAssertEqual(defaults.string(forKey: "cadence.playback.shuffle"), preference.rawValue)
            player.updateShuffleAvailability(for: query, singleAlbum: false)
            XCTAssertEqual(player.shuffleMode, .albums)
            player.updateShuffleAvailability(for: LibraryQuery())
            XCTAssertEqual(player.shuffleMode, preference)
        }
    }

    func testAlbumSearchPreservesExistingNoShufflePreference() {
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: FakeAudioOutput(), media: RecordingMediaSession())
        defer { player.shutdown() }

        player.updateShuffleAvailability(for: LibraryQuery(search: "An Album", searchScope: .album))
        XCTAssertEqual(player.shuffleMode, .off)
        XCTAssertEqual(player.nextShuffleMode, .albums)
        player.shuffleMode = .albums
        XCTAssertEqual(player.shuffleMode, .albums)
        player.updateShuffleAvailability(for: LibraryQuery())
        XCTAssertEqual(player.shuffleMode, .off)
        XCTAssertEqual(player.nextShuffleMode, .tracks)
    }

    func testShuffleChangesKeepBufferedAudioAndDecoderPosition() async throws {
        let output = FakeAudioOutput()
        let reader = StubAudioDecoder(chunksPerTrack: 20)
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("B"), track("C")], startingAt: 2)
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        output.sampleTime = 240
        let stops = output.stopCount
        for mode in [ShuffleMode.tracks, .albums, .off] {
            player.shuffleMode = mode
            XCTAssertEqual(output.stopCount, stops)
            XCTAssertEqual(output.buffers.count, 8)
            XCTAssertEqual(player.currentTrack?.id, "B")
            XCTAssertEqual(player.queue[player.currentIndex].id, "B")
            XCTAssertEqual(player.elapsed, 0.005, accuracy: 0.000001)
            XCTAssertTrue(output.isPlaying)
        }
        output.completeNext()
        try await eventually { await reader.requests.count >= 9 }
        let requests = await reader.requests
        XCTAssertEqual(requests.last?.start ?? -1, 0.08, accuracy: 0.000001)
        player.pause()
        player.shuffleMode = .tracks
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertFalse(output.isPlaying)
        player.resume()
        XCTAssertTrue(output.isPlaying)
    }

    func testShuffleRetainsPrefetchedAndInFlightAudio() async throws {
        let output = FakeAudioOutput()
        let reader = GatedAudioDecoder(path: "B")
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C")])
        try await eventually { await reader.isWaiting }
        let stops = output.stopCount
        player.shuffleMode = .tracks
        await reader.release()
        try await eventually { output.buffers.count >= 2 && output.isPlaying }
        player.shuffleMode = .albums
        player.shuffleMode = .off
        XCTAssertEqual(output.stopCount, stops)
        output.completeNext()
        try await eventually { player.currentTrack?.id == "B" }
        XCTAssertEqual(player.queue[player.currentIndex].id, "B")
        XCTAssertEqual(output.stopCount, stops)
    }

    func testAppendDoesNotStopBufferedPlayback() async throws {
        let output = FakeAudioOutput()
        let reader = StubAudioDecoder(chunksPerTrack: 1)
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A")])
        try await eventually { output.buffers.count == 1 && output.isPlaying }
        // Wait for EOF so this exercises reopening an exhausted decode timeline.
        try await eventually { await reader.requests.count >= 2 }
        let stops = output.stopCount
        player.addToQueue([track("B")])
        try await eventually { output.buffers.count == 2 }
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(player.queue.map(\.id), ["A", "B"])
        output.completeNext()
        try await eventually { player.currentTrack?.id == "B" }
    }

    func testPlayNextRetainsAudioWhenNextTrackHasNotBeenPrefetched() async throws {
        let output = FakeAudioOutput()
        let reader = StubAudioDecoder(chunksPerTrack: 20)
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("C")])
        try await eventually { output.buffers.count == 8 }
        let stops = output.stopCount
        player.playNext([track("B")])
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(output.buffers.count, 8)
        XCTAssertEqual(player.queue.map(\.id), ["A", "B", "C"])
    }

    func testPlayNextReschedulesWhenOldNextTrackWasAlreadyPrefetched() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 1), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("C")])
        try await eventually { output.buffers.count == 2 && output.isPlaying }
        let stops = output.stopCount
        player.playNext([track("B")])
        try await eventually { output.buffers.count == 3 && output.isPlaying }
        XCTAssertEqual(output.stopCount, stops + 1)
        XCTAssertEqual(player.queue.map(\.id), ["A", "B", "C"])
        output.completeNext()
        try await eventually { player.currentTrack?.id == "B" }
    }

    func testAppendingToPausedScheduleDoesNotResumeOutput() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 20), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A")])
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        player.pause()
        let stops = output.stopCount
        player.addToQueue([track("B")])
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.isPlaying)
        player.resume()
        XCTAssertTrue(output.isPlaying)
    }

    func testSeekIgnoresStaleOutputCompletionAndResumesAtRequestedOffset() async throws {
        let output = FakeAudioOutput()
        let reader = StubAudioDecoder(chunksPerTrack: 20)
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A")])
        try await eventually { output.buffers.count == 8 }
        let stale = try XCTUnwrap(output.buffers.first).completion
        player.seek(to: 4)
        try await eventually { output.buffers.count == 8 }
        stale()
        await Task.yield()
        XCTAssertEqual(player.elapsed, 4)
        XCTAssertEqual(output.buffers.count, 8)
        let requests = await reader.requests
        XCTAssertTrue(requests.contains { $0.start == 4 })
        XCTAssertTrue(player.isPlaying)
    }

    func testOutputFailureCanRetryAndDeviceChangeRebuildsSchedule() async throws {
        let output = FakeAudioOutput()
        output.failStart = true
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 20), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A")])
        try await eventually { player.errorMessage != nil && !player.isPlaying }
        output.failStart = false
        player.resume()
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        let stops = output.stopCount
        output.isRunning = false
        output.configurationChanged?()
        try await eventually { output.stopCount > stops && output.isRunning && output.buffers.count == 8 }
        XCTAssertEqual(player.currentTrack?.id, "A")
        XCTAssertTrue(player.isPlaying)
        XCTAssertNil(player.errorMessage)
    }

    func testBrokenAndEmptyTracksTerminateWithoutOpeningHardware() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 0), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.repeatMode = .one
        player.play(tracks: [track("empty")])
        try await eventually { player.errorMessage != nil && !player.isPlaying }
        XCTAssertEqual(output.startCount, 0)
        player.play(tracks: [track("broken")])
        try await eventually { player.errorMessage?.contains("broken") == true && !player.isPlaying }
    }

    func testRemovingPastAndUnbufferedTracksKeepsAudioAndDecoderPosition() async throws {
        let output = FakeAudioOutput()
        let reader = StubAudioDecoder(chunksPerTrack: 20)
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C"), track("D"), track("B")], startingAt: 1)
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        let stops = output.stopCount
        player.removeTracks(withIDs: ["A", "C"])
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(output.buffers.count, 8)
        XCTAssertEqual(player.queue.map(\.id), ["B", "D", "B"])
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertEqual(player.currentTrack?.id, "B")
        output.completeNext()
        try await eventually { await reader.requests.count >= 9 }
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(player.currentTrack?.id, "B")
        XCTAssertTrue(player.isPlaying)
        let requests = await reader.requests
        let lastRead = try XCTUnwrap(requests.last)
        XCTAssertEqual(lastRead.path, "B")
        XCTAssertEqual(lastRead.start, 0.08, accuracy: 0.000001)
        player.shuffleMode = .tracks
        XCTAssertEqual(Set(player.queue.map(\.id)), ["B", "D"])
        player.shuffleMode = .off
        XCTAssertEqual(player.queue.map(\.id), ["B", "D", "B"])
    }

    func testRemovingCurrentTrackStopsClearsMediaAndEveryDuplicate() async throws {
        let output = FakeAudioOutput()
        let media = RecordingMediaSession()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output, media: media)
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("A")])
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        let stale = try XCTUnwrap(output.buffers.first).completion
        player.removeTracks(withIDs: ["A"])
        XCTAssertNil(player.currentTrack)
        XCTAssertNil(media.currentTrack)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.isPlaying)
        XCTAssertFalse(output.isRunning)
        XCTAssertTrue(output.buffers.isEmpty)
        XCTAssertEqual(player.queue.map(\.id), ["B"])
        XCTAssertEqual(player.elapsed, 0)
        XCTAssertEqual(player.duration, 0)
        stale()
        await Task.yield()
        XCTAssertNil(player.currentTrack)
        player.resume()
        try await eventually { output.isPlaying }
        XCTAssertEqual(player.currentTrack?.id, "B")
        player.shuffleMode = .tracks
        player.shuffleMode = .off
        XCTAssertEqual(player.queue.map(\.id), ["B"])
        player.removeTracks(withIDs: ["B"])
        player.resume()
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentTrack)
        XCTAssertFalse(player.isPlaying)
    }

    func testRemovingPrefetchedTrackDiscardsItsPCMAndStaleCompletions() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 1), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C")])
        try await eventually { output.buffers.count == 3 && output.isPlaying }
        let stale = output.buffers[1].completion
        let stops = output.stopCount
        player.removeTracks(withIDs: ["B"])
        try await eventually { output.buffers.count == 2 && output.isPlaying }
        XCTAssertEqual(output.stopCount, stops + 1)
        XCTAssertEqual(player.queue.map(\.id), ["A", "C"])
        stale()
        await Task.yield()
        XCTAssertEqual(player.currentTrack?.id, "A")
        XCTAssertEqual(output.buffers.count, 2)
        output.completeNext()
        try await eventually { player.currentTrack?.id == "C" }
    }

    func testRemovingPrefetchedTrackPreservesPause() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(chunksPerTrack: 1), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C")])
        try await eventually { output.buffers.count == 3 && output.isPlaying }
        output.sampleTime = 240
        player.pause()
        player.removeTracks(withIDs: ["B"])
        XCTAssertEqual(player.elapsed, 0.005, accuracy: 0.000001)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.isPlaying)
        XCTAssertTrue(output.buffers.isEmpty)
        player.resume()
        try await eventually { output.buffers.count == 2 && output.isPlaying }
        XCTAssertEqual(player.currentTrack?.id, "A")
    }

    func testRemovingInFlightTrackRejectsItsLateDecodedAudio() async throws {
        let output = FakeAudioOutput()
        let reader = GatedAudioDecoder(path: "B")
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C")])
        try await eventually { await reader.isWaiting }
        player.removeTracks(withIDs: ["B"])
        try await eventually { output.buffers.count == 2 && output.isPlaying }
        await reader.release()
        try await eventually { await reader.didFinishWaiting }
        await Task.yield()
        XCTAssertEqual(output.buffers.count, 2)
        XCTAssertEqual(player.queue.map(\.id), ["A", "C"])
        output.completeNext()
        try await eventually { player.currentTrack?.id == "C" }
    }

    func testRemovingPastTrackKeepsSurvivingInFlightReadAtItsNewIndex() async throws {
        let output = FakeAudioOutput()
        let reader = GatedAudioDecoder(path: "B")
        let player = PlaybackController(defaults: MemoryDefaults(), reader: reader, output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A"), track("B"), track("C")], startingAt: 1)
        try await eventually { await reader.isWaiting }
        let stops = output.stopCount
        player.removeTracks(withIDs: ["A"])
        await reader.release()
        try await eventually { output.buffers.count == 2 && output.isPlaying }
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(player.currentTrack?.id, "B")
        XCTAssertEqual(player.currentIndex, 0)
        output.completeNext()
        try await eventually { player.currentTrack?.id == "C" }
        XCTAssertEqual(player.currentIndex, 1)
    }

    func testRemovingUnqueuedOrEmptyIDsDoesNotTouchOutput() async throws {
        let output = FakeAudioOutput()
        let player = PlaybackController(defaults: MemoryDefaults(), reader: StubAudioDecoder(), output: output, media: RecordingMediaSession())
        defer { player.shutdown() }
        player.play(tracks: [track("A")])
        try await eventually { output.buffers.count == 8 && output.isPlaying }
        let stops = output.stopCount
        player.removeTracks(withIDs: [])
        player.removeTracks(withIDs: ["missing"])
        XCTAssertEqual(output.stopCount, stops)
        XCTAssertEqual(output.buffers.count, 8)
        XCTAssertEqual(player.currentTrack?.id, "A")
        XCTAssertTrue(player.isPlaying)
    }

    private func eventually(_ condition: @MainActor () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Playback did not reach the expected state", file: file, line: line)
        throw NSError(domain: "PlaybackTestTimeout", code: 1)
    }
}

actor StubAudioDecoder: AudioDecoding {
    struct Request { let path: String; let start: Double }
    let chunksPerTrack: Int
    private var chunks: [String: Int] = [:]
    private(set) var requests: [Request] = []
    init(chunksPerTrack: Int = 20) { self.chunksPerTrack = chunksPerTrack }
    func read(path: String, key: String, start: Double) async throws -> AVAudioPCMBuffer? {
        requests.append(Request(path: path, start: start))
        if path == "broken" { throw NSError(domain: "FakeDecoder", code: 1) }
        let count = chunks[key, default: 0]
        guard count < chunksPerTrack else { return nil }
        chunks[key] = count + 1
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        buffer.frameLength = 480
        return buffer
    }
}

private actor GatedAudioDecoder: AudioDecoding {
    private let path: String
    private let reader = StubAudioDecoder(chunksPerTrack: 1)
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isWaiting = false
    private(set) var didFinishWaiting = false

    init(path: String) { self.path = path }

    func read(path: String, key: String, start: Double) async throws -> AVAudioPCMBuffer? {
        let shouldWait = path == self.path && !isWaiting
        if shouldWait {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }
        let buffer = try await reader.read(path: path, key: key, start: start)
        if shouldWait { didFinishWaiting = true }
        return buffer
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class FakeAudioOutput: AudioOutput {
    struct Scheduled { let frames: Int64; let completion: @Sendable () -> Void }
    var buffers: [Scheduled] = []
    var isRunning = false
    var isPlaying = false
    var sampleTime: Int64? = 0
    var volume: Float = 0
    var information: AudioOutputInfo { .init(name: "Test output", sampleRate: 48_000, isBluetooth: false) }
    var configurationChanged: (@MainActor () -> Void)?
    var failStart = false
    private(set) var stopCount = 0
    private(set) var startCount = 0
    func start() throws {
        startCount += 1
        if failStart { throw NSError(domain: "FakeOutput", code: 1) }
        isRunning = true
    }
    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func stop() { stopCount += 1; buffers.removeAll(); sampleTime = 0; isPlaying = false }
    func pauseEngine() { isRunning = false }
    func shutdown() { isRunning = false }
    func schedule(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) {
        buffers.append(Scheduled(frames: Int64(buffer.frameLength), completion: completion))
    }
    func configureEQ(enabled: Bool, gains: [Float], preamp: Float) {}
    func completeNext() {
        guard !buffers.isEmpty else { return }
        let buffer = buffers.removeFirst()
        sampleTime = (sampleTime ?? 0) + buffer.frames
        buffer.completion()
    }
}

@MainActor
final class RecordingMediaSession: SystemMediaPublishing {
    var currentTrack: Track?
    var elapsed: Double = 0
    func connect(to controller: PlaybackController) {}
    func publish(track: Track?, duration: Double, elapsed: Double, isPlaying: Bool) {
        currentTrack = track
        self.elapsed = elapsed
    }
    func clear() { currentTrack = nil }
}
