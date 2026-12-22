import XCTest
@testable import OnyxCore

final class InstanceTests: XCTestCase {

    private let testID = UUID()

    func testASCIIName() {
        let result = Instance.generateSafeFolderName(from: "My Instance", id: testID)
        XCTAssertTrue(result.allSatisfy { $0.isASCII }, "Folder name must be pure ASCII")
        XCTAssertFalse(result.contains(" "), "No spaces in folder name")
    }

    func testSimpleName() {
        let result = Instance.generateSafeFolderName(from: "Vanilla", id: testID)
        let shortHash = String(testID.uuidString.prefix(8))
        XCTAssertTrue(result.hasPrefix("vanilla-"), "Name should be lowercased")
        XCTAssertTrue(result.contains(shortHash), "Should contain UUID prefix")
    }

    func testNameWithSpaces() {
        let result = Instance.generateSafeFolderName(from: "My Cool Instance", id: testID)
        XCTAssertFalse(result.contains(" "), "Spaces should be converted to hyphens")
        XCTAssertTrue(result.contains("my-cool-instance") || result.contains("my"), "Name parts should be preserved")
    }

    func testCyrillicName() {
        let result = Instance.generateSafeFolderName(from: "Мій Інстанс", id: testID)
        XCTAssertTrue(result.allSatisfy { $0.isASCII }, "Cyrillic must be transliterated to ASCII")
        XCTAssertFalse(result.isEmpty, "Transliterated name should not be empty")
    }

    func testJapaneseName() {
        let result = Instance.generateSafeFolderName(from: "マインクラフト", id: testID)
        XCTAssertTrue(result.allSatisfy { $0.isASCII }, "Japanese characters should be transliterated or filtered")
    }

    func testMixedLanguageName() {
        let result = Instance.generateSafeFolderName(from: "My Сервер 123", id: testID)
        XCTAssertTrue(result.allSatisfy { $0.isASCII }, "Mixed language name should produce ASCII output")
        XCTAssertTrue(result.contains("123"), "Numbers should be preserved")
    }

    func testEmptyName() {
        let result = Instance.generateSafeFolderName(from: "", id: testID)
        XCTAssertTrue(result.hasPrefix("Instance-"), "Empty name should use fallback")
        let shortHash = String(testID.uuidString.prefix(8))
        XCTAssertTrue(result.contains(shortHash), "Fallback should include UUID prefix")
    }

    func testWhitespaceOnlyName() {
        let result = Instance.generateSafeFolderName(from: "   ", id: testID)
        // Nothing is left after trimming, so this takes the fallback name
        XCTAssertFalse(result.isEmpty, "Whitespace-only name should not produce empty folder name")
        XCTAssertTrue(result.allSatisfy { $0.isASCII }, "Should produce ASCII output")
    }

    func testSpecialCharacters() {
        let result = Instance.generateSafeFolderName(from: "test/../../etc", id: testID)
        XCTAssertFalse(result.contains("/"), "No path separators")
        XCTAssertFalse(result.contains(".."), "No parent directory traversal")
    }

    func testBackslashTraversal() {
        let result = Instance.generateSafeFolderName(from: "test\\..\\..\\etc", id: testID)
        XCTAssertFalse(result.contains("\\"), "No backslash path separators")
        XCTAssertFalse(result.contains(".."), "No parent directory traversal")
    }

    func testDotPrefix() {
        let result = Instance.generateSafeFolderName(from: ".hidden", id: testID)
        XCTAssertFalse(result.hasPrefix("."), "Should not start with dot (hidden file)")
    }

    func testDoubleDotName() {
        let result = Instance.generateSafeFolderName(from: "..", id: testID)
        XCTAssertFalse(result.contains(".."), "Should not contain parent directory traversal")
    }

    func testContainsIDSuffix() {
        let result = Instance.generateSafeFolderName(from: "Test", id: testID)
        let shortHash = String(testID.uuidString.prefix(8))
        XCTAssertTrue(result.contains(shortHash), "Should contain short UUID hash")
    }

    func testDifferentIDsProduceDifferentNames() {
        let id1 = UUID()
        let id2 = UUID()
        let result1 = Instance.generateSafeFolderName(from: "Same Name", id: id1)
        let result2 = Instance.generateSafeFolderName(from: "Same Name", id: id2)
        XCTAssertNotEqual(result1, result2, "Same name with different IDs should produce different folder names")
    }

    func testLeadingHyphens() {
        let result = Instance.generateSafeFolderName(from: "---test---", id: testID)
        XCTAssertFalse(result.hasPrefix("-"), "Should not start with hyphen after trimming")
    }

    func testLeadingUnderscores() {
        let result = Instance.generateSafeFolderName(from: "___test", id: testID)
        XCTAssertFalse(result.hasPrefix("_"), "Should not start with underscore after trimming")
    }

    func testDoubleHyphens() {
        let result = Instance.generateSafeFolderName(from: "test  name", id: testID)
        // Two spaces turn into two hyphens first
        XCTAssertFalse(result.contains("--"), "Double hyphens should be collapsed")
    }

    func testOutputIsLowercased() {
        let result = Instance.generateSafeFolderName(from: "UPPERCASE", id: testID)
        let namePart = result.components(separatedBy: "-").dropLast().joined(separator: "-")
        XCTAssertEqual(namePart, namePart.lowercased(), "Name portion should be lowercased")
    }

    // MARK: - Forge folders

    func testForgeFolderNamesOfAllAges() {
        func matches(_ folder: String, _ version: String, _ minecraft: String) -> Bool {
            LaunchController.isForgeFolder(folder, loaderVersion: version, minecraftVersion: minecraft, isNeoForge: false)
        }
        XCTAssertTrue(matches("1.20.1-forge-47.2.0", "1.20.1-47.2.0", "1.20.1"))
        XCTAssertTrue(matches("1.12.2-forge-14.23.5.2859", "1.12.2-14.23.5.2859", "1.12.2"))
        XCTAssertTrue(matches("1.8.9-forge1.8.9-11.15.1.2318-1.8.9", "1.8.9-11.15.1.2318", "1.8.9"))
        XCTAssertTrue(matches("1.8.9-forge1.8.9-11.15.1.2318-1.8.9", "1.8.9-11.15.1.2318-1.8.9", "1.8.9"))
        XCTAssertTrue(matches("1.8-forge1.8-11.14.4.1563", "1.8-11.14.4.1563", "1.8"))
        XCTAssertTrue(matches("1.7.10-Forge10.13.4.1614-1.7.10", "1.7.10-10.13.4.1614", "1.7.10"))

        XCTAssertFalse(matches("1.20.1-forge-47.1.30", "1.20.1-47.1.3", "1.20.1"))
        XCTAssertFalse(matches("1.8.9", "1.8.9-11.15.1.2318", "1.8.9"))
        XCTAssertFalse(matches("neoforge-47.2.0", "1.20.1-47.2.0", "1.20.1"))
    }

    func testNeoForgeFolderNames() {
        func matches(_ folder: String, _ version: String) -> Bool {
            LaunchController.isForgeFolder(folder, loaderVersion: version, minecraftVersion: "1.21.1", isNeoForge: true)
        }
        XCTAssertTrue(matches("neoforge-21.1.77", "21.1.77"))
        XCTAssertFalse(matches("neoforge-21.1.77", "21.1.7"))
        XCTAssertFalse(matches("neoforge-121.1.7", "21.1.7"))
        XCTAssertFalse(matches("1.21.1-forge-21.1.77", "21.1.77"))
    }
}
