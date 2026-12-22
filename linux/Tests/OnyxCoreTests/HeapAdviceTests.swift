import XCTest
@testable import OnyxCore

final class HeapAdviceTests: XCTestCase {

    func testTooLargeAboveTwoThirdsOfTheRAM() {
        XCTAssertFalse(HeapAdvice.isTooLarge(ramMB: 4096, physicalMB: 8192))
        XCTAssertFalse(HeapAdvice.isTooLarge(ramMB: 5120, physicalMB: 8192))   // 62.5 %
        XCTAssertTrue(HeapAdvice.isTooLarge(ramMB: 6144, physicalMB: 8192))    // 75 %
        XCTAssertFalse(HeapAdvice.isTooLarge(ramMB: 8192, physicalMB: 16384))
        XCTAssertFalse(HeapAdvice.isTooLarge(ramMB: 8192, physicalMB: 0), "unknown RAM: no warning")
    }

    func testSuggestionIsHalfTheRAMInSteps() {
        XCTAssertEqual(HeapAdvice.suggestedMB(physicalMB: 8192), 4096)
        XCTAssertEqual(HeapAdvice.suggestedMB(physicalMB: 16384), 8192)
        XCTAssertEqual(HeapAdvice.suggestedMB(physicalMB: 7000), 3072)
        XCTAssertEqual(HeapAdvice.suggestedMB(physicalMB: 2048), 2048, "never below 2 GB")
    }

    func testModpackSizing() {
        XCTAssertNil(HeapAdvice.modpackMB(modCount: 80, currentMB: 4096, defaultMB: 4096, physicalMB: 16384))
        XCTAssertEqual(HeapAdvice.modpackMB(modCount: 200, currentMB: 4096, defaultMB: 4096, physicalMB: 16384), 6144)
        XCTAssertEqual(HeapAdvice.modpackMB(modCount: 350, currentMB: 4096, defaultMB: 4096, physicalMB: 32768), 8192)
        // At most half the RAM, so an 8 GB machine stays at 4 GB
        XCTAssertNil(HeapAdvice.modpackMB(modCount: 350, currentMB: 4096, defaultMB: 4096, physicalMB: 8192))
        XCTAssertEqual(HeapAdvice.modpackMB(modCount: 350, currentMB: 4096, defaultMB: 4096, physicalMB: 12288), 6144)
        // A value the player chose is kept
        XCTAssertNil(HeapAdvice.modpackMB(modCount: 350, currentMB: 3072, defaultMB: 4096, physicalMB: 32768))
    }

    func testModCountAndGigabytes() {
        XCTAssertEqual(HeapAdvice.modCount(inPackFiles: ["mods/a.jar", "mods/b.jar.disabled", "config/a.toml",
                                                         "resourcepacks/x.zip", "mods/readme.txt"]), 2)
        XCTAssertEqual(HeapAdvice.gigabytes(4096), "4")
        XCTAssertEqual(HeapAdvice.gigabytes(4608), "4.5")
    }

    func testSkipsMemoryWarningDefaultsOff() throws {
        let old = #"{"id":"6A3B0B37-6F2D-4C0E-9C7B-0D0E0F101112","name":"Old","minecraftVersion":"1.20.1"}"#
        XCTAssertFalse(try JSONDecoder().decode(Instance.self, from: Data(old.utf8)).skipsMemoryWarning)
    }
}
