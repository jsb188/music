import XCTest
import CoreGraphics
import ImageIO
@testable import MusicCore

final class AlbumColorTests: XCTestCase {
    private func image(_ pixel: (Int, Int) -> [UInt8]) throws -> CGImage {
        var bytes = [UInt8]()
        for y in 0..<64 { for x in 0..<64 { bytes.append(contentsOf: pixel(x, y)) } }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(width: 64, height: 64, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 64 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    func testDominantColorDoesNotAverageUnrelatedHues() throws {
        let cover = try image { x, _ in x < 48 ? [255, 0, 0, 255] : [0, 0, 255, 255] }
        let color = try XCTUnwrap(AlbumColor.dominant(in: cover))
        XCTAssertEqual(color.red, 1, accuracy: 0.01)
        XCTAssertEqual(color.green, 0, accuracy: 0.01)
        XCTAssertEqual(color.blue, 0, accuracy: 0.01)
    }

    func testTransparentPixelsDoNotBecomeDominantBlack() throws {
        let cover = try image { x, _ in x < 60 ? [0, 0, 0, 0] : [0, 128, 0, 128] }
        let color = try XCTUnwrap(AlbumColor.dominant(in: cover))
        XCTAssertEqual(color.green, 1, accuracy: 0.01)
        XCTAssertEqual(color.red, 0, accuracy: 0.01)
        XCTAssertNil(AlbumColor.dominant(in: try image { _, _ in [0, 0, 0, 0] }))
    }

    func testMonochromeArtworkRemainsNeutral() throws {
        let color = try XCTUnwrap(AlbumColor.dominant(in: try image { _, _ in [128, 128, 128, 255] }))
        XCTAssertEqual(color.red, color.green, accuracy: 0.001)
        XCTAssertEqual(color.green, color.blue, accuracy: 0.001)
        XCTAssertEqual(color.red, 128.0 / 255, accuracy: 0.01)
    }

    func testVividAccentWinsOverWhiteAndMutedBackgrounds() throws {
        let backgrounds: [[UInt8]] = [[255, 255, 255, 255], [150, 160, 170, 255]]
        for background in backgrounds {
            let cover = try image { x, _ in x < 56 ? background : [240, 40, 20, 255] }
            let color = try XCTUnwrap(AlbumColor.dominant(in: cover))
            XCTAssertGreaterThan(color.red, 0.9)
            XCTAssertLessThan(color.green, 0.2)
            XCTAssertLessThan(color.blue, 0.1)
        }
    }

    func testTinyColorSpeckDoesNotOverrideNeutralArtwork() throws {
        let cover = try image { x, y in x == 0 && y == 0 ? [255, 0, 0, 255] : [128, 128, 128, 255] }
        let color = try XCTUnwrap(AlbumColor.dominant(in: cover))
        XCTAssertEqual(color.red, color.green, accuracy: 0.001)
        XCTAssertEqual(color.green, color.blue, accuracy: 0.001)
    }

    func testVisibleColorWinsOverHighlySaturatedNearBlack() throws {
        let cover = try image { x, _ in x < 56 ? [20, 0, 0, 255] : [20, 180, 240, 255] }
        let color = try XCTUnwrap(AlbumColor.dominant(in: cover))
        XCTAssertGreaterThan(color.blue, 0.9)
        XCTAssertGreaterThan(color.green, 0.6)
    }

    private func fixture() throws -> URL {
        let source = try XCTUnwrap(Bundle.module.url(forResource: "tone", withExtension: "mp3", subdirectory: "Fixtures"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("song.mp3")
        try FileManager.default.copyItem(at: source, to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return file
    }

    private func setArtwork(_ rgba: [UInt8]?, in file: URL) throws {
        var edit = MetadataEdit(track: Track(id: "test", path: file.path, title: "Palette fixture"))
        if let rgba {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try image { _, _ in rgba }, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            edit.artwork = data as Data
        } else { edit.artwork = Data() }
        // Rewrite only this temporary fixture's ID3 tag; no audio service is needed.
        let handle = try FileHandle(forReadingFrom: file)
        let offset = try ID3Editor.audioOffset(handle)
        try handle.seek(toOffset: offset)
        let audio = try XCTUnwrap(handle.readToEnd())
        try handle.close()
        try (ID3Editor.tag(Data(), version: 3, edit: edit) + audio).write(to: file, options: .atomic)
    }

    @MainActor
    func testPalettePersistsAndArtworkChangesInvalidateIt() async throws {
        let file = try fixture()
        let directory = file.deletingLastPathComponent().appendingPathComponent("cache")
        try setArtwork([255, 0, 0, 255], in: file)
        let cache = ArtworkCache(cacheDirectory: directory)
        let initial = await cache.primaryColor(for: file)
        let red = try XCTUnwrap(initial)
        XCTAssertGreaterThan(red.red, 0.9)
        XCTAssertLessThan(red.blue, 0.1)
        let paletteURL = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "palette" })
        let oldDate = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: paletteURL.path)
        let relaunchedCache = ArtworkCache(cacheDirectory: directory)
        let persisted = await relaunchedCache.primaryColor(for: file)
        XCTAssertEqual(persisted, red)
        XCTAssertEqual(try URL(fileURLWithPath: paletteURL.path).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, oldDate,
            "A disk hit should reuse the palette without extracting or rewriting it")

        try setArtwork([0, 0, 255, 255], in: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: file.path)
        let next = await cache.primaryColor(for: file)
        let blue = try XCTUnwrap(next)
        XCTAssertGreaterThan(blue.blue, 0.9)
        XCTAssertLessThan(blue.red, 0.1)

        try setArtwork(nil, in: file)
        let absent = await cache.primaryColor(for: file)
        XCTAssertNil(absent, "Removing artwork must not retain the prior album's color")
        let missingAgain = await ArtworkCache(cacheDirectory: directory).primaryColor(for: file)
        XCTAssertNil(missingAgain)
        let records = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "palette" }
        XCTAssertEqual(records.count, 3, "Cache both colors and no-artwork results by file version")
    }

    @MainActor
    func testPaletteSharesDiskBudgetAndCancelledCallerDoesNotCacheMissingArtwork() async throws {
        let file = try fixture()
        try setArtwork([0, 255, 0, 255], in: file)
        let directory = file.deletingLastPathComponent().appendingPathComponent("cache")
        let cache = ArtworkCache(cacheDirectory: directory, diskLimit: 1)
        let request = Task { await cache.primaryColor(for: file) }
        request.cancel()
        let cancelled = await request.value
        XCTAssertNil(cancelled)
        let retry = await cache.primaryColor(for: file)
        XCTAssertGreaterThan(try XCTUnwrap(retry).green, 0.9)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.isEmpty, "Palette files must share the artwork disk budget")
    }

    @MainActor
    func testExplicitTrimUsesConfiguredBudgetAndPreservesOtherFiles() async throws {
        let file = try fixture()
        let directory = file.deletingLastPathComponent().appendingPathComponent("cache")
        let cache = ArtworkCache(cacheDirectory: directory, diskLimit: 4)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = directory.appendingPathComponent("old.jpg")
        let recent = directory.appendingPathComponent("recent.palette")
        let unrelated = directory.appendingPathComponent("notes.txt")
        for url in [old, recent, unrelated] { try Data(repeating: 0, count: 4).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: old.path)
        await cache.trimDiskCache()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        await cache.trimDiskCache(maxBytes: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
    }
}
