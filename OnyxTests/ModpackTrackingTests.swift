import XCTest
@testable import Onyx

/// A pack is tracked by the files it installed, see `InstalledModpackMeta.files`.
final class ModpackTrackingTests: XCTestCase {
    private var minecraft: URL!

    override func setUpWithError() throws {
        minecraft = FileManager.default.temporaryDirectory.appendingPathComponent("ModpackTrackingTests-\(UUID().uuidString)")
        for folder in ModpackInstaller.contentFolders {
            try FileManager.default.createDirectory(at: minecraft.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: minecraft)
    }

    private func touch(_ path: String) throws {
        try Data("x".utf8).write(to: minecraft.appendingPathComponent(path))
    }

    private func pack(_ files: [String]?) -> InstalledModpackMeta {
        InstalledModpackMeta(id: "abc", name: "Pack", versionName: "1.0", iconUrl: nil, source: "Modrinth",
                             installedAt: Date(), fileCount: files?.count, summary: nil, files: files)
    }

    func testCurrentURLFollowsDisabledAndMovedFiles() throws {
        try touch("mods/a.jar.disabled")
        try touch("shaderpacks/b.zip") // recorded in mods/, moved by sanitizeModsFolder
        XCTAssertEqual(ModpackInstaller.currentURL(of: "mods/a.jar", in: minecraft)?.lastPathComponent, "a.jar.disabled")
        XCTAssertEqual(ModpackInstaller.currentURL(of: "mods/b.zip", in: minecraft)?.lastPathComponent, "b.zip")
        XCTAssertNil(ModpackInstaller.currentURL(of: "mods/c.jar", in: minecraft))
        XCTAssertNil(ModpackInstaller.currentURL(of: "../escape.jar", in: minecraft))
    }

    func testPackIsGoneOnlyWhenAllFilesAreMissing() throws {
        try touch("mods/a.jar")
        XCTAssertFalse(ModpackInstaller.isGone(pack(["mods/a.jar", "mods/b.jar"]), in: minecraft))
        XCTAssertTrue(ModpackInstaller.isGone(pack(["mods/b.jar"]), in: minecraft))
        // Older installs have no file list, so we can't tell
        XCTAssertFalse(ModpackInstaller.isGone(pack(nil), in: minecraft))
    }

    func testRemoveFilesKeepsSharedFiles() throws {
        try touch("mods/a.jar")
        try touch("mods/shared.jar")
        try touch("resourcepacks/r.zip")
        let removed = ModpackInstaller.removeFiles(
            of: pack(["mods/a.jar", "mods/shared.jar", "resourcepacks/r.zip", "mods/missing.jar"]),
            keeping: ["shared.jar"],
            in: minecraft
        )
        XCTAssertEqual(removed, 2)
        XCTAssertNil(ModpackInstaller.currentURL(of: "mods/a.jar", in: minecraft))
        XCTAssertNil(ModpackInstaller.currentURL(of: "resourcepacks/r.zip", in: minecraft))
        XCTAssertNotNil(ModpackInstaller.currentURL(of: "mods/shared.jar", in: minecraft))
    }

    func testMetaWithoutFilesStillDecodes() throws {
        let json = #"{"id":"cf-1","name":"Old","source":"CurseForge","installedAt":0}"#
        let decoded = try JSONDecoder().decode(InstalledModpackMeta.self, from: Data(json.utf8))
        XCTAssertNil(decoded.files)
        XCTAssertEqual(decoded.name, "Old")
    }

    /// A file the player already has is moved aside, not overwritten.
    func testOverridesKeepThePlayersFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("onyx-overrides-\(UUID().uuidString)")
        let overrides = root.appendingPathComponent("overrides")
        let game = root.appendingPathComponent("minecraft")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: overrides.appendingPathComponent("config"), withIntermediateDirectories: true)
        try fm.createDirectory(at: game.appendingPathComponent("config"), withIntermediateDirectories: true)

        try Data("pack".utf8).write(to: overrides.appendingPathComponent("options.txt"))
        try Data("same".utf8).write(to: overrides.appendingPathComponent("config/mod.toml"))
        try Data("mine".utf8).write(to: game.appendingPathComponent("options.txt"))
        try Data("same".utf8).write(to: game.appendingPathComponent("config/mod.toml"))

        let copied = try ModpackInstaller.copyDirectoryContents(from: overrides, to: game)
        XCTAssertEqual(Set(copied), ["options.txt", "config/mod.toml"])
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("options.txt"), encoding: .utf8), "pack")

        let backups = game.appendingPathComponent(ModpackInstaller.overridesBackupFolder)
        let runs = try fm.contentsOfDirectory(atPath: backups.path(percentEncoded: false))
        XCTAssertEqual(runs.count, 1)
        let run = backups.appendingPathComponent(try XCTUnwrap(runs.first))
        XCTAssertEqual(try String(contentsOf: run.appendingPathComponent("options.txt"), encoding: .utf8), "mine")
        XCTAssertFalse(fm.fileExists(atPath: run.appendingPathComponent("config/mod.toml").path(percentEncoded: false)),
                       "an identical file is not backed up")
    }
}
