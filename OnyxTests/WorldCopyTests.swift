import XCTest
@testable import Onyx

@MainActor
final class WorldCopyTests: XCTestCase {
    private var saves: URL!

    override func setUp() async throws {
        saves = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxWorldCopy_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: saves)
    }

    private func levelName(in folder: String) -> String? {
        guard case .compound(let root)? = readLevelDatNBT(at: saves.appendingPathComponent("\(folder)/level.dat"))?.tag,
              case .compound(let data)? = root["Data"], case .string(let name)? = data["LevelName"] else { return nil }
        return name
    }

    func testCopiesGetANumberInTheFolderAndTheWorldName() async throws {
        let world = saves.appendingPathComponent("My World")
        try FileManager.default.createDirectory(at: world, withIntermediateDirectories: true)
        try writeLevelDatNBT(
            name: "",
            tag: .compound(["Data": .compound(["LevelName": .string("My World")])]),
            to: world.appendingPathComponent("level.dat")
        )
        let item = WorldItem(id: UUID(), folderURL: world, name: "My World", instanceId: UUID(), instanceName: "Test", lastPlayed: Date())
        let service = WorldService()

        try await service.duplicateWorld(item, copySuffix: "Kopie")
        try await service.duplicateWorld(item, copySuffix: "Kopie")

        XCTAssertEqual(levelName(in: "My World Copy"), "My World (Kopie)")
        XCTAssertEqual(levelName(in: "My World Copy 2"), "My World (Kopie 2)")
        XCTAssertEqual(levelName(in: "My World"), "My World")
    }
}
