import XCTest
@testable import OnyxCore

final class ImageMagicTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAFElEQVR4nGP4z8DwHwgbGMA0EAAAP9cIeY8TiooAAAAASUVORK5CYII=")!

    private func bytes(_ values: [UInt8]) -> Data { Data(values) }

    func testSniff() {
        XCTAssertEqual(ImageMagic.sniff(png), .png)
        XCTAssertEqual(ImageMagic.sniff(bytes([0xFF, 0xD8, 0xFF, 0xE0])), .jpeg)
        XCTAssertEqual(ImageMagic.sniff(Data("GIF89a".utf8)), .gif)
        XCTAssertEqual(ImageMagic.sniff(Data("BM".utf8)), .bmp)
        XCTAssertEqual(ImageMagic.sniff(Data("RIFF....WEBPVP8 ".utf8)), .webp)
        XCTAssertNil(ImageMagic.sniff(Data("PK\u{03}\u{04}".utf8)))
        XCTAssertNil(ImageMagic.sniff(Data()))
    }

    func testPNGSize() throws {
        let size = try XCTUnwrap(ImageMagic.pixelSize(of: png))
        XCTAssertEqual(size.width, 2)
        XCTAssertEqual(size.height, 2)
        XCTAssertNil(ImageMagic.pixelSize(of: png.prefix(20)))
    }

    func testGIFSize() throws {
        var gif = Data("GIF89a".utf8)
        gif.append(contentsOf: [0x40, 0x01, 0xF0, 0x00, 0, 0, 0])   // 320 x 240
        let size = try XCTUnwrap(ImageMagic.pixelSize(of: gif))
        XCTAssertEqual(size.width, 320)
        XCTAssertEqual(size.height, 240)
    }

    func testBMPSizeIncludingTopDown() throws {
        var header = [UInt8](repeating: 0, count: 30)
        header[0] = 0x42; header[1] = 0x4D
        header[18] = 100                                        // width 100
        header[22] = 0xC4; header[23] = 0xFF; header[24] = 0xFF; header[25] = 0xFF   // height -60 (top-down)
        let size = try XCTUnwrap(ImageMagic.pixelSize(of: Data(header)))
        XCTAssertEqual(size.width, 100)
        XCTAssertEqual(size.height, 60)
    }

    func testJPEGSizeSkipsOtherSegments() throws {
        // SOI, APP0 (len 16), a stub DQT (len 4), SOF0 (len 17): precision 8, height 0x0258 = 600, width 0x0320 = 800
        var jpeg: [UInt8] = [0xFF, 0xD8]
        jpeg += [0xFF, 0xE0, 0x00, 0x10] + [UInt8](repeating: 0, count: 14)
        jpeg += [0xFF, 0xDB, 0x00, 0x04, 0x00, 0x00]
        jpeg += [0xFF, 0xC0, 0x00, 0x11, 0x08, 0x02, 0x58, 0x03, 0x20, 0x03] + [UInt8](repeating: 0, count: 9)
        let size = try XCTUnwrap(ImageMagic.pixelSize(of: Data(jpeg)))
        XCTAssertEqual(size.width, 800)
        XCTAssertEqual(size.height, 600)
        XCTAssertNil(ImageMagic.pixelSize(of: Data(jpeg.prefix(20))))
        XCTAssertNil(ImageMagic.pixelSize(of: Data([0xFF, 0xD8, 0xFF, 0xD9])))
    }

    func testIsImage() {
        XCTAssertTrue(ImageMagic.isImage(png))
        XCTAssertFalse(ImageMagic.isImage(Data("hello".utf8)))
        XCTAssertFalse(ImageMagic.isImage(Data()))
    }

    func testPixelSizeOfFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-magic-\(UUID().uuidString).png")
        try png.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try XCTUnwrap(ImageMagic.pixelSize(ofFileAt: url))
        XCTAssertEqual(size.width, 2)
        XCTAssertThrowsError(try ImageMagic.pixelSize(ofFileAt: url.appendingPathExtension("missing")))
    }
}
