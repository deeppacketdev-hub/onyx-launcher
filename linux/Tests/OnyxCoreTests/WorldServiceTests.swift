import XCTest
@testable import OnyxCore

@MainActor
final class WorldServiceTests: XCTestCase {
    private var root: URL!
    private var service: WorldService!

    private let survival = Instance(name: "Survival", minecraftVersion: "1.21.1", folderName: "survival")
    private let vanilla = Instance(name: "Vanilla", minecraftVersion: "1.8.9", folderName: "vanilla")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-worlds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        service = WorldService()
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private func saves(of instance: Instance) -> URL {
        root.appendingPathComponent(instance.directoryName).appendingPathComponent(".minecraft/saves")
    }

    @discardableResult
    private func addWorld(_ folderName: String, levelName: String?, to instance: Instance, played: Date? = nil) throws -> URL {
        let folder = saves(of: instance).appendingPathComponent(folderName)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("region"), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: folder.appendingPathComponent("region/r.0.0.mca"))
        guard let levelName else { return folder }
        let level = folder.appendingPathComponent("level.dat")
        try writeLevelDatNBT(name: "", tag: .compound(["Data": .compound(["LevelName": .string(levelName)])]), to: level)
        if let played {
            try FileManager.default.setAttributes([.modificationDate: played], ofItemAtPath: level.path(percentEncoded: false))
        }
        return folder
    }

    private func levelName(of folder: URL) -> String? {
        guard case .compound(let root)? = readLevelDatNBT(at: folder.appendingPathComponent("level.dat"))?.tag,
              case .compound(let data)? = root["Data"], case .string(let name)? = data["LevelName"] else { return nil }
        return name
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    private func load(_ instances: [Instance]) async {
        await service.loadWorlds(instances: instances, instancesRoot: root)
    }

    // MARK: - Tests

    func testWorldsOfAllInstancesNewestFirst() async throws {
        let now = Date()
        try addWorld("old-folder", levelName: "Old World", to: survival, played: now.addingTimeInterval(-7_200))
        try addWorld("fresh", levelName: "Fresh Start", to: vanilla, played: now.addingTimeInterval(-60))
        // Without level.dat the folder's name and date are used, so this one is the newest
        try addWorld("Hardcore", levelName: nil, to: vanilla)
        try Data("x".utf8).write(to: saves(of: survival).appendingPathComponent("notes.txt"))
        let empty = Instance(name: "Empty", minecraftVersion: "1.20.1", folderName: "empty")

        await load([survival, vanilla, empty])

        XCTAssertFalse(service.isLoading)
        XCTAssertEqual(service.worlds.map(\.name), ["Hardcore", "Fresh Start", "Old World"])
        XCTAssertEqual(service.worlds.last?.instanceName, "Survival")
        XCTAssertEqual(service.worlds.last?.folderURL.lastPathComponent, "old-folder")

        // The sizes are counted later
        for _ in 0..<100 where service.worlds.contains(where: { $0.sizeBytes == nil }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(service.worlds.last?.sizeBytes), 4096)
    }

    func testZipInTheSavesFolderBecomesAWorld() async throws {
        let source = try addWorld("Packed", levelName: "Packed World", to: vanilla)
        let saves = saves(of: survival)
        try FileManager.default.createDirectory(at: saves, withIntermediateDirectories: true)
        let zip = saves.appendingPathComponent("Packed.zip")
        try ZipCompat.zipDirectory(source, to: zip)

        await load([survival])

        XCTAssertFalse(exists(zip))
        XCTAssertEqual(service.worlds.map(\.name), ["Packed World"])
        XCTAssertEqual(service.worlds.first?.folderURL.lastPathComponent, "Packed")
    }

    func testCopiesGetANumberInTheFolderAndTheWorldName() async throws {
        let folder = try addWorld("World", levelName: "My World", to: survival)
        await load([survival])
        let item = try XCTUnwrap(service.worlds.first)

        try await service.duplicateWorld(item, copySuffix: "Kopie")
        try await service.duplicateWorld(item, copySuffix: "Kopie")

        let saves = saves(of: survival)
        XCTAssertEqual(levelName(of: saves.appendingPathComponent("World Copy")), "My World (Kopie)")
        XCTAssertEqual(levelName(of: saves.appendingPathComponent("World Copy 2")), "My World (Kopie 2)")
        XCTAssertEqual(levelName(of: folder), "My World")
        XCTAssertTrue(exists(saves.appendingPathComponent("World Copy/region/r.0.0.mca")))
    }

    func testBackupCanBeInstalledAgain() async throws {
        try addWorld("World", levelName: "My World!", to: survival)
        await load([survival])

        let archive = try await service.backupWorld(try XCTUnwrap(service.worlds.first))

        XCTAssertEqual(archive.deletingLastPathComponent().lastPathComponent, "backups")
        XCTAssertTrue(archive.lastPathComponent.hasPrefix("My_World_-Backup-"), archive.lastPathComponent)
        let entries = try ZipCompat.listEntries(in: archive)
        XCTAssertTrue(entries.contains("level.dat") && entries.contains("region/r.0.0.mca"), "\(entries)")
        let restored = try await WorldService.installWorld(from: archive, to: saves(of: vanilla), suggestedName: "Restored")
        XCTAssertEqual(levelName(of: restored), "My World!")
    }

    func testDeleteRemovesTheFolderAndTheItem() async throws {
        let keep = try addWorld("keep", levelName: "Keep", to: survival)
        let doomed = try addWorld("doomed", levelName: "Doomed", to: survival)
        await load([survival])

        try await service.deleteWorld(try XCTUnwrap(service.worlds.first { $0.name == "Doomed" }))

        XCTAssertFalse(exists(doomed))
        XCTAssertTrue(exists(keep))
        XCTAssertEqual(service.worlds.map(\.name), ["Keep"])
    }
}
