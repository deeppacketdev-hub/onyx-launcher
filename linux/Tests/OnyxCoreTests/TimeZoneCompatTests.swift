import XCTest
@testable import OnyxCore

final class TimeZoneCompatTests: XCTestCase {
    private var zoneInfo: URL!

    override func setUpWithError() throws {
        zoneInfo = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-zoneinfo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: zoneInfo.appendingPathComponent("Europe"), withIntermediateDirectories: true)
        try Data("TZif".utf8).write(to: zoneInfo.appendingPathComponent("Europe/Berlin"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: zoneInfo)
    }

    func testZoneWithAZoneInfoFileIsKept() throws {
        let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        XCTAssertEqual(TimeZoneCompat.formatterZone(for: berlin, zoneInfo: zoneInfo).identifier, "Europe/Berlin")
    }

    /// Like on NixOS, where a DateFormatter would crash on the named zone.
    func testZoneWithoutAFileBecomesItsCurrentFixedOffset() throws {
        let kyiv = try XCTUnwrap(TimeZone(identifier: "Europe/Kyiv"))
        let summer = Date(timeIntervalSince1970: 1_751_371_200) // 2025-07-01, UTC+3
        let zone = TimeZoneCompat.formatterZone(for: kyiv, zoneInfo: zoneInfo, now: summer)
        XCTAssertEqual(zone.secondsFromGMT(for: summer), 3 * 3600)
        XCTAssertNotEqual(zone.identifier, "Europe/Kyiv")

        let missingDir = zoneInfo.appendingPathComponent("absent")
        let winter = Date(timeIntervalSince1970: 1_735_732_800) // 2025-01-01, UTC+2
        XCTAssertEqual(TimeZoneCompat.formatterZone(for: kyiv, zoneInfo: missingDir, now: winter).secondsFromGMT(), 2 * 3600)
    }

    func testBuiltInZonesNeedNoFile() throws {
        let gmt = try XCTUnwrap(TimeZone(identifier: "GMT"))
        XCTAssertEqual(TimeZoneCompat.formatterZone(for: gmt, zoneInfo: zoneInfo).identifier, "GMT")
    }

    func testAFolderIsNotAZone() throws {
        let europe = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let folderOnly = zoneInfo.appendingPathComponent("Europe/Berlin-as-dir")
        try FileManager.default.createDirectory(
            at: folderOnly.appendingPathComponent("Europe/Berlin"), withIntermediateDirectories: true)
        XCTAssertNotEqual(TimeZoneCompat.formatterZone(for: europe, zoneInfo: folderOnly).identifier, "Europe/Berlin")
    }

    /// The replacement is a fixed-offset zone like this one.
    func testFormatterWithTheZoneFormats() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = TimeZone(secondsFromGMT: 3 * 3600)
        XCTAssertEqual(formatter.string(from: Date(timeIntervalSince1970: 0)), "03:00")
    }
}
