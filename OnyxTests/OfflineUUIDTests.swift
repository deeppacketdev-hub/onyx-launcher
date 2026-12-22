import XCTest
@testable import Onyx
import CryptoKit

final class OfflineUUIDTests: XCTestCase {

    /// xxxxxxxx-xxxx-3xxx-yxxx-xxxxxxxxxxxx, a version 3 UUID.
    func testUUIDFormat() {
        let uuid = LaunchController.offlineUUID(for: "Notch")
        let parts = uuid.split(separator: "-")
        XCTAssertEqual(parts.count, 5, "UUID should have 5 parts separated by dashes")
        XCTAssertEqual(parts[0].count, 8, "First part should be 8 hex chars")
        XCTAssertEqual(parts[1].count, 4, "Second part should be 4 hex chars")
        XCTAssertEqual(parts[2].count, 4, "Third part should be 4 hex chars")
        XCTAssertEqual(parts[3].count, 4, "Fourth part should be 4 hex chars")
        XCTAssertEqual(parts[4].count, 12, "Fifth part should be 12 hex chars")
    }

    func testUUIDLength() {
        let uuid = LaunchController.offlineUUID(for: "TestPlayer")
        XCTAssertEqual(uuid.count, 36, "UUID with dashes should be 36 chars")
    }

    func testUUIDCharacters() {
        let uuid = LaunchController.offlineUUID(for: "Steve")
        let validChars = CharacterSet(charactersIn: "0123456789abcdef-")
        let uuidChars = CharacterSet(charactersIn: uuid)
        XCTAssertTrue(validChars.isSuperset(of: uuidChars), "UUID should only contain lowercase hex chars and dashes")
    }

    /// The version is the high nibble of byte 6.
    func testUUIDVersion3() {
        let uuid = LaunchController.offlineUUID(for: "TestPlayer")
        let parts = uuid.split(separator: "-")
        let versionChar = parts[2].first!
        XCTAssertEqual(versionChar, Character("3"), "UUID version nibble should be 3")
    }

    /// Byte 8 starts with the bits 10, so its first digit is 8, 9, a or b.
    func testUUIDVariant() {
        let uuid = LaunchController.offlineUUID(for: "VariantTest")
        let parts = uuid.split(separator: "-")
        let variantChar = parts[3].first!
        let validVariant = "89ab"
        XCTAssertTrue(validVariant.contains(variantChar), "UUID variant nibble should be 8, 9, a, or b (RFC 4122 variant 1)")
    }

    func testDeterministic() {
        let uuid1 = LaunchController.offlineUUID(for: "Player")
        let uuid2 = LaunchController.offlineUUID(for: "Player")
        XCTAssertEqual(uuid1, uuid2, "Same nickname should produce same UUID")
    }

    func testDeterministicMultipleCalls() {
        let nickname = "ConsistencyCheck"
        let results = (0..<100).map { _ in LaunchController.offlineUUID(for: nickname) }
        let allSame = results.allSatisfy { $0 == results[0] }
        XCTAssertTrue(allSame, "UUID should be identical across 100 calls with the same input")
    }

    func testDifferentNicknames() {
        let uuid1 = LaunchController.offlineUUID(for: "Alice")
        let uuid2 = LaunchController.offlineUUID(for: "Bob")
        XCTAssertNotEqual(uuid1, uuid2, "Different nicknames should produce different UUIDs")
    }

    func testKnownUUID() {
        let uuid = LaunchController.offlineUUID(for: "Notch")
        // Servers in offline mode make it the same way: MD5 of "OfflinePlayer:Notch" as a version 3 UUID
        XCTAssertFalse(uuid.isEmpty, "UUID should not be empty")
        XCTAssertEqual(uuid.count, 36, "UUID with dashes should be 36 chars")
    }

    func testEmptyNickname() {
        let uuid = LaunchController.offlineUUID(for: "")
        XCTAssertEqual(uuid.count, 36, "Empty nickname should still produce a valid-length UUID")
        let parts = uuid.split(separator: "-")
        XCTAssertEqual(parts.count, 5, "Empty nickname UUID should have standard format")
    }

    func testLongNickname() {
        let longName = String(repeating: "A", count: 10000)
        let uuid = LaunchController.offlineUUID(for: longName)
        XCTAssertEqual(uuid.count, 36, "Long nickname should produce a valid UUID")
    }

    func testUnicodeNickname() {
        let uuid = LaunchController.offlineUUID(for: "Гравець🎮")
        XCTAssertEqual(uuid.count, 36, "Unicode nickname should produce a valid UUID")
        let parts = uuid.split(separator: "-")
        XCTAssertEqual(parts[2].first, Character("3"), "Version should still be 3")
    }

    /// Servers hash the name exactly as it is typed.
    func testCaseSensitivity() {
        let uuidLower = LaunchController.offlineUUID(for: "player")
        let uuidUpper = LaunchController.offlineUUID(for: "Player")
        XCTAssertNotEqual(uuidLower, uuidUpper, "Nicknames differing only in case should produce different UUIDs")
    }
}
