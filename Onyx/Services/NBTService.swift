import Foundation

// MARK: - Tags

/// A node of NBT, Minecraft's binary data format.
enum NBTTag: Equatable {
    case end
    case byte(Int8)
    case short(Int16)
    case int(Int32)
    case long(Int64)
    case float(Float)
    case double(Double)
    case byteArray([Int8])
    case string(String)
    case list(NBTListPayload)
    case compound([String: NBTTag])
    case intArray([Int32])
    case longArray([Int64])
    
    var tagTypeId: UInt8 {
        switch self {
        case .end: return 0
        case .byte: return 1
        case .short: return 2
        case .int: return 3
        case .long: return 4
        case .float: return 5
        case .double: return 6
        case .byteArray: return 7
        case .string: return 8
        case .list: return 9
        case .compound: return 10
        case .intArray: return 11
        case .longArray: return 12
        }
    }
}

/// An empty list has an element type too, so it is stored next to the elements.
struct NBTListPayload: Equatable {
    let elementTypeId: UInt8
    var elements: [NBTTag]
}

// MARK: - Modified UTF-8

/// NBT strings use Java's Modified UTF-8 (`DataOutput.writeUTF`). U+0000 is written as C0 80. A character
/// outside the BMP becomes two surrogates of 3 bytes each (CESU-8), so an emoji takes 6 bytes instead of 4.
enum JavaModifiedUTF8 {
    /// The length prefix is an unsigned 16-bit integer.
    static let maxEncodedLength = 65535

    /// A string longer than `maxLength` bytes is cut at a character boundary, never inside a surrogate pair.
    static func encode(_ string: String, maxLength: Int = maxEncodedLength) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf16.count)
        for scalar in string.unicodeScalars {
            var scalarBytes: [UInt8] = []
            for unit in scalar.utf16 {
                appendCodeUnit(unit, to: &scalarBytes)
            }
            if bytes.count + scalarBytes.count > maxLength { break }
            bytes.append(contentsOf: scalarBytes)
        }
        return bytes
    }

    private static func appendCodeUnit(_ unit: UInt16, to bytes: inout [UInt8]) {
        switch unit {
        case 0x0001...0x007F:
            bytes.append(UInt8(unit))
        case 0x0000, 0x0080...0x07FF:
            bytes.append(UInt8(0xC0 | (unit >> 6)))
            bytes.append(UInt8(0x80 | (unit & 0x3F)))
        default:
            bytes.append(UInt8(0xE0 | (unit >> 12)))
            bytes.append(UInt8(0x80 | ((unit >> 6) & 0x3F)))
            bytes.append(UInt8(0x80 | (unit & 0x3F)))
        }
    }

    /// Also accepts plain 4-byte UTF-8, which some third-party tools write. Malformed bytes and lone surrogates
    /// become U+FFFD.
    static func decode<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let input = Array(bytes)
        var units: [UInt16] = []
        units.reserveCapacity(input.count)
        let replacement: UInt16 = 0xFFFD
        var i = 0

        func continuation(_ offset: Int) -> UInt16? {
            let index = i + offset
            guard index < input.count, input[index] & 0xC0 == 0x80 else { return nil }
            return UInt16(input[index] & 0x3F)
        }

        while i < input.count {
            let b0 = input[i]
            if b0 & 0x80 == 0 {
                units.append(UInt16(b0))
                i += 1
            } else if b0 & 0xE0 == 0xC0 {
                if let c1 = continuation(1) {
                    units.append(UInt16(b0 & 0x1F) << 6 | c1)
                    i += 2
                } else {
                    units.append(replacement)
                    i += 1
                }
            } else if b0 & 0xF0 == 0xE0 {
                if let c1 = continuation(1), let c2 = continuation(2) {
                    units.append(UInt16(b0 & 0x0F) << 12 | c1 << 6 | c2)
                    i += 3
                } else {
                    units.append(replacement)
                    i += 1
                }
            } else if b0 & 0xF8 == 0xF0 {
                if let c1 = continuation(1), let c2 = continuation(2), let c3 = continuation(3) {
                    let value = UInt32(b0 & 0x07) << 18 | UInt32(c1) << 12 | UInt32(c2) << 6 | UInt32(c3)
                    if let scalar = Unicode.Scalar(value) {
                        units.append(contentsOf: scalar.utf16)
                    } else {
                        units.append(replacement)
                    }
                    i += 4
                } else {
                    units.append(replacement)
                    i += 1
                }
            } else {
                units.append(replacement)
                i += 1
            }
        }
        // This joins surrogate pairs and turns lone surrogates into U+FFFD
        return String(decoding: units, as: UTF16.self)
    }
}

// MARK: - Parser

final class NBTParser {
    private let data: Data
    private var cursor: Int = 0
    
    init(data: Data) {
        self.data = data
    }
    
    /// Expects data that is already decompressed.
    func parse() -> (name: String, tag: NBTTag)? {
        guard cursor < data.count else { return nil }
        let typeId = readByte()
        guard typeId == 10 else { return nil } // the root is always a compound
        let name = readString()
        let tag = readCompound()
        return (name, tag)
    }
    
    // MARK: - Primitive readers
    
    private func readByte() -> UInt8 {
        guard cursor < data.count else { return 0 }
        let value = data[cursor]
        cursor += 1
        return value
    }
    
    private func readSignedByte() -> Int8 {
        return Int8(bitPattern: readByte())
    }
    
    private func readShort() -> Int16 {
        guard cursor + 2 <= data.count else { return 0 }
        let value = UInt16(data[cursor]) << 8 | UInt16(data[cursor + 1])
        cursor += 2
        return Int16(bitPattern: value)
    }
    
    private func readUnsignedShort() -> UInt16 {
        guard cursor + 2 <= data.count else { return 0 }
        let value = UInt16(data[cursor]) << 8 | UInt16(data[cursor + 1])
        cursor += 2
        return value
    }
    
    private func readInt() -> Int32 {
        guard cursor + 4 <= data.count else { return 0 }
        let value = UInt32(data[cursor]) << 24 |
                    UInt32(data[cursor + 1]) << 16 |
                    UInt32(data[cursor + 2]) << 8 |
                    UInt32(data[cursor + 3])
        cursor += 4
        return Int32(bitPattern: value)
    }
    
    private func readLong() -> Int64 {
        guard cursor + 8 <= data.count else { return 0 }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = value << 8 | UInt64(data[cursor + i])
        }
        cursor += 8
        return Int64(bitPattern: value)
    }
    
    private func readFloat() -> Float {
        let bits = UInt32(bitPattern: readInt())
        return Float(bitPattern: bits)
    }
    
    private func readDouble() -> Double {
        let bits = UInt64(bitPattern: readLong())
        return Double(bitPattern: bits)
    }
    
    private func readString() -> String {
        let length = Int(readUnsignedShort())
        guard length > 0, cursor + length <= data.count else { return "" }
        let stringData = data[cursor..<(cursor + length)]
        cursor += length
        return JavaModifiedUTF8.decode(stringData)
    }
    
    // MARK: - Tag readers
    
    /// Same limit as in Minecraft. Without one a crafted level.dat overflows the stack.
    private static let maxDepth = 512
    private var depth = 0

    private func readTag(typeId: UInt8) -> NBTTag {
        if typeId == 9 || typeId == 10 {
            guard depth < Self.maxDepth else {
                cursor = data.count   // skip the rest of the file, it cannot be trusted
                return .end
            }
            depth += 1
            defer { depth -= 1 }
            return typeId == 9 ? .list(readList()) : .compound(readCompoundContents())
        }
        switch typeId {
        case 0: return .end
        case 1: return .byte(readSignedByte())
        case 2: return .short(readShort())
        case 3: return .int(readInt())
        case 4: return .long(readLong())
        case 5: return .float(readFloat())
        case 6: return .double(readDouble())
        case 7: return .byteArray(readByteArray())
        case 8: return .string(readString())
        case 9: return .list(readList())
        case 10: return .compound(readCompoundContents())
        case 11: return .intArray(readIntArray())
        case 12: return .longArray(readLongArray())
        default: return .end
        }
    }
    
    private func readByteArray() -> [Int8] {
        let count = Int(readInt())
        guard count > 0, cursor + count <= data.count else { return [] }
        var result = [Int8](repeating: 0, count: count)
        for i in 0..<count {
            result[i] = Int8(bitPattern: data[cursor + i])
        }
        cursor += count
        return result
    }
    
    private func readIntArray() -> [Int32] {
        let count = Int(readInt())
        guard count > 0, cursor + count * 4 <= data.count else { return [] }
        var result = [Int32]()
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(readInt())
        }
        return result
    }
    
    private func readLongArray() -> [Int64] {
        let count = Int(readInt())
        guard count > 0, cursor + count * 8 <= data.count else { return [] }
        var result = [Int64]()
        result.reserveCapacity(count)
        for _ in 0..<count {
            result.append(readLong())
        }
        return result
    }
    
    private func readList() -> NBTListPayload {
        let elementTypeId = readByte()
        let count = Int(readInt())
        guard count > 0, cursor + count <= data.count else {
            return NBTListPayload(elementTypeId: elementTypeId, elements: [])
        }
        var elements = [NBTTag]()
        elements.reserveCapacity(count)
        for _ in 0..<count {
            elements.append(readTag(typeId: elementTypeId))
        }
        return NBTListPayload(elementTypeId: elementTypeId, elements: elements)
    }
    
    private func readCompound() -> NBTTag {
        return .compound(readCompoundContents())
    }
    
    private func readCompoundContents() -> [String: NBTTag] {
        var result = [String: NBTTag]()
        while cursor < data.count {
            let typeId = readByte()
            if typeId == 0 { break } // end tag
            let name = readString()
            let tag = readTag(typeId: typeId)
            result[name] = tag
        }
        return result
    }
}

// MARK: - Writer

final class NBTWriter {
    private var buffer = Data()
    
    /// The result is not compressed, see `writeLevelDatNBT`.
    func write(name: String, tag: NBTTag) -> Data {
        buffer = Data()
        writeByte(tag.tagTypeId)
        writeString(name)
        writeTagPayload(tag)
        return buffer
    }
    
    // MARK: - Primitive writers
    
    private func writeByte(_ value: UInt8) {
        buffer.append(value)
    }
    
    private func writeSignedByte(_ value: Int8) {
        buffer.append(UInt8(bitPattern: value))
    }
    
    private func writeShort(_ value: Int16) {
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }
    
    private func writeUnsignedShort(_ value: UInt16) {
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }
    
    private func writeInt(_ value: Int32) {
        buffer.append(UInt8((value >> 24) & 0xFF))
        buffer.append(UInt8((value >> 16) & 0xFF))
        buffer.append(UInt8((value >> 8) & 0xFF))
        buffer.append(UInt8(value & 0xFF))
    }
    
    private func writeLong(_ value: Int64) {
        for i in stride(from: 56, through: 0, by: -8) {
            buffer.append(UInt8((value >> i) & 0xFF))
        }
    }
    
    private func writeFloat(_ value: Float) {
        writeInt(Int32(bitPattern: value.bitPattern))
    }
    
    private func writeDouble(_ value: Double) {
        writeLong(Int64(bitPattern: value.bitPattern))
    }
    
    private func writeString(_ value: String) {
        let encoded = JavaModifiedUTF8.encode(value)
        writeUnsignedShort(UInt16(encoded.count))
        buffer.append(contentsOf: encoded)
    }
    
    // MARK: - Tag writer
    
    private func writeTagPayload(_ tag: NBTTag) {
        switch tag {
        case .end:
            break
        case .byte(let v):
            writeSignedByte(v)
        case .short(let v):
            writeShort(v)
        case .int(let v):
            writeInt(v)
        case .long(let v):
            writeLong(v)
        case .float(let v):
            writeFloat(v)
        case .double(let v):
            writeDouble(v)
        case .byteArray(let arr):
            writeInt(Int32(arr.count))
            for b in arr {
                writeSignedByte(b)
            }
        case .string(let v):
            writeString(v)
        case .list(let payload):
            writeByte(payload.elementTypeId)
            writeInt(Int32(payload.elements.count))
            for element in payload.elements {
                writeTagPayload(element)
            }
        case .compound(let dict):
            // Sorted, so the same tree always gives the same bytes
            for (key, value) in dict.sorted(by: { $0.key < $1.key }) {
                writeByte(value.tagTypeId)
                writeString(key)
                writeTagPayload(value)
            }
            writeByte(0) // end tag
        case .intArray(let arr):
            writeInt(Int32(arr.count))
            for v in arr {
                writeInt(v)
            }
        case .longArray(let arr):
            writeInt(Int32(arr.count))
            for v in arr {
                writeLong(v)
            }
        }
    }
}

// MARK: - level.dat

/// Reads any gzipped NBT file, so it works for playerdata/<uuid>.dat too.
func readLevelDatNBT(at url: URL) -> (name: String, tag: NBTTag)? {
    guard let rawData = try? Data(contentsOf: url),
          let decompressed = decompressGzip(rawData) else {
        return nil
    }
    let parser = NBTParser(data: decompressed)
    return parser.parse()
}

/// Keeps the file it replaces as a backup next to it.
func writeLevelDatNBT(name: String, tag: NBTTag, to url: URL) throws {
    let writer = NBTWriter()
    let nbtData = writer.write(name: name, tag: tag)
    
    guard let compressed = compressGzip(nbtData) else {
        throw NSError(domain: "NBTService", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Failed to compress NBT data"
        ])
    }
    
    let fm = FileManager.default
    
    // Minecraft calls its own backup level.dat_old. Player files keep their name plus ".old", otherwise all of
    // playerdata/ would share one backup.
    let backupURL = url.lastPathComponent == "level.dat"
        ? url.deletingLastPathComponent().appendingPathComponent("level.dat_old")
        : url.appendingPathExtension("old")
    if fm.fileExists(atPath: url.path(percentEncoded: false)) {
        // There may be no backup yet
        try? fm.removeItem(at: backupURL)
        // The file can disappear after the check
        try? fm.copyItem(at: url, to: backupURL)
    }
    
    try compressed.write(to: url, options: Data.WritingOptions.atomic)
}
