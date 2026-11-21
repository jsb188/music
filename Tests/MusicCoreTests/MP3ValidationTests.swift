import XCTest
import AVFoundation
import CryptoKit
@testable import MusicCore

final class MP3ValidationTests: XCTestCase {
    func testReportedFileCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["MUSIC_METADATA_MP3_SAMPLE"] else {
            throw XCTSkip("Set MUSIC_METADATA_MP3_SAMPLE to check a temporary copy of a reported MP3")
        }
        let source = URL(fileURLWithPath: path)
        let sourceHash = SHA256.hash(data: try Data(contentsOf: source))
        defer {
            XCTAssertEqual(try? SHA256.hash(data: Data(contentsOf: source)), sourceHash,
                           "The user's original must remain unchanged")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("original.mp3")
        try FileManager.default.copyItem(at: source, to: copy)
        let scanned = try await TrackMetadataReader.readTrack(at: copy, id: "validation-copy")
        let track = try ID3Editor.readTrackMetadata(at: copy, track: scanned)
        var edit = MetadataEdit(track: track)
        edit.title = "Metadata validation copy"
        let expected = try MetadataIO.audioDigest(copy, mp3: true)
        let options = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        let originalDuration = try await AVURLAsset(url: copy, options: options).load(.duration).seconds
        try await MetadataEditor.write(url: copy, edit: edit)
        XCTAssertEqual(try MetadataIO.audioDigest(copy, mp3: true), expected)
        let duration = try await AVURLAsset(url: copy, options: options).load(.duration).seconds
        XCTAssertEqual(duration, originalDuration, accuracy: 0.001)
        let updated = try ID3Editor.readTrackMetadata(at: copy, track: track)
        XCTAssertEqual(updated.title, edit.title)
        XCTAssertEqual(updated.album, track.album)
        XCTAssertEqual(updated.artist, track.artist)
    }
}
