import XCTest
@testable import Onyx

final class NBTModifiedUTF8Tests: XCTestCase {

    func testASCIIIsSingleByte() {
        XCTAssertEqual(JavaModifiedUTF8.encode("Abc"), [0x41, 0x62, 0x63])
    }

    func testNULIsEncodedAsTwoBytes() {
        XCTAssertEqual(JavaModifiedUTF8.encode("a\u{0}b"), [0x61, 0xC0, 0x80, 0x62])
    }

    func testBMPCharactersMatchUTF8() {
        let text = "Привіт, Ñandú, 世界"
        XCTAssertEqual(JavaModifiedUTF8.encode(text), Array(text.utf8))
    }

    func testEmojiIsEncodedAsSurrogatePair() {
        // U+1F600 is D83D DE00 in UTF-16, and each surrogate takes 3 bytes (CESU-8)
        XCTAssertEqual(JavaModifiedUTF8.encode("😀"), [0xED, 0xA0, 0xBD, 0xED, 0xB8, 0x80])
    }

    func testEncodingTruncatesAtCharacterBoundary() {
        // 3 bytes of ASCII and a 6 byte emoji against a 5 byte limit
        XCTAssertEqual(JavaModifiedUTF8.encode("abc😀", maxLength: 5), [0x61, 0x62, 0x63])
    }

    func testDecodeNUL() {
        XCTAssertEqual(JavaModifiedUTF8.decode([0x61, 0xC0, 0x80, 0x62]), "a\u{0}b")
    }

    func testDecodeSurrogatePair() {
        XCTAssertEqual(JavaModifiedUTF8.decode([0xED, 0xA0, 0xBD, 0xED, 0xB8, 0x80]), "😀")
    }

    func testDecodeAcceptsStandardFourByteUTF8() {
        XCTAssertEqual(JavaModifiedUTF8.decode(Array("😀".utf8)), "😀")
    }

    func testDecodeMalformedInputDoesNotDropTheString() {
        XCTAssertEqual(JavaModifiedUTF8.decode([0x61, 0xC3, 0x62]), "a\u{FFFD}b")
    }

    func testRoundTripVariousStrings() {
        let samples = ["", "World", "a\u{0}b", "Світ 🌍 мій", "👨‍👩‍👧‍👦 family", "日本語のワールド", "\u{FFFF}\u{7FF}\u{80}"]
        for sample in samples {
            XCTAssertEqual(JavaModifiedUTF8.decode(JavaModifiedUTF8.encode(sample)), sample, "Round trip failed for \(sample)")
        }
    }

    func testNBTWriterParserRoundTripKeepsEmojiAndNUL() throws {
        let root: NBTTag = .compound([
            "Data": .compound([
                "LevelName": .string("Світ 😀\u{0}end"),
                "Version": .int(19133)
            ])
        ])
        let bytes = NBTWriter().write(name: "", tag: root)
        let parsed = try XCTUnwrap(NBTParser(data: bytes).parse())
        XCTAssertEqual(parsed.name, "")
        XCTAssertEqual(parsed.tag, root)
    }

    func testWrittenStringLengthPrefixCountsModifiedUTF8Bytes() {
        let bytes = NBTWriter().write(name: "😀", tag: .compound([:]))
        // type id (1) + length prefix (2) + name (6) + end tag (1)
        XCTAssertEqual(Array(bytes), [0x0A, 0x00, 0x06, 0xED, 0xA0, 0xBD, 0xED, 0xB8, 0x80, 0x00])
    }
}
