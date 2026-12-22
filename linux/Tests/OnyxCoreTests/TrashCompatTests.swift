import XCTest
@testable import OnyxCore

final class TrashCompatTests: XCTestCase {
    private var root: URL!
    private var trash: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-trash-\(UUID().uuidString)")
        trash = root.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testHomeTrashFollowsXDGDataHome() {
        XCTAssertEqual(TrashCompat.homeTrash(environment: ["XDG_DATA_HOME": "/data"]).path, "/data/Trash")
    }

    func testFileMovesIntoTrashWithInfoRecord() throws {
        let file = root.appendingPathComponent("My World.zip")
        try Data("x".utf8).write(to: file)

        let trashed = try TrashCompat.trashItem(at: file, trashRoot: trash)

        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(trashed.path, trash.appendingPathComponent("files/My World.zip").path)
        XCTAssertEqual(try Data(contentsOf: trashed), Data("x".utf8))
        let info = try String(contentsOf: trash.appendingPathComponent("info/My World.zip.trashinfo"), encoding: .utf8)
        let lines = info.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "[Trash Info]")
        XCTAssertTrue(lines.contains("Path=" + file.standardizedFileURL.path.replacingOccurrences(of: " ", with: "%20")))
        let date = try XCTUnwrap(lines.first { $0.hasPrefix("DeletionDate=") })
        XCTAssertNotNil(date.range(of: #"^DeletionDate=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#, options: .regularExpression))
    }

    func testSameNameGetsUniqueTrashName() throws {
        for _ in 0..<2 {
            let dir = root.appendingPathComponent("instance")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("instance.json"))
            try TrashCompat.trashItem(at: dir, trashRoot: trash)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: trash.appendingPathComponent("files").path).sorted()
        XCTAssertEqual(files, ["instance", "instance.2"])
        let infos = try FileManager.default.contentsOfDirectory(atPath: trash.appendingPathComponent("info").path).sorted()
        XCTAssertEqual(infos, ["instance.2.trashinfo", "instance.trashinfo"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent("files/instance.2/instance.json").path))
    }

    func testTrashNames() {
        XCTAssertEqual(TrashCompat.trashName(for: "a.zip", attempt: 1), "a.zip")
        XCTAssertEqual(TrashCompat.trashName(for: "a.zip", attempt: 3), "a.3.zip")
        XCTAssertEqual(TrashCompat.trashName(for: ".hidden", attempt: 2), ".hidden.2")
    }

    func testMissingItemLeavesNoRecord() {
        XCTAssertThrowsError(try TrashCompat.trashItem(at: root.appendingPathComponent("nope"), trashRoot: trash))
        let infos = (try? FileManager.default.contentsOfDirectory(atPath: trash.appendingPathComponent("info").path)) ?? []
        XCTAssertEqual(infos, [])
    }
}
