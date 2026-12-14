import XCTest
import AVFoundation
import AppKit
import Darwin
import CryptoKit
@testable import MusicCore

final class MetadataEditorTests: XCTestCase {
    // Some older v2.3 tags contain a three-character CM1 identifier padded
    // with NUL, but otherwise use the normal ten-byte v2.3 frame header.
    private func v23Frame(_ id: String, _ payload: Data, flags: [UInt8] = [0, 0]) -> Data {
        Data(id.utf8) + Data.number(UInt64(payload.count)) + Data(flags) + payload
    }

    private func v23Fixture(_ body: Data) throws -> (file: URL, audio: Data) {
        let file = try fixture("mp3"), originalAudio = try audio(file)
        let tag = Data("ID3".utf8) + Data([3, 0, 0]) + Data.number(UInt64(body.count), syncSafe: true) + body
        try (tag + originalAudio).write(to: file)
        return (file, originalAudio)
    }

    // Independent boundary parser also exposes the nonstandard identifier so
    // tests can compare every untouched frame byte-for-byte.
    private func v23Frames(_ file: URL) throws -> [(id: String, raw: Data)] {
        let bytes = try Data(contentsOf: file)
        let end = 10 + Int(try bytes.number(6, syncSafe: true))
        guard end <= bytes.count else { throw MetadataError.malformed }
        var cursor = 10, result: [(id: String, raw: Data)] = []
        while cursor < end, bytes[cursor] != 0 {
            guard cursor + 10 <= end else { throw MetadataError.malformed }
            let next = cursor + 10 + Int(try bytes.number(cursor + 4))
            guard next <= end else { throw MetadataError.malformed }
            let id = try XCTUnwrap(String(data: bytes[cursor..<(cursor + 4)], encoding: .ascii))
            result.append((id, bytes.slice(cursor..<next)))
            cursor = next
        }
        guard bytes[cursor..<end].allSatisfy({ $0 == 0 }) else { throw MetadataError.malformed }
        return result
    }

    func testID3Version23PreservesNullPaddedCM1AcrossRepeatedBatchEdits() async throws {
        let legacy = v23Frame("CM1\0", Data([0]) + Data("VBR".utf8))
        let unknown = v23Frame("PRIV", Data("owner\0private data".utf8))
        // Put editable metadata after CM1 too: accepting it must keep parsing,
        // rather than treating the rest of the tag as disposable padding.
        let body = v23Frame("TIT2", Data([0]) + Data("Clear The Area".utf8)) + legacy + unknown
            + v23Frame("TPE1", Data([0]) + Data("Original artist".utf8)) + Data(repeating: 0, count: 100)
        let initial = try v23Fixture(body)
        let track = Track(id: "cm1", path: initial.file.path, title: "Stale title", artist: "Stale artist")
        let direct = try ID3Editor.readTrackMetadata(at: initial.file, track: track)
        XCTAssertEqual(direct.title, "Clear The Area")
        XCTAssertEqual(direct.artist, "Original artist")
        for title in ["Updated title", "Edited again"] {
            var changes = MetadataChanges(); changes.title = title
            let result = await MetadataEditor.write(tracks: [track], changes: changes)
            XCTAssertTrue(result.failures.isEmpty, result.failures.map(\.message).joined(separator: "; "))
            XCTAssertEqual(result.successfulPaths, [initial.file.path])
            let updated = try ID3Editor.readTrackMetadata(at: initial.file, track: track)
            XCTAssertEqual(updated.title, title)
            XCTAssertEqual(updated.artist, "Original artist")
            let frames = try v23Frames(initial.file)
            XCTAssertEqual(frames.filter { ["CM1\0", "PRIV"].contains($0.id) }.map(\.raw), [legacy, unknown])
            XCTAssertEqual(try Data(contentsOf: initial.file)[3], 3)
            XCTAssertEqual(try audio(initial.file), initial.audio)
            let exposedTitle = try await commonText(initial.file, .commonKeyTitle)
            XCTAssertEqual(exposedTitle, title)
        }
    }

    func testSpacePaddedCM1SurvivesArtworkEdit() throws {
        let legacy = v23Frame("CM1 ", Data([0]) + Data("Exact Audio Copy".utf8))
        let initial = try v23Fixture(legacy)
        var values = edit(initial.file)
        values.artwork = Data([0xff, 0xd8, 0xff, 0xd9])
        let tag = try ID3Editor.tag(legacy, version: 3, edit: values)
        XCTAssertEqual(tag.slice(10..<(10 + legacy.count)), legacy)
    }

    func testCM1CompatibilityStillRejectsUnsafeStructuresWithoutChangingSource() async throws {
        let payload = Data([0]) + Data("VBR".utf8)
        let valid = v23Frame("CM1\0", payload)
        let malformed = [
            Data(valid.dropLast()), // Declared size extends beyond the tag.
            v23Frame("CM2\0", payload), // No general relaxation of frame IDs.
            v23Frame("cm1\0", payload),
            v23Frame("CM1\0", payload, flags: [0, 1]),
            v23Frame("CM1\0", payload, flags: [1, 0]),
            valid + Data([0, 0, 1]), // Nonzero bytes inside padding.
            valid + v23Frame("CHAP", payload) // Existing byte-position safeguard.
        ]
        for body in malformed {
            let initial = try v23Fixture(body), before = try Data(contentsOf: initial.file)
            var changes = MetadataChanges(); changes.title = "Must not save"
            let result = await MetadataEditor.write(tracks: [Track(id: "unsafe", path: initial.file.path, title: "")], changes: changes)
            XCTAssertTrue(result.successfulPaths.isEmpty)
            XCTAssertEqual(result.failures.count, 1)
            XCTAssertEqual(try Data(contentsOf: initial.file), before)
            XCTAssertThrowsError(try ID3Editor.tag(body, version: 3, edit: edit(initial.file)))
        }
        XCTAssertThrowsError(try ID3Editor.tag(valid, version: 4, edit: edit(URL(fileURLWithPath: "/unused.mp3"))))
    }

    func testID3Version23CM1RealFileCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["MUSIC_METADATA_CM1_SAMPLE"], !path.isEmpty else {
            throw XCTSkip("Set MUSIC_METADATA_CM1_SAMPLE to verify a temporary copy of the reported file")
        }
        let source = URL(fileURLWithPath: path), before = try Data(contentsOf: source)
        let originalFrames = try v23Frames(source)
        XCTAssertTrue(originalFrames.contains { ["CM1\0", "CM1 "].contains($0.id) })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        let originalAudio = try audio(copy)
        let track = try await TrackMetadataReader.readTrack(at: copy, id: "real-cm1-copy")
        let artwork = try await v22Artwork(.png)
        var changes = MetadataChanges()
        changes.artwork = artwork
        let result = await MetadataEditor.write(tracks: [track], changes: changes)
        XCTAssertTrue(result.failures.isEmpty, result.failures.map(\.message).joined(separator: "; "))
        XCTAssertEqual(result.successfulPaths, [copy.path])
        let updated = try await TrackMetadataReader.readTrack(at: copy, id: track.id)
        XCTAssertEqual(updated.title, track.title)
        XCTAssertEqual(updated.artist, track.artist)
        XCTAssertEqual(updated.album, track.album)
        XCTAssertEqual(updated.albumArtist, track.albumArtist)
        XCTAssertEqual(updated.trackNumber, track.trackNumber)
        XCTAssertEqual(updated.trackTotal, track.trackTotal)
        XCTAssertEqual(updated.discNumber, track.discNumber)
        XCTAssertEqual(updated.discTotal, track.discTotal)
        let frames = try v23Frames(copy)
        XCTAssertEqual(frames.first { $0.id == "APIC" }?.raw.suffix(artwork.count), artwork)
        let editable = Set(["TIT2", "TPE1", "TALB", "TPE2", "TRCK", "TPOS", "APIC"])
        XCTAssertEqual(try v23Frames(copy).filter { !editable.contains($0.id) }.map(\.raw),
                       originalFrames.filter { !editable.contains($0.id) }.map(\.raw))
        XCTAssertEqual(try audio(copy), originalAudio)
        XCTAssertEqual(try Data(contentsOf: source), before, "The user's original must remain untouched")
    }

    func testEmptyPlaceholderFramesAcrossID3Versions() throws {
        for version: UInt8 in [2, 3, 4] {
            let urlID = version == 2 ? "WAF" : "WOAF"
            let titleID = version == 2 ? "TT2" : "TIT2"
            func frame(_ id: String, _ payload: Data) -> Data {
                Data(id.utf8) + Data.number(UInt64(payload.count), count: version == 2 ? 3 : 4, syncSafe: version == 4)
                    + (version == 2 ? Data() : Data([0, 0])) + payload
            }
            for payload in [Data(), Data([0]), Data([1])] {
                let placeholder = frame(urlID, Data())
                let body = placeholder + frame(titleID, payload)
                let file = try fixture("mp3")
                let originalAudio = try audio(file)
                let header = Data("ID3".utf8) + Data([version, 0, 0]) + Data.number(UInt64(body.count), syncSafe: true)
                try (header + body + originalAudio).write(to: file)
                let track = try ID3Editor.readTrackMetadata(at: file, track: Track(id: "", path: file.path, title: "stale"))
                XCTAssertEqual(track.title, "")
                let output = try ID3Editor.tag(body, version: version, edit: edit(file))
                XCTAssertEqual(output.subdata(in: 10..<(10 + placeholder.count)), placeholder)
                // Truncation must still be rejected.
                XCTAssertThrowsError(try ID3Editor.tag(frame(titleID, Data([0, 65])).dropLast(), version: version, edit: edit(file)))
            }
        }
    }

    private func fixture(_ ext: String) throws -> URL {
        let source = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: ext, subdirectory: "Fixtures"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("song.\(ext)")
        try FileManager.default.copyItem(at: source, to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return file
    }
    private func edit(_ file: URL) -> MetadataEdit {
        var result = MetadataEdit(track: Track(id: "fixture", path: file.path, title: "새로운 제목 🎵", artist: "New artist", album: "New album", albumArtist: "Various artists", trackNumber: 3, trackTotal: 12, discNumber: 1, discTotal: 2))
        result.artwork = nil
        return result
    }
    private func commonText(_ file: URL, _ key: AVMetadataKey) async throws -> String? {
        let items = try await AVURLAsset(url: file).load(.commonMetadata)
        guard let item = items.first(where: { $0.commonKey == key }) else { return nil }
        return try await item.load(.stringValue)
    }
    private func audio(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        if file.pathExtension == "mp3" {
            let offset = try ID3Editor.audioOffset(handle)
            try handle.seek(toOffset: offset); return try handle.readToEnd() ?? Data()
        }
        var result = Data()
        for atom in try MP4Editor.locations(handle) where atom.type == "mdat" {
            try handle.seek(toOffset: atom.offset + UInt64(atom.header))
            result.append(try XCTUnwrap(handle.read(upToCount: Int(atom.size) - atom.header)))
        }
        return result
    }

    // Build v2.2 input independently of the production writer: three identifier
    // bytes, a 24-bit big-endian body size, and no per-frame flags.
    private func v22Frame(_ id: String, _ payload: Data) -> Data {
        precondition(id.utf8.count == 3 && payload.count <= 0xFF_FFFF)
        let size = payload.count
        return Data(id.utf8) + Data([UInt8(size >> 16), UInt8((size >> 8) & 255), UInt8(size & 255)]) + payload
    }

    private func v22Text(_ id: String, _ text: String) throws -> Data {
        v22Frame(id, Data([0]) + (try XCTUnwrap(text.data(using: .isoLatin1))) + Data([0]))
    }

    private func v22Tag(_ frames: [Data], flags: UInt8 = 0) -> Data {
        let body = frames.reduce(into: Data()) { $0.append($1) } + Data(repeating: 0, count: 32)
        let size = body.count
        let encodedSize = Data([UInt8((size >> 21) & 127), UInt8((size >> 14) & 127),
                                UInt8((size >> 7) & 127), UInt8(size & 127)])
        return Data("ID3".utf8) + Data([2, 0, flags]) + encodedSize + body
    }

    private func v22Fixture(_ frames: [Data], flags: UInt8 = 0) throws -> (file: URL, audio: Data) {
        let file = try fixture("mp3"), originalAudio = try audio(file)
        try (v22Tag(frames, flags: flags) + originalAudio).write(to: file)
        return (file, originalAudio)
    }

    private func v22Frames(_ file: URL) throws -> [(id: String, payload: Data, raw: Data)] {
        let bytes = try Data(contentsOf: file)
        guard bytes.count >= 10, bytes.prefix(6) == Data([0x49, 0x44, 0x33, 2, 0, 0]),
              bytes[6..<10].allSatisfy({ $0 < 128 }) else { throw MetadataError.malformed }
        let end = 10 + bytes[6..<10].reduce(0) { ($0 << 7) | Int($1) }
        guard end <= bytes.count else { throw MetadataError.malformed }
        var result: [(id: String, payload: Data, raw: Data)] = [], cursor = 10
        while cursor < end, bytes[cursor] != 0 {
            guard cursor + 6 <= end else { throw MetadataError.malformed }
            let count = bytes[(cursor + 3)..<(cursor + 6)].reduce(0) { ($0 << 8) | Int($1) }
            guard count > 0, cursor + 6 + count <= end,
                  let id = String(data: bytes[cursor..<(cursor + 3)], encoding: .ascii) else { throw MetadataError.malformed }
            result.append((id, Data(bytes[(cursor + 6)..<(cursor + 6 + count)]), Data(bytes[cursor..<(cursor + 6 + count)])))
            cursor += 6 + count
        }
        guard bytes[cursor..<end].allSatisfy({ $0 == 0 }) else { throw MetadataError.malformed }
        return result
    }

    @MainActor
    private func v22Artwork(_ type: NSBitmapImageRep.FileType) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                                   bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.bitmapData?.initialize(repeating: 128, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        return try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
    }

    func testTitleCleanupRemovesOnePrefixWithoutErasingNumericOrEmptyTitles() {
        for original in ["01 Song", "01 - Song", "1 Song", "1 - Song", "01\t-  Song"] {
            XCTAssertEqual(TrackTitleCleanup(title: original)?.title, "Song")
            XCTAssertEqual(TrackTitleCleanup(title: original)?.trackNumber, 1)
        }
        for (original, number) in [("02. Title", 2), ("2. Title", 2), ("17. Title", 17), ("004 - Title", 4)] {
            XCTAssertEqual(TrackTitleCleanup(title: original)?.title, "Title")
            XCTAssertEqual(TrackTitleCleanup(title: original)?.trackNumber, number)
        }
        for original in ["", "Song", "1984", "001", "01  ", "05 -", "05 -   ", "1-800-Song", "1st Song", "０１ Song", "1️⃣ Song", "02.", "02.  ", "2.5", "02.Title"] {
            XCTAssertNil(TrackTitleCleanup(title: original), original)
        }
        XCTAssertEqual(TrackTitleCleanup(title: "01 02 - Song")?.title, "02 - Song")
        XCTAssertEqual(TrackTitleCleanup(title: "01 - - Song ")?.title, "- Song ")
        XCTAssertEqual(TrackTitleCleanup(title: "65535 Song")?.trackNumber, 65535)
        for original in ["0 Song", "65536 Song", "9999999999999999999999999999 Song"] {
            XCTAssertEqual(TrackTitleCleanup(title: original)?.title, "Song")
            XCTAssertNil(TrackTitleCleanup(title: original)?.trackNumber)
        }
    }

    func testInferredNumberOnlyFillsMissingValueAndExplicitOverridesWin() {
        let missing = Track(id: "missing", path: "/missing.mp3", title: "Original")
        var numbered = missing
        numbered.trackNumber = 5
        var cleanup = MetadataChanges()
        cleanup.title = "Cleaned"
        cleanup.inferredTrackNumber = 8
        cleanup.artist = "Preserved edit"
        XCTAssertFalse(cleanup.isEmpty)
        XCTAssertEqual(cleanup.applying(to: missing).trackNumber, 8)
        XCTAssertEqual(cleanup.applying(to: numbered).trackNumber, 5)

        var manual = MetadataChanges()
        manual.title = "Manual title"
        manual.trackNumber = 0
        manual.inferredTrackNumber = 12
        manual.artwork = Data()
        let combined = cleanup.merging(manual)
        XCTAssertEqual(combined.title, "Manual title")
        XCTAssertEqual(combined.artist, "Preserved edit")
        XCTAssertEqual(combined.inferredTrackNumber, 12)
        XCTAssertEqual(combined.artwork, Data())
        XCTAssertEqual(combined.applying(to: missing).trackNumber, 0)
        XCTAssertEqual(combined.applying(to: numbered).trackNumber, 0)
        var inferredOnly = MetadataChanges()
        inferredOnly.inferredTrackNumber = 1
        XCTAssertFalse(inferredOnly.isEmpty)
    }

    func testPerTrackCleanupUsesFreshNumbersAndPreservesDistinctTitlesAndAudio() async throws {
        var snapshots: [Track] = []
        var changesByID: [String: MetadataChanges] = [:]
        var originalAudio: [String: Data] = [:]
        var untouched: Data?
        for (index, ext) in ["mp3", "m4a", "mp3"].enumerated() {
            let file = try fixture(ext)
            var track = Track(id: "track-\(index)", path: file.path,
                              title: ["01 First song", "02 - Second song", "Already clean"][index],
                              artist: "Artist \(index)", album: "Album \(index)",
                              trackNumber: index == 1 ? 5 : 0, trackTotal: 12)
            try await MetadataEditor.write(url: file, edit: MetadataEdit(track: track))
            originalAudio[track.path] = try audio(file)
            if let cleanup = TrackTitleCleanup(title: track.title) {
                var perTrack = MetadataChanges()
                perTrack.title = cleanup.title
                perTrack.inferredTrackNumber = cleanup.trackNumber
                changesByID[track.id] = perTrack
            } else {
                untouched = try Data(contentsOf: file)
            }
            // Deliberately disagree with the file, simulating an old selection.
            track.trackNumber = index == 0 ? 99 : 0
            snapshots.append(track)
        }

        let result = await MetadataEditor.write(tracks: snapshots, changes: MetadataChanges(), perTrackChanges: changesByID)
        XCTAssertEqual(result.successfulPaths, snapshots.prefix(2).map(\.path))
        XCTAssertTrue(result.failures.isEmpty)
        for (index, snapshot) in snapshots.enumerated() {
            let file = URL(fileURLWithPath: snapshot.path)
            let updated = try await TrackMetadataReader.readTrack(at: file, id: snapshot.id)
            XCTAssertEqual(updated.title, ["First song", "Second song", "Already clean"][index])
            XCTAssertEqual(updated.trackNumber, [1, 5, 0][index])
            XCTAssertEqual(updated.trackTotal, 12)
            XCTAssertEqual(updated.artist, snapshot.artist)
            XCTAssertEqual(updated.album, snapshot.album)
            XCTAssertEqual(try audio(file), originalAudio[snapshot.path])
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: snapshots[2].path)), untouched)

        var manual = MetadataChanges()
        manual.title = "Manual title"
        manual.trackNumber = 7
        let override = await MetadataEditor.write(tracks: [snapshots[0]], changes: manual, perTrackChanges: changesByID)
        XCTAssertEqual(override.successfulPaths, [snapshots[0].path])
        let updated = try await TrackMetadataReader.readTrack(at: URL(fileURLWithPath: snapshots[0].path), id: snapshots[0].id)
        XCTAssertEqual(updated.title, "Manual title")
        XCTAssertEqual(updated.trackNumber, 7)
        XCTAssertEqual(try audio(URL(fileURLWithPath: snapshots[0].path)), originalAudio[snapshots[0].path])
    }

    func testCleanupDoesNotSilentlyChangeTrackTotalToFitInferredNumber() async throws {
        let file = try fixture("mp3")
        let track = Track(id: "limited", path: file.path, title: "03 Song", trackTotal: 2)
        try await MetadataEditor.write(url: file, edit: MetadataEdit(track: track))
        let before = try Data(contentsOf: file)
        var cleanup = MetadataChanges()
        cleanup.title = "Song"
        cleanup.inferredTrackNumber = 3
        let result = await MetadataEditor.write(tracks: [track], changes: MetadataChanges(), perTrackChanges: [track.id: cleanup])
        XCTAssertTrue(result.successfulPaths.isEmpty)
        XCTAssertEqual(result.failures.map(\.path), [file.path])
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testBatchChangesPreserveEachTracksUnchangedFieldsAndSupportClearing() {
        let tracks = [
            Track(id: "one", path: "/one.mp3", title: "First", artist: "Artist one", album: "Album one", albumArtist: "Original", trackNumber: 2, trackTotal: 8, discNumber: 1, discTotal: 2),
            Track(id: "two", path: "/two.m4a", title: "Second", artist: "Artist two", album: "Album two", albumArtist: "Other", trackNumber: 6, trackTotal: 10, discNumber: 2, discTotal: 3)
        ]
        var changes = MetadataChanges()
        XCTAssertTrue(changes.isEmpty)
        changes.artist = "Shared artist"
        changes.albumArtist = ""
        changes.trackTotal = 0
        XCTAssertFalse(changes.isEmpty)
        for track in tracks {
            let value = changes.applying(to: track)
            XCTAssertEqual(value.artist, "Shared artist")
            XCTAssertEqual(value.albumArtist, "")
            XCTAssertEqual(value.trackTotal, 0)
            XCTAssertEqual(value.title, track.title)
            XCTAssertEqual(value.album, track.album)
            XCTAssertEqual(value.trackNumber, track.trackNumber)
            XCTAssertEqual(value.discNumber, track.discNumber)
            XCTAssertEqual(value.discTotal, track.discTotal)
            XCTAssertNil(value.artwork)
        }
        changes.artwork = Data()
        XCTAssertEqual(changes.applying(to: tracks[0]).artwork, Data())
    }

    @MainActor
    func testBatchWritesBothFormatsWithoutReplacingUnchangedValuesOrAudio() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
                                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let artwork = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        var tracks: [Track] = []
        var originalAudio: [String: Data] = [:]
        for (index, ext) in ["mp3", "m4a"].enumerated() {
            let file = try fixture(ext)
            let track = Track(id: ext, path: file.path, title: "Title \(ext)", artist: "Artist \(ext)",
                              album: "Album \(ext)", albumArtist: "Album artist \(ext)",
                              trackNumber: index + 1, trackTotal: 12, discNumber: index + 1, discTotal: 2)
            var initial = MetadataEdit(track: track)
            initial.artwork = artwork
            try await MetadataEditor.write(url: file, edit: initial)
            originalAudio[track.path] = try audio(file)
            tracks.append(track)
        }

        var changes = MetadataChanges()
        changes.artist = "Shared artist"
        changes.albumArtist = ""
        let result = await MetadataEditor.write(tracks: tracks, changes: changes)
        XCTAssertEqual(result.successfulPaths, tracks.map(\.path))
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(result.cancelled)
        var refreshedTracks: [Track] = []
        for track in tracks {
            let file = URL(fileURLWithPath: track.path)
            let updated = try await TrackMetadataReader.readTrack(at: file, id: track.id)
            XCTAssertEqual(updated.artist, "Shared artist")
            XCTAssertEqual(updated.albumArtist, "")
            XCTAssertEqual(updated.title, track.title)
            XCTAssertEqual(updated.album, track.album)
            XCTAssertEqual(updated.trackNumber, track.trackNumber)
            XCTAssertEqual(updated.trackTotal, track.trackTotal)
            XCTAssertEqual(updated.discNumber, track.discNumber)
            XCTAssertEqual(updated.discTotal, track.discTotal)
            refreshedTracks.append(updated)
            XCTAssertEqual(try audio(file), originalAudio[track.path])
            let metadata = try await AVURLAsset(url: file).load(.commonMetadata)
            let item = try XCTUnwrap(metadata.first { $0.commonKey == .commonKeyArtwork })
            let retainedArtwork = try await item.load(.dataValue)
            XCTAssertEqual(retainedArtwork, artwork)
        }

        changes = MetadataChanges()
        changes.artwork = Data()
        let removal = await MetadataEditor.write(tracks: refreshedTracks, changes: changes)
        XCTAssertEqual(removal.successfulPaths, tracks.map(\.path))
        for track in tracks {
            let file = URL(fileURLWithPath: track.path)
            let metadata = try await AVURLAsset(url: file).load(.commonMetadata)
            XCTAssertFalse(metadata.contains { $0.commonKey == .commonKeyArtwork })
            XCTAssertEqual(try audio(file), originalAudio[track.path])
        }
    }

    func testBatchFailureDoesNotPreventLaterFilesFromSaving() async throws {
        let file = try fixture("mp3")
        let track = Track(id: "valid", path: file.path, title: "Surviving track")
        let original = try await TrackMetadataReader.readTrack(at: file, id: track.id)
        let missing = Track(id: "missing", path: file.deletingLastPathComponent().appendingPathComponent("missing.mp3").path,
                            title: "Missing track")
        var changes = MetadataChanges()
        changes.artist = "Saved after failure"
        let originalAudio = try audio(file)
        let result = await MetadataEditor.write(tracks: [missing, track], changes: changes)
        XCTAssertEqual(result.successfulPaths, [track.path])
        XCTAssertEqual(result.failures.map(\.path), [missing.path])
        XCTAssertFalse(try XCTUnwrap(result.failures.first).message.isEmpty)
        XCTAssertFalse(result.cancelled)
        let updated = try await TrackMetadataReader.readTrack(at: file, id: track.id)
        XCTAssertEqual(updated.artist, "Saved after failure")
        XCTAssertEqual(updated.title, original.title)
        XCTAssertEqual(try audio(file), originalAudio)
    }

    func testBatchRetryReadsUntouchedValuesFromFileInsteadOfStaleSelection() async throws {
        for ext in ["mp3", "m4a"] {
            let file = try fixture(ext)
            let original = try await TrackMetadataReader.readTrack(at: file, id: ext)
            let originalAudio = try audio(file)
            var artistChange = MetadataChanges()
            artistChange.artist = "Artist saved by first attempt"
            let first = await MetadataEditor.write(tracks: [original], changes: artistChange)
            XCTAssertEqual(first.successfulPaths, [file.path])

            var albumChange = MetadataChanges()
            albumChange.album = "Album saved by retry"
            // Deliberately reuse the original selection, as an open editor does.
            let retry = await MetadataEditor.write(tracks: [original], changes: albumChange)
            XCTAssertEqual(retry.successfulPaths, [file.path])
            let updated = try await TrackMetadataReader.readTrack(at: file, id: ext)
            XCTAssertEqual(updated.artist, artistChange.artist)
            XCTAssertEqual(updated.album, albumChange.album)
            XCTAssertEqual(updated.title, original.title)
            XCTAssertEqual(updated.trackNumber, original.trackNumber)
            XCTAssertEqual(try audio(file), originalAudio)
        }
    }

    func testBatchPreservesID3TextEncodingsAndNumberPairs() async throws {
        let encodings: [(UInt8, UInt8, String.Encoding)] = [
            (3, 0, .isoLatin1), (3, 1, .utf16), (4, 2, .utf16BigEndian), (4, 3, .utf8)
        ]
        for (version, byte, encoding) in encodings {
            let file = try fixture("mp3")
            let originalAudio = try audio(file)
            var frames = Data()
            for (id, text) in [("TIT2", "Café"), ("TPE1", "Original artist"), ("TRCK", "3/9"), ("TPOS", "2/4")] {
                let terminator = Data(repeating: 0, count: byte == 1 || byte == 2 ? 2 : 1)
                let value = Data([byte]) + (try XCTUnwrap(text.data(using: encoding))) + terminator
                frames.append(Data(id.utf8))
                frames.append(Data.number(UInt64(value.count), syncSafe: version == 4))
                frames.append(contentsOf: [0, 0])
                frames.append(value)
            }
            let tag = Data("ID3".utf8) + Data([version, 0, 0]) + Data.number(UInt64(frames.count), syncSafe: true) + frames
            try (tag + originalAudio).write(to: file)
            let staleSelection = Track(id: "stale", path: file.path, title: "Wrong snapshot title")
            var changes = MetadataChanges()
            changes.album = "New album"
            let result = await MetadataEditor.write(tracks: [staleSelection], changes: changes)
            XCTAssertEqual(result.successfulPaths, [file.path])
            let updated = try ID3Editor.readTrackMetadata(at: file, track: Track(id: "read", path: file.path, title: ""))
            XCTAssertEqual(updated.title, "Café")
            XCTAssertEqual(updated.artist, "Original artist")
            XCTAssertEqual(updated.album, "New album")
            XCTAssertEqual(updated.trackNumber, 3)
            XCTAssertEqual(updated.trackTotal, 9)
            XCTAssertEqual(updated.discNumber, 2)
            XCTAssertEqual(updated.discTotal, 4)
            XCTAssertEqual(try Data(contentsOf: file)[3], version)
            XCTAssertEqual(try audio(file), originalAudio)
        }
    }

    func testBatchRejectsUnreadableTextWithoutChangingFile() async throws {
        let file = try fixture("mp3")
        let originalAudio = try audio(file)
        let value = Data([3]) + Data("3/not-a-number".utf8)
        let frame = Data("TRCK".utf8) + Data.number(UInt64(value.count), syncSafe: true) + Data([0, 0]) + value
        let tag = Data("ID3".utf8) + Data([4, 0, 0]) + Data.number(UInt64(frame.count), syncSafe: true) + frame
        let before = tag + originalAudio
        try before.write(to: file)
        var changes = MetadataChanges()
        changes.artist = "Must not erase unreadable numbering"
        let result = await MetadataEditor.write(tracks: [Track(id: "bad", path: file.path, title: "")], changes: changes)
        XCTAssertTrue(result.successfulPaths.isEmpty)
        XCTAssertEqual(result.failures.map(\.path), [file.path])
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testBatchEditDoesNotWriteFilenameFallbackIntoAnAbsentTitle() async throws {
        for ext in ["mp3", "m4a"] {
            let file = try fixture(ext)
            var initial = edit(file)
            initial.title = ""
            try await MetadataEditor.write(url: file, edit: initial)
            let selection = try await TrackMetadataReader.readTrack(at: file, id: ext)
            XCTAssertEqual(selection.title, file.deletingPathExtension().lastPathComponent)
            var changes = MetadataChanges()
            changes.album = "Only album changed"
            let result = await MetadataEditor.write(tracks: [selection], changes: changes)
            XCTAssertEqual(result.successfulPaths, [file.path])
            let title = try await commonText(file, .commonKeyTitle)
            XCTAssertTrue(title?.isEmpty ?? true)
            let album = try await commonText(file, .commonKeyAlbumName)
            XCTAssertEqual(album, changes.album)
        }
    }

    func testEmptyBatchChangesDoNotReadOrRewriteFiles() async throws {
        let file = try fixture("mp3")
        let before = try Data(contentsOf: file)
        let tracks = [Track(id: "valid", path: file.path, title: "Never written"),
                      Track(id: "missing", path: file.path + ".missing", title: "Missing")]
        let result = await MetadataEditor.write(tracks: tracks, changes: MetadataChanges())
        XCTAssertTrue(result.successfulPaths.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testCancelledBatchRetainsSuccessAndLeavesRemainingFilesUntouched() async throws {
        let first = try fixture("mp3"), second = try fixture("mp3")
        let tracks = [Track(id: "first", path: first.path, title: "First"),
                      Track(id: "second", path: second.path, title: "Second")]
        let untouched = try Data(contentsOf: second)
        var changes = MetadataChanges()
        changes.artist = "Completed first file"
        let requestedChanges = changes
        let task = Task {
            await MetadataEditor.write(tracks: tracks, changes: requestedChanges) { completed in
                if completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let result = await task.value
        XCTAssertEqual(result.successfulPaths, [first.path])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(try Data(contentsOf: second), untouched)
        let artist = try await commonText(first, .commonKeyArtist)
        XCTAssertEqual(artist, "Completed first file")
    }

    func testMP3WritesUnicodeAndPreservesAudioAndComment() async throws {
        let file = try fixture("mp3")
        let originalAudio = try audio(file)
        try await MetadataEditor.write(url: file, edit: edit(file))
        let title = try await commonText(file, .commonKeyTitle)
        let artist = try await commonText(file, .commonKeyArtist)
        XCTAssertEqual(title, "새로운 제목 🎵"); XCTAssertEqual(artist, "New artist")
        XCTAssertEqual(try audio(file), originalAudio)
        XCTAssertNotNil(try Data(contentsOf: file).range(of: Data("Preserve me".utf8)))
        let size = try Data(contentsOf: file).count
        try await MetadataEditor.write(url: file, edit: edit(file))
        XCTAssertEqual(try Data(contentsOf: file).count, size)
    }

    func testStreamingEditPreservesPermissionsAndExtendedAttributes() async throws {
        for ext in ["mp3", "m4a"] {
            let file = try fixture(ext)
            try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: file.path)
            let attribute = Data("keep this metadata".utf8)
            let result = attribute.withUnsafeBytes {
                setxattr(file.path, "com.music.test", $0.baseAddress, attribute.count, 0, 0)
            }
            XCTAssertEqual(result, 0)
            let originalAudio = try audio(file)
            try await MetadataEditor.write(url: file, edit: edit(file))
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
            XCTAssertGreaterThan((attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, 1000)
            var actual = Data(count: attribute.count)
            let length = actual.withUnsafeMutableBytes {
                getxattr(file.path, "com.music.test", $0.baseAddress, attribute.count, 0, 0)
            }
            XCTAssertEqual(length, attribute.count)
            XCTAssertEqual(actual, attribute)
            XCTAssertEqual(try audio(file), originalAudio)
            let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
            XCTAssertFalse(names.contains { $0.hasPrefix(".cadence-") })
        }
    }

    func testCancelledEditLeavesSourceAndNoStagedFile() async throws {
        let file = try fixture("mp3")
        let original = try Data(contentsOf: file)
        let values = edit(file)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await MetadataEditor.write(url: file, edit: values)
        }
        do { try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: file), original)
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".cadence-") })
    }

    @MainActor
    func testID3Version22WritesUnicodeAndPreservesUnknownFramesArtworkAndAudio() async throws {
        let png = try v22Artwork(.png)
        let comment = v22Frame("COM", Data([0]) + Data("eng\0Preserve this comment\0".utf8))
        let unknown = v22Frame("XZZ", Data([0x01, 0xFF, 0x20, 0x00, 0x7F]))
        let sorting = try v22Text("TSP", "Artist sort key")
        let picture = v22Frame("PIC", Data([0]) + Data("PNG".utf8) + Data([3, 0]) + png)
        let initial = try v22Fixture([
            v22Text("TT2", "Café"), v22Text("TP1", "Old artist"), v22Text("TAL", "Old album"),
            v22Text("TP2", "Old album artist"), v22Text("TRK", "2/9"), v22Text("TPA", "1/3"),
            comment, unknown, sorting, picture
        ])
        let before = try ID3Editor.readTrackMetadata(at: initial.file, track: Track(id: "read", path: initial.file.path, title: "Fallback"))
        XCTAssertEqual(before.title, "Café")
        XCTAssertEqual(before.albumArtist, "Old album artist")
        XCTAssertEqual(before.trackNumber, 2)
        XCTAssertEqual(before.trackTotal, 9)
        XCTAssertEqual(before.discNumber, 1)
        XCTAssertEqual(before.discTotal, 3)

        let values = edit(initial.file)
        try await MetadataEditor.write(url: initial.file, edit: values)
        let frames = try v22Frames(initial.file)
        for (id, original) in [("COM", comment), ("XZZ", unknown), ("TSP", sorting), ("PIC", picture)] {
            XCTAssertEqual(frames.filter { $0.id == id }.count, 1)
            XCTAssertEqual(try XCTUnwrap(frames.first { $0.id == id }).raw, original)
        }
        for id in ["TT2", "TP1", "TAL", "TP2"] {
            let payload = try XCTUnwrap(frames.first { $0.id == id }).payload
            XCTAssertEqual(payload.first, 1)
            XCTAssertTrue(payload.dropFirst().starts(with: [0xFF, 0xFE]) || payload.dropFirst().starts(with: [0xFE, 0xFF]))
        }
        for id in ["TRK", "TPA"] { XCTAssertEqual(try XCTUnwrap(frames.first { $0.id == id }).payload.first, 0) }
        let updated = try await TrackMetadataReader.readTrack(at: initial.file, id: "updated")
        XCTAssertEqual(updated.title, values.title)
        XCTAssertEqual(updated.artist, values.artist)
        XCTAssertEqual(updated.album, values.album)
        XCTAssertEqual(updated.albumArtist, values.albumArtist)
        XCTAssertEqual(updated.trackNumber, values.trackNumber)
        XCTAssertEqual(updated.trackTotal, values.trackTotal)
        XCTAssertEqual(updated.discNumber, values.discNumber)
        XCTAssertEqual(updated.discTotal, values.discTotal)
        let metadata = try await AVURLAsset(url: initial.file).load(.commonMetadata)
        let artworkItem = try XCTUnwrap(metadata.first { $0.commonKey == .commonKeyArtwork })
        let retainedArtwork = try await artworkItem.load(.dataValue)
        XCTAssertEqual(retainedArtwork, png)
        XCTAssertEqual(try audio(initial.file), initial.audio)

        let firstSave = try Data(contentsOf: initial.file)
        try await MetadataEditor.write(url: initial.file, edit: values)
        XCTAssertEqual(try Data(contentsOf: initial.file), firstSave, "Repeated saves must neither grow nor rewrite unrelated frames")
        XCTAssertEqual(try audio(initial.file), initial.audio)
    }

    func testID3Version22CleanupUsesFreshNumbersAndMetadata() async throws {
        var tracks: [Track] = [], changesByID: [String: MetadataChanges] = [:], originals: [String: Data] = [:]
        for (index, number) in [0, 5].enumerated() {
            let title = index == 0 ? "08 - First song" : "09 Second song"
            let initial = try v22Fixture([
                v22Text("TT2", title), v22Text("TP1", "Fresh artist"), v22Text("TAL", "Fresh album"),
                v22Text("TP2", "Fresh album artist"), v22Text("TRK", "\(number)/12"), v22Text("TPA", "2/3")
            ])
            let snapshot = Track(id: "cleanup-\(index)", path: initial.file.path, title: title,
                                 artist: "Stale artist", album: "Stale album", trackNumber: index == 0 ? 99 : 0)
            let cleanup = try XCTUnwrap(TrackTitleCleanup(title: snapshot.title))
            var changes = MetadataChanges()
            changes.title = cleanup.title; changes.inferredTrackNumber = cleanup.trackNumber
            changesByID[snapshot.id] = changes
            tracks.append(snapshot); originals[snapshot.path] = initial.audio
        }
        let result = await MetadataEditor.write(tracks: tracks, changes: MetadataChanges(), perTrackChanges: changesByID)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.successfulPaths, tracks.map(\.path))
        for (index, track) in tracks.enumerated() {
            let file = URL(fileURLWithPath: track.path)
            let updated = try await TrackMetadataReader.readTrack(at: file, id: track.id)
            XCTAssertEqual(updated.title, index == 0 ? "First song" : "Second song")
            XCTAssertEqual(updated.trackNumber, index == 0 ? 8 : 5)
            XCTAssertEqual(updated.trackTotal, 12)
            XCTAssertEqual(updated.discNumber, 2)
            XCTAssertEqual(updated.discTotal, 3)
            XCTAssertEqual(updated.artist, "Fresh artist")
            XCTAssertEqual(updated.album, "Fresh album")
            XCTAssertEqual(updated.albumArtist, "Fresh album artist")
            XCTAssertEqual(try audio(file), originals[track.path])
            XCTAssertEqual(try Data(contentsOf: file)[3], 2)
        }
    }

    func testID3Version22AbsentTitleKeepsDisplayFallbackOutOfUnrelatedEdits() async throws {
        let initial = try v22Fixture([v22Text("TP1", "Fresh artist"), v22Text("TAL", "Fresh album")])
        let displayed = try await TrackMetadataReader.readTrack(at: initial.file, id: "fallback")
        XCTAssertEqual(displayed.title, initial.file.deletingPathExtension().lastPathComponent)
        let direct = try ID3Editor.readTrackMetadata(at: initial.file, track: Track(id: "direct", path: initial.file.path, title: "Caller fallback"))
        XCTAssertEqual(direct.title, "Caller fallback")
        XCTAssertEqual(direct.artist, "Fresh artist")
        var changes = MetadataChanges(); changes.artist = "Only artist changed"
        let result = await MetadataEditor.write(tracks: [displayed], changes: changes)
        XCTAssertEqual(result.successfulPaths, [initial.file.path])
        let frames = try v22Frames(initial.file)
        XCTAssertFalse(frames.contains { $0.id == "TT2" })
        let updated = try await TrackMetadataReader.readTrack(at: initial.file, id: displayed.id)
        XCTAssertEqual(updated.title, displayed.title)
        XCTAssertEqual(updated.artist, "Only artist changed")
        XCTAssertEqual(updated.album, "Fresh album")
        XCTAssertEqual(try audio(initial.file), initial.audio)
    }

    @MainActor
    func testID3Version22ReplacesAndRemovesPICWithReadableFormatEncoding() async throws {
        let png = try v22Artwork(.png), jpeg = try v22Artwork(.jpeg)
        let oldPicture = v22Frame("PIC", Data([0]) + Data("PNG".utf8) + Data([3, 0]) + png)
        let unknown = v22Frame("XYZ", Data([0, 1, 2, 3]))
        let initial = try v22Fixture([v22Text("TT2", "Art test"), oldPicture, unknown])
        for (format, data) in [("JPG", jpeg), ("PNG", png)] {
            var values = edit(initial.file); values.artwork = data
            try await MetadataEditor.write(url: initial.file, edit: values)
            let frames = try v22Frames(initial.file)
            XCTAssertEqual(frames.filter { $0.id == "PIC" }.count, 1)
            let picture = try XCTUnwrap(frames.first { $0.id == "PIC" }).payload
            XCTAssertEqual(picture, Data([0]) + Data(format.utf8) + Data([3, 0]) + data)
            XCTAssertEqual(try XCTUnwrap(frames.first { $0.id == "XYZ" }).raw, unknown)
            let metadata = try await AVURLAsset(url: initial.file).load(.commonMetadata)
            let item = try XCTUnwrap(metadata.first { $0.commonKey == .commonKeyArtwork })
            let exposed = try await item.load(.dataValue)
            XCTAssertEqual(exposed, data)
            XCTAssertEqual(try audio(initial.file), initial.audio)
        }
        var removal = MetadataChanges(); removal.artwork = Data()
        let track = Track(id: "remove", path: initial.file.path, title: "Stale title")
        let result = await MetadataEditor.write(tracks: [track], changes: removal)
        XCTAssertEqual(result.successfulPaths, [initial.file.path])
        let frames = try v22Frames(initial.file)
        XCTAssertFalse(frames.contains { $0.id == "PIC" })
        XCTAssertEqual(try XCTUnwrap(frames.first { $0.id == "XYZ" }).raw, unknown)
        let metadata = try await AVURLAsset(url: initial.file).load(.commonMetadata)
        XCTAssertFalse(metadata.contains { $0.commonKey == .commonKeyArtwork })
        XCTAssertEqual(try audio(initial.file), initial.audio)
    }

    func testID3Version22RejectsUnsupportedFlagsWithoutChangingSource() async throws {
        for flags in [UInt8(0x80), 0x40, 0x20, 0x01] {
            let initial = try v22Fixture([v22Text("TT2", "Unchanged")], flags: flags)
            let before = try Data(contentsOf: initial.file)
            do { try await MetadataEditor.write(url: initial.file, edit: edit(initial.file)); XCTFail("Expected unsupported v2.2 flags \(flags)") }
            catch { XCTAssertTrue(error is MetadataError) }
            XCTAssertEqual(try Data(contentsOf: initial.file), before)
        }
    }

    func testID3Version22RejectsMalformedAndOversizedFramesSafely() async throws {
        let malformed = [
            Data("TT2".utf8) + Data([0, 0, 100, 0, 65]), // Beyond the tag's declared body.
            Data("tt2".utf8) + Data([0, 0, 1, 0]), // Invalid identifier.
            Data([0, 0, 0, 0, 0, 1]), // Nonzero bytes after padding starts.
            v22Frame("CRM", Data([1, 2, 3])) // Encrypted metadata is unsupported.
        ]
        for frame in malformed {
            let initial = try v22Fixture([frame])
            let before = try Data(contentsOf: initial.file)
            do { try await MetadataEditor.write(url: initial.file, edit: edit(initial.file)); XCTFail("Expected unsafe v2.2 structure to fail") }
            catch { XCTAssertTrue(error is MetadataError) }
            XCTAssertEqual(try Data(contentsOf: initial.file), before)
        }
        var oversized = edit(URL(fileURLWithPath: "/unused.mp3"))
        // The PIC prefix alone pushes this legal 24-bit image length over the
        // frame limit. Exercise the tag encoder before public image validation.
        oversized.artwork = Data(repeating: 0, count: 0xFF_FFFF)
        XCTAssertThrowsError(try ID3Editor.tag(Data(), version: 2, edit: oversized)) { error in
            XCTAssertTrue(error is MetadataError)
        }
    }

    func testID3Version22RealFileCopy() async throws {
        guard let path = ProcessInfo.processInfo.environment["MUSIC_METADATA_V22_SAMPLE"], !path.isEmpty else {
            throw XCTSkip("Set MUSIC_METADATA_V22_SAMPLE to verify a temporary copy of the reported ID3v2.2 file")
        }
        let source = URL(fileURLWithPath: path)
        let original = try Data(contentsOf: source), originalDigest = SHA256.hash(data: original)
        let originalFrames = try v22Frames(source)
        let tagEnd = 10 + original[6..<10].reduce(0) { ($0 << 7) | Int($1) }
        let originalAudio = Data(original.dropFirst(tagEnd))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        let track = try await TrackMetadataReader.readTrack(at: copy, id: "real-v22-copy")
        let cleanup = try XCTUnwrap(TrackTitleCleanup(title: track.title))
        XCTAssertEqual(cleanup.title, "Outer Space")
        XCTAssertEqual(cleanup.trackNumber, 1)
        var changes = MetadataChanges()
        changes.title = cleanup.title; changes.inferredTrackNumber = cleanup.trackNumber
        let result = await MetadataEditor.write(tracks: [track], changes: MetadataChanges(), perTrackChanges: [track.id: changes])
        XCTAssertTrue(result.failures.isEmpty, result.failures.map(\.message).joined(separator: "; "))
        XCTAssertEqual(result.successfulPaths, [copy.path])
        let updated = try await TrackMetadataReader.readTrack(at: copy, id: track.id)
        XCTAssertEqual(updated.title, cleanup.title)
        XCTAssertEqual(updated.trackNumber, 1)
        XCTAssertEqual(updated.artist, track.artist)
        XCTAssertEqual(updated.album, track.album)
        XCTAssertEqual(try audio(copy), originalAudio)
        let editable = Set(["TT2", "TP1", "TAL", "TP2", "TRK", "TPA"])
        XCTAssertEqual(try v22Frames(copy).filter { !editable.contains($0.id) }.map { $0.raw },
                       originalFrames.filter { !editable.contains($0.id) }.map { $0.raw })
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), originalDigest, "The user's source must remain byte-for-byte unchanged")
    }

    func testID3Version23KeepsVersionAndWritesUnicode() async throws {
        let file = try fixture("mp3")
        let originalAudio = try audio(file)
        let v23 = try ID3Editor.tag(Data(), version: 3, edit: edit(file))
        try (v23 + originalAudio).write(to: file)
        var values = edit(file); values.title = "Version 2.3 — café"
        try await MetadataEditor.write(url: file, edit: values)
        let title = try await commonText(file, .commonKeyTitle)
        XCTAssertEqual(title, values.title)
        XCTAssertEqual(try Data(contentsOf: file)[3], 3)
        XCTAssertEqual(try audio(file), originalAudio)
    }

    func testM4ARelocatesMovieWithoutChangingAudioAndRepeatedSaveDoesNotGrow() async throws {
        let file = try fixture("m4a")
        let originalAudio = try audio(file)
        try await MetadataEditor.write(url: file, edit: edit(file))
        let title = try await commonText(file, .commonKeyTitle)
        let artist = try await commonText(file, .commonKeyArtist)
        XCTAssertEqual(title, "새로운 제목 🎵"); XCTAssertEqual(artist, "New artist")
        XCTAssertEqual(try audio(file), originalAudio)
        XCTAssertNotNil(try Data(contentsOf: file).range(of: Data("Preserve me".utf8)))
        let size = try Data(contentsOf: file).count
        try await MetadataEditor.write(url: file, edit: edit(file))
        XCTAssertEqual(try Data(contentsOf: file).count, size)
    }

    func testLibraryReadsEditedFieldsAndRetainsIdentityAfterAtomicReplacement() async throws {
        for ext in ["mp3", "m4a"] {
            let file = try fixture(ext)
            let directory = file.deletingLastPathComponent()
            let store = try LibraryStore(url: directory.appendingPathComponent("library.sqlite"))
            let scanner = LibraryScanner(store: store)
            _ = try await scanner.scan(root: directory)
            let initial = try await store.queryTracks()
            let identifier = try XCTUnwrap(initial.first?.id)
            try await MetadataEditor.write(url: file, edit: edit(file))
            _ = try await scanner.scan(root: directory)
            let updated = try await store.queryTracks()
            let track = try XCTUnwrap(updated.first)
            XCTAssertEqual(track.id, identifier)
            XCTAssertEqual(track.title, "새로운 제목 🎵")
            XCTAssertEqual(track.albumArtist, "Various artists")
            XCTAssertEqual(track.trackNumber, 3)
            XCTAssertEqual(track.trackTotal, 12)
            XCTAssertEqual(track.discNumber, 1)
            XCTAssertEqual(track.discTotal, 2)
        }
    }

    func testInvalidNumbersNeverModifyOriginal() async throws {
        let file = try fixture("mp3")
        let before = try Data(contentsOf: file)
        var values = edit(file); values.trackNumber = -1
        do { try await MetadataEditor.write(url: file, edit: values); XCTFail("Expected validation failure") }
        catch { XCTAssertTrue(error is MetadataError) }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testRejectsUnsynchronizedTagWithoutModifyingOriginal() async throws {
        let file = try fixture("mp3")
        var bytes = try Data(contentsOf: file); bytes[5] = 0x80; try bytes.write(to: file)
        do { try await MetadataEditor.write(url: file, edit: edit(file)); XCTFail("Expected unsupported tag") }
        catch { }
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    func testMalformedMovieAndMalformedID3AreRejected() throws {
        let values = edit(URL(fileURLWithPath: "/tmp/fixture.mp3"))
        XCTAssertThrowsError(try MP4Editor.editedMovie(Data([0, 0, 0, 4, 109, 111, 111, 118]), edit: values))
        XCTAssertThrowsError(try ID3Editor.tag(Data("TIT2".utf8) + Data([0, 0, 2, 0, 0, 0]), version: 4, edit: values))
    }

    func testArtworkRejectsPathologicalDimensionsBeforeDecoding() {
        XCTAssertTrue(ArtworkCache.safeDimensions(width: 3000, height: 3000))
        XCTAssertFalse(ArtworkCache.safeDimensions(width: 100_000, height: 100_000))
        XCTAssertFalse(ArtworkCache.safeDimensions(width: 8192, height: 8192))
        XCTAssertFalse(ArtworkCache.safeDimensions(width: .infinity, height: 100))
        XCTAssertFalse(ArtworkCache.safeDimensions(width: 0, height: 100))
    }

    @MainActor
    func testDiskBudgetIsEnforcedDuringArtworkWrites() async throws {
        let file = try fixture("mp3")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        var values = edit(file)
        values.artwork = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try await MetadataEditor.write(url: file, edit: values)
        let directory = file.deletingLastPathComponent().appendingPathComponent("thumbnails")
        let cache = ArtworkCache(cacheDirectory: directory, diskLimit: 1)
        let image = await cache.image(for: file, pixelSize: 64)
        XCTAssertNotNil(image, "Disk eviction must not prevent displaying the decoded image")
        let cachedFiles = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertTrue(cachedFiles.isEmpty, "Normal image writes should enforce the budget without a startup trim")
    }

    @MainActor
    func testArtworkWritesCanBeDownsampledAndRemoved() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 256, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for ext in ["mp3", "m4a"] {
            let file = try fixture(ext)
            var values = edit(file); values.artwork = png
            try await MetadataEditor.write(url: file, edit: values)
            let cache = ArtworkCache(cacheDirectory: file.deletingLastPathComponent().appendingPathComponent("cache"))
            let image = await cache.image(for: file, pixelSize: 64)
            XCTAssertNotNil(image)
            XCTAssertLessThanOrEqual(image?.size.width ?? 9999, 64)
            values.artwork = Data()
            try await MetadataEditor.write(url: file, edit: values)
            let metadata = try await AVURLAsset(url: file).load(.commonMetadata)
            XCTAssertFalse(metadata.contains(where: { $0.commonKey == .commonKeyArtwork }))
        }
    }
}
