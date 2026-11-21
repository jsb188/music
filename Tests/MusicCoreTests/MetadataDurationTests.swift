import XCTest
import AVFoundation
@testable import MusicCore

final class MetadataDurationTests: XCTestCase {
    func testHeaderlessMP3TagResizeKeepsPreciseDurationAndAudio() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let input = try FileHandle(forReadingFrom: fixture)
        defer { try? input.close() }
        let offset = try ID3Editor.audioOffset(input)
        try input.seek(toOffset: offset)
        let originalAudio = try XCTUnwrap(input.readToEnd())
        // This fixture's first 182-byte MPEG frame contains only the Xing seek
        // header. Repeating its remaining audio frames produces a long stream
        // without a stored duration, independent of the user's music library.
        guard originalAudio.count > 182 else {
            XCTFail("The bundled MP3 fixture no longer contains its expected frames.")
            return
        }
        XCTAssertEqual(originalAudio.prefix(4), Data([0xFF, 0xFB, 0x40, 0xC0]))
        XCTAssertEqual(originalAudio.subdata(in: 21..<25), Data("Xing".utf8))
        let frames = originalAudio.dropFirst(182)
        var audio = Data()
        for _ in 0..<1024 { audio.append(contentsOf: frames) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("padded.mp3")
        let padding = 65_536
        let size = Data([UInt8((padding >> 21) & 127), UInt8((padding >> 14) & 127),
                         UInt8((padding >> 7) & 127), UInt8(padding & 127)])
        let original = Data([0x49, 0x44, 0x33, 3, 0, 0]) + size + Data(repeating: 0, count: padding) + audio
        try original.write(to: file)
        let digest = try MetadataIO.audioDigest(file, mp3: true)
        let options = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        let originalDuration = try await AVURLAsset(url: file, options: options).load(.duration).seconds
        XCTAssertGreaterThan(originalDuration, 300)

        // On the affected macOS version, rewriting this padding changes the
        // estimated duration by over a second despite identical audio. Precise
        // timing must allow the edit; approximate estimates are OS-dependent.
        let track = Track(id: "fixture", path: file.path, title: "Updated title")
        try await MetadataEditor.write(url: file, edit: MetadataEdit(track: track))

        let updated = try Data(contentsOf: file)
        XCTAssertLessThan(updated.count, original.count)
        XCTAssertEqual(updated.suffix(audio.count), audio)
        XCTAssertEqual(try MetadataIO.audioDigest(file, mp3: true), digest)
        let duration = try await AVURLAsset(url: file, options: options).load(.duration).seconds
        XCTAssertEqual(duration, originalDuration, accuracy: 0.000_001)
        let stored = try ID3Editor.readTrackMetadata(at: file, track: Track(id: "fixture", path: file.path, title: ""))
        XCTAssertEqual(stored.title, track.title)
    }
}
