import Foundation

public enum ImageFormat: String, Sendable, Equatable {
    case png, jpeg, gif, bmp, webp
}

/// Linux has no ImageIO, so this reads the format and the size from the file header, without decoding the image.
public enum ImageMagic {
    public static func sniff(_ data: Data) -> ImageFormat? {
        let b = [UInt8](data.prefix(12))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return .jpeg }
        if b.starts(with: Array("GIF87a".utf8)) || b.starts(with: Array("GIF89a".utf8)) { return .gif }
        if b.starts(with: [0x42, 0x4D]) { return .bmp }
        if b.count >= 12, b[0..<4].elementsEqual("RIFF".utf8), b[8..<12].elementsEqual("WEBP".utf8) { return .webp }
        return nil
    }

    /// Nil for WebP, unknown formats and broken headers.
    public static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let format = sniff(data) else { return nil }
        let b = [UInt8](data)
        switch format {
        case .png:
            // 8-byte signature, then the IHDR chunk: length(4) "IHDR"(4) width(4) height(4)
            guard b.count >= 24, b[12..<16].elementsEqual("IHDR".utf8) else { return nil }
            return positive(be32(b, 16), be32(b, 20))
        case .gif:
            guard b.count >= 10 else { return nil }
            return positive(le16(b, 6), le16(b, 8))
        case .bmp:
            // Width and height are signed in a BITMAPINFOHEADER. A negative height means that the rows go top-down
            guard b.count >= 26 else { return nil }
            return positive(Int(Int32(bitPattern: UInt32(le32(b, 18)))), abs(Int(Int32(bitPattern: UInt32(le32(b, 22))))))
        case .jpeg:
            return jpegSize(b)
        case .webp:
            return nil
        }
    }

    public static func pixelSize(ofFileAt url: URL) throws -> (width: Int, height: Int)? {
        // Mapped, so a large screenshot is not read into memory just for its header
        pixelSize(of: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// A WebP counts without a size, `pixelSize` cannot read it.
    public static func isImage(_ data: Data) -> Bool {
        pixelSize(of: data) != nil || sniff(data) == .webp
    }

    // MARK: Parsing helpers

    private static func jpegSize(_ b: [UInt8]) -> (width: Int, height: Int)? {
        var i = 2
        while i + 4 <= b.count {
            guard b[i] == 0xFF else { i += 1; continue }
            let marker = b[i + 1]
            if marker == 0xFF { i += 1; continue }                      // fill byte
            if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            // SOF0-SOF15 have the frame size, except for DHT (C4), JPG (C8) and DAC (CC)
            if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                guard i + 9 <= b.count else { return nil }
                return positive(Int(b[i + 7]) << 8 | Int(b[i + 8]), Int(b[i + 5]) << 8 | Int(b[i + 6]))
            }
            if marker == 0xD9 || marker == 0xDA { return nil }          // EOI / start of scan before any SOF
            guard length >= 2 else { return nil }
            i += 2 + length
        }
        return nil
    }

    private static func positive(_ w: Int, _ h: Int) -> (width: Int, height: Int)? {
        w > 0 && h > 0 ? (w, h) : nil
    }

    private static func be32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
    }

    private static func le32(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o + 3]) << 24 | Int(b[o + 2]) << 16 | Int(b[o + 1]) << 8 | Int(b[o])
    }

    private static func le16(_ b: [UInt8], _ o: Int) -> Int {
        Int(b[o + 1]) << 8 | Int(b[o])
    }
}
