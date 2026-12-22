import XCTest
@testable import OnyxCore

final class VersionFilterTests: XCTestCase {

    func testAllCasesExist() {
        let allCases = VersionFilter.allCases
        XCTAssertEqual(allCases.count, 4, "VersionFilter should have exactly 4 cases")
    }

    func testCaseValues() {
        XCTAssertEqual(VersionFilter.release.rawValue, "Release")
        XCTAssertEqual(VersionFilter.snapshot.rawValue, "Snapshot")
        XCTAssertEqual(VersionFilter.oldBeta.rawValue, "Old Beta")
        XCTAssertEqual(VersionFilter.oldAlpha.rawValue, "Old Alpha")
    }

    func testIdentifiable() {
        XCTAssertEqual(VersionFilter.release.id, "Release")
        XCTAssertEqual(VersionFilter.snapshot.id, "Snapshot")
        XCTAssertEqual(VersionFilter.oldBeta.id, "Old Beta")
        XCTAssertEqual(VersionFilter.oldAlpha.id, "Old Alpha")
    }

    func testUniqueIDs() {
        let ids = VersionFilter.allCases.map { $0.id }
        XCTAssertEqual(ids.count, Set(ids).count, "All VersionFilter IDs should be unique")
    }

    func testCaseIterableOrder() {
        let cases = VersionFilter.allCases
        XCTAssertEqual(cases[0], .release)
        XCTAssertEqual(cases[1], .snapshot)
        XCTAssertEqual(cases[2], .oldBeta)
        XCTAssertEqual(cases[3], .oldAlpha)
    }

    func testInitFromRawValue() {
        XCTAssertEqual(VersionFilter(rawValue: "Release"), .release)
        XCTAssertEqual(VersionFilter(rawValue: "Snapshot"), .snapshot)
        XCTAssertEqual(VersionFilter(rawValue: "Old Beta"), .oldBeta)
        XCTAssertEqual(VersionFilter(rawValue: "Old Alpha"), .oldAlpha)
    }

    func testInvalidRawValue() {
        XCTAssertNil(VersionFilter(rawValue: "release"), "Lowercase 'release' should not match")
        XCTAssertNil(VersionFilter(rawValue: ""), "Empty string should not match")
        XCTAssertNil(VersionFilter(rawValue: "Beta"), "Partial match should not work")
        XCTAssertNil(VersionFilter(rawValue: "Forge"), "Non-existent filter should return nil")
    }
}
