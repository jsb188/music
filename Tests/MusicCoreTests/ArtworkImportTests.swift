import XCTest
import ImageIO
import AppKit
@testable import MusicCore

final class ArtworkImportTests: XCTestCase {
    func testWebPBecomesDecodableJPEG() throws {
        let webP = try XCTUnwrap(Data(base64Encoded: "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"))
        let result = try ArtworkImport.prepare(webP)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(result as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
    }

    func testJPEGAndPNGArePreserved() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for type in [NSBitmapImageRep.FileType.jpeg, .png] {
            let data = try XCTUnwrap(bitmap.representation(using: type, properties: [:]))
            XCTAssertEqual(try ArtworkImport.prepare(data), data)
        }
    }

    func testInvalidAndOversizedImagesAreRejected() {
        XCTAssertThrowsError(try ArtworkImport.prepare(Data("invalid".utf8)))
        XCTAssertThrowsError(try ArtworkImport.prepare(Data(repeating: 0, count: 20 * 1024 * 1024 + 1)))
    }
}
