import XCTest
@testable import OnyxCore

final class HorizonResourcePacksTests: XCTestCase {

    private let options = """
    version:4671
    fov:0.25
    resourcePacks:["vanilla","file/Faithful.zip"]
    incompatibleResourcePacks:[]
    key_key.jump:key.keyboard.space

    """

    func testReadsTheTurnedOnFilePacks() {
        XCTAssertEqual(HorizonPackOptions.packs(in: options), ["vanilla", "file/Faithful.zip"])
        XCTAssertEqual(HorizonPackOptions.enabledFiles(in: options), ["Faithful.zip"])
    }

    func testTurningOnAddsOnTopAndKeepsEveryOtherLine() {
        let updated = HorizonPackOptions.setting(options, fileName: "Fresh Animations.zip", on: true)
        XCTAssertEqual(HorizonPackOptions.packs(in: updated), ["vanilla", "file/Faithful.zip", "file/Fresh Animations.zip"])
        XCTAssertTrue(updated.contains("resourcePacks:[\"vanilla\",\"file/Faithful.zip\",\"file/Fresh Animations.zip\"]\n"))
        for line in ["version:4671", "fov:0.25", "incompatibleResourcePacks:[]", "key_key.jump:key.keyboard.space"] {
            XCTAssertTrue(updated.contains(line + "\n"), line)
        }
    }

    func testTurningOffRemovesOnlyThatPack() {
        let updated = HorizonPackOptions.setting(options, fileName: "Faithful.zip", on: false)
        XCTAssertEqual(HorizonPackOptions.packs(in: updated), ["vanilla"])
        XCTAssertTrue(updated.contains("fov:0.25\n"))
    }

    func testTurningOnTwiceDoesNotDuplicate() {
        let once = HorizonPackOptions.setting(options, fileName: "Faithful.zip", on: true)
        XCTAssertEqual(HorizonPackOptions.packs(in: once), ["vanilla", "file/Faithful.zip"])
    }

    func testAnOptionsFileWithoutTheLineGetsOne() {
        let updated = HorizonPackOptions.setting("fov:0.0\n", fileName: "Pack.zip", on: true)
        XCTAssertEqual(updated, "fov:0.0\nresourcePacks:[\"vanilla\",\"file/Pack.zip\"]\n")
    }

    func testNoOptionsFileYet() {
        let updated = HorizonPackOptions.setting("", fileName: "Pack.zip", on: true)
        XCTAssertEqual(updated, "resourcePacks:[\"vanilla\",\"file/Pack.zip\"]\n")
    }

    func testAnUnreadableLineIsReplacedNotKept() {
        let broken = "resourcePacks:[vanilla\nfov:0.0\n"
        XCTAssertEqual(HorizonPackOptions.packs(in: broken), [])
        let updated = HorizonPackOptions.setting(broken, fileName: "Pack.zip", on: true)
        XCTAssertEqual(HorizonPackOptions.packs(in: updated), ["vanilla", "file/Pack.zip"])
        XCTAssertTrue(updated.contains("fov:0.0\n"))
    }
}
