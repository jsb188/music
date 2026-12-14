import AppKit
import AVFoundation
import MediaPlayer
import AudioToolbox
import XCTest
@testable import MusicCore

final class PlaybackTests: XCTestCase {
    @MainActor
    func testNowPlayingPublishesEmbeddedArtworkWithLatestPlaybackState() async throws {
        let source = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp3")
        try FileManager.default.copyItem(at: source, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let track = Track(id: "one", path: file.path, title: "One", artist: "Artist", album: "Album")
        var edit = MetadataEdit(track: track)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        edit.artwork = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try await MetadataEditor.write(url: file, edit: edit)

        let loaded = expectation(description: "Published album cover")
        var info: [String: Any]?
        var state: MPNowPlayingPlaybackState = .stopped
        let session = SystemMediaSession { update, playbackState in
            if info?[MPMediaItemPropertyArtwork] == nil, update?[MPMediaItemPropertyArtwork] != nil {
                loaded.fulfill()
            }
            info = update
            state = playbackState
        }
        session.publish(track: track, duration: 60, elapsed: 0, isPlaying: true)
        session.publish(track: track, duration: 60, elapsed: 15, isPlaying: false)
        await fulfillment(of: [loaded], timeout: 5)
        let cover = try XCTUnwrap(info?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork)
        XCTAssertNotNil(cover.image(at: cover.bounds.size))
        XCTAssertEqual(info?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, 15)
        XCTAssertEqual(state, .paused)
        session.publish(track: track, duration: 60, elapsed: 15, isPlaying: true)
        XCTAssertTrue(info?[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork === cover)
        let next = Track(id: "two", path: source.path, title: "Two")
        session.publish(track: next, duration: 30, elapsed: 0, isPlaying: true)
        XCTAssertNil(info?[MPMediaItemPropertyArtwork])
        session.clear()
        XCTAssertNil(info)
    }

    func testAlbumShufflePreservesDiscAndTrackOrderAndDoesNotGroupUnknownAlbums() {
        let tracks = [
            Track(id: "a2", path: "/a2", title: "Two", album: "A", albumArtist: "Artist", trackNumber: 2, discNumber: 1),
            Track(id: "b", path: "/b", title: "B", album: "B", albumArtist: "Artist", trackNumber: 1),
            Track(id: "a1", path: "/a1", title: "One", album: "A", albumArtist: "Artist", trackNumber: 1, discNumber: 1),
            Track(id: "a3", path: "/a3", title: "Three", album: "A", albumArtist: "Artist", trackNumber: 1, discNumber: 2),
            Track(id: "unknown", path: "/unknown", title: "Unknown")
        ]
        for _ in 0..<20 {
            let shuffled = QueueOrdering.shuffled(tracks, mode: .albums)
            XCTAssertEqual(Set(shuffled.map(\.id)), Set(tracks.map(\.id)))
            let indices = shuffled.indices.filter { shuffled[$0].album == "A" }
            XCTAssertEqual(indices, Array(indices.first!...indices.last!))
            XCTAssertEqual(indices.map { shuffled[$0].id }, ["a1", "a2", "a3"])
        }
        XCTAssertEqual(QueueOrdering.shuffled(tracks, mode: .off), tracks)
    }

    func testPCMReaderBoundsBuffersAndConvertsSampleRateWithoutLoadingWholeFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeAudio(at: url, sampleRate: 44_100, seconds: 2)
        let reader = PCMReader()
        var frames: UInt64 = 0
        var chunks = 0
        while let buffer = try await reader.read(path: url.path, key: "test", start: 0) {
            XCTAssertLessThanOrEqual(buffer.frameLength, PCMReader.framesPerBuffer)
            XCTAssertEqual(buffer.format.channelCount, 2)
            XCTAssertEqual(buffer.format.sampleRate, 48_000)
            frames += UInt64(buffer.frameLength)
            chunks += 1
            XCTAssertLessThan(chunks, 100)
        }
        XCTAssertGreaterThan(chunks, 1)
        XCTAssertEqual(Double(frames), 96_000, accuracy: 2)
        let firstAfterSeek = try await reader.read(path: url.path, key: "seek", start: 1.0)
        XCTAssertNotNil(firstAfterSeek)
        var remaining = UInt64(firstAfterSeek!.frameLength)
        while let buffer = try await reader.read(path: url.path, key: "seek", start: 1.0) {
            remaining += UInt64(buffer.frameLength)
        }
        XCTAssertEqual(Double(remaining), 48_000, accuracy: 2)
    }

    func testShuffleStartsWithSelectedTrackWithoutDroppingEarlierRandomizedTracks() {
        let tracks = (0..<40).map { Track(id: "\($0)", path: "/\($0)", title: "\($0)") }
        let shuffled = QueueOrdering.shuffled(tracks, mode: .tracks, startingWith: "23")
        XCTAssertEqual(shuffled.first?.id, "23")
        XCTAssertEqual(Set(shuffled.map(\.id)), Set(tracks.map(\.id)))
    }

    func testMalformedAudioReportsErrorInsteadOfCrashing() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not audio".utf8).write(to: url)
        do {
            _ = try await PCMReader().read(path: url.path, key: "bad", start: 0)
            XCTFail("Malformed media should fail decoding")
        } catch { XCTAssertNotNil(error as NSError) }
    }

    func testPCMReaderRejectsNonFiniteAndOverflowingSeekPositions() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try makeAudio(at: url, sampleRate: 44_100, seconds: 0.1)
        let reader = PCMReader()
        for (index, position) in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude].enumerated() {
            do {
                _ = try await reader.read(path: url.path, key: "invalid-\(index)", start: position)
                XCTFail("Invalid seek positions should throw instead of trapping during frame conversion")
            } catch { XCTAssertNotNil(error as NSError) }
        }
        let recovered = try await reader.read(path: url.path, key: "recovered", start: 0)
        XCTAssertNotNil(recovered, "A rejected seek must not poison subsequent decoding")
    }

    func testAACDecoderHonorsValidFrameCount() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "m4a", subdirectory: "Fixtures"))
        let reader = PCMReader()
        var frames: UInt64 = 0
        do {
            while let buffer = try await reader.read(path: url.path, key: "aac", start: 0) { frames += UInt64(buffer.frameLength) }
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == 1718449215 {
            throw XCTSkip("Apple's compressed-audio codec service is unavailable in this execution sandbox (fmt?). Run this test outside the sandbox.")
        }
        XCTAssertEqual(Double(frames), 14_400, accuracy: 2, "The AAC fixture contains 0.3 seconds plus encoder priming/padding; only valid audio should be decoded.")
    }

    @MainActor
    func testRestorationAndSettingsDoNotStartPlayback() throws {
        let defaults = MemoryDefaults()
        let player = PlaybackController(defaults: defaults, reader: StubAudioDecoder(), output: FakeAudioOutput(), media: RecordingMediaSession())
        player.volume = 0.4
        player.eqEnabled = true
        player.eqGains = [1, 2, 3, 4, 5, 4, 3, 2, 1, 0]
        player.repeatMode = .all
        let track = Track(id: "restore", path: "/does-not-exist.mp3", title: "Restored", duration: 180)
        player.restore(tracks: [track], elapsed: 42)
        XCTAssertEqual(player.currentTrack?.id, "restore")
        XCTAssertEqual(player.elapsed, 42)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.errorMessage, "Restore must not try to open the nonexistent file")
        let unavailable = Track(id: "missing", path: "/missing.mp3", title: "Missing", isAvailable: false)
        player.restore(tracks: [unavailable])
        XCTAssertEqual(player.currentTrack, track, "An unavailable restore target must not partially replace the existing session")
        XCTAssertEqual(player.queue, [track])
        XCTAssertEqual(player.elapsed, 42)
        player.errorMessage = "Existing error"
        player.playNext([unavailable])
        player.addToQueue([])
        XCTAssertEqual(player.errorMessage, "Existing error", "An empty queue edit must not restart playback")
        player.shutdown()
        let restored = PlaybackController(defaults: defaults, reader: StubAudioDecoder(), output: FakeAudioOutput(), media: RecordingMediaSession())
        XCTAssertEqual(restored.volume, 0.4, accuracy: 0.0001)
        XCTAssertTrue(restored.eqEnabled)
        XCTAssertEqual(restored.eqGains, [1, 2, 3, 4, 5, 4, 3, 2, 1, 0])
        XCTAssertEqual(restored.repeatMode, .all)
        restored.shutdown()
    }

    func testMP3GaplessHeaderReadsEncoderDelayAndPadding() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let info = try XCTUnwrap(MP3GaplessInfo.read(url: url))
        XCTAssertEqual(info.encodedFrames, 14_976)
        XCTAssertEqual(info.encoderDelay, 576)
        XCTAssertEqual(info.encoderPadding, 1_170)
        XCTAssertEqual(info.validFrames, 13_230)
        XCTAssertEqual(info.duration, 0.3, accuracy: 0.000001)
        XCTAssertNil(MP3GaplessInfo.parseAudioPrefix(Data([0xff, 0xfb, 0x40, 0xc0])))
        XCTAssertNil(MP3GaplessInfo.parseAudioPrefix(Data(repeating: 0xff, count: 4096)))
    }

    func testMP3TrimDecisionNeverDoubleTrimsCoreAudioManagedFiles() {
        let info = MP3GaplessInfo(encodedFrames: 14_976, encoderDelay: 576, encoderPadding: 1_170, sampleRate: 44_100)
        XCTAssertEqual(info.trimWindow(reportedFrames: 14_976, packetTableValidFrames: nil, decoderDelay: 0), .init(start: 576, count: 13_230))
        XCTAssertEqual(info.trimWindow(reportedFrames: 14_976, packetTableValidFrames: nil, decoderDelay: 529), .init(start: 1_105, count: 13_230))
        XCTAssertNil(info.trimWindow(reportedFrames: 13_230, packetTableValidFrames: nil, decoderDelay: 529))
        XCTAssertNil(info.trimWindow(reportedFrames: 14_976, packetTableValidFrames: 13_230, decoderDelay: 529))
        XCTAssertNil(info.trimWindow(reportedFrames: 15_000, packetTableValidFrames: nil, decoderDelay: 529))
        XCTAssertNil(info.trimWindow(reportedFrames: 14_976, packetTableValidFrames: nil, decoderDelay: 2_000))
    }

    func testMP3DecoderRemovesOnlyEncoderDelayAndPadding() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let reader = PCMReader()
        var frames: UInt64 = 0
        do {
            while let buffer = try await reader.read(path: url.path, key: "mp3", start: 0) { frames += UInt64(buffer.frameLength) }
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain && error.code == 1718449215 {
            throw XCTSkip("Apple's compressed-audio codec service is unavailable in this execution sandbox (fmt?). Run this test outside the sandbox.")
        }
        XCTAssertEqual(Double(frames), 14_400, accuracy: 2)
        var afterSeek: UInt64 = 0
        while let buffer = try await reader.read(path: url.path, key: "seek-mp3", start: 0.1) { afterSeek += UInt64(buffer.frameLength) }
        XCTAssertEqual(Double(afterSeek), 9_600, accuracy: 2)
    }

    private func makeAudio(at url: URL, sampleRate: Double, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let count = AVAudioFrameCount(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        buffer.frameLength = count
        for frame in 0..<Int(count) {
            buffer.floatChannelData![0][frame] = Float(sin(Double(frame) * 2 * .pi * 440 / sampleRate)) * 0.1
        }
        try file.write(from: buffer)
    }
}

/// Test settings remain in memory and never touch the user's preferences.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    init() { super.init(suiteName: "app.cadence.tests.memory")! }
    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
    override func array(forKey defaultName: String) -> [Any]? { values[defaultName] as? [Any] }
    override func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
    override func float(forKey defaultName: String) -> Float { values[defaultName] as? Float ?? 0 }
}
