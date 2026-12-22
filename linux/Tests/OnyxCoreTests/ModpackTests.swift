import XCTest
@testable import OnyxCore

/// Needs no internet, the Modrinth downloads come from a loopback server.
/// Files of a .mrpack are fetched only over https, which that server can't do. So the pack tests check what is kept,
/// refused and reported, but no download.
final class ModpackTests: XCTestCase {
    private var temporaryDirectories: [URL] = []
    private var server: LoopbackHTTPServer?

    override func tearDown() {
        server?.stop()
        server = nil
        for url in temporaryDirectories {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                XCTFail("Could not remove \(url.path): \(error)")
            }
        }
        temporaryDirectories = []
        super.tearDown()
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-modpack-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        temporaryDirectories.append(url)
        return url
    }

    private func write(_ text: String, to url: URL) throws {
        try write(Data(text.utf8), to: url)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// The keys of `files` are paths inside the archive.
    private func makeArchive(named name: String, files: [String: Data]) throws -> URL {
        let root = try makeTemporaryDirectory()
        let content = root.appendingPathComponent("content", isDirectory: true)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        for (path, data) in files {
            try write(data, to: content.appendingPathComponent(path))
        }
        let archive = root.appendingPathComponent(name)
        try ZipCompat.zipDirectory(content, to: archive)
        return archive
    }

    private func mrpackIndex(files: [[String: Any]], minecraft: String = "1.20.1") throws -> Data {
        let index: [String: Any] = [
            "formatVersion": 1,
            "game": "minecraft",
            "versionId": "1.0.0",
            "name": "Test Pack",
            "files": files,
            "dependencies": ["minecraft": minecraft, "fabric-loader": "0.15.0"]
        ]
        return try JSONSerialization.data(withJSONObject: index)
    }

    private func mrpackFile(
        path: String, url: URL, size: Int, sha1: String? = "0", env: [String: String]? = nil
    ) -> [String: Any] {
        var file: [String: Any] = [
            "path": path, "hashes": sha1.map { ["sha1": $0] } ?? [String: String](), "downloads": [url.absoluteString],
            "fileSize": size,
        ]
        if let env { file["env"] = env }
        return file
    }

    private func sha1(of data: Data) throws -> String {
        let url = try makeTemporaryDirectory().appendingPathComponent("hash.bin")
        try data.write(to: url)
        return try ModCompatibility.sha1Hex(of: url)
    }

    /// An https mirror where nobody listens, so every download from it fails.
    private var unreachable: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = 9
        components.path = "/file"
        return components.url ?? URL(fileURLWithPath: "/nonexistent")
    }

    // MARK: .mrpack

    func testMrpackReportsWhatItCannotInstallSkipsClientUnsupportedAndCopiesOverrides() async throws {
        let server = try LoopbackHTTPServer()
        self.server = server
        let modBytes = Data("fake mod jar".utf8)
        server.add("/mod.jar", .data(modBytes))
        let keptBytes = Data("kept".utf8)

        let index = try mrpackIndex(files: [
            // http only, so it must not be fetched
            mrpackFile(path: "mods/mod.jar", url: server.url("/mod.jar"), size: modBytes.count, sha1: try sha1(of: modBytes)),
            mrpackFile(path: "mods/server-only.jar", url: unreachable, size: 6, env: ["client": "unsupported", "server": "required"]),
            mrpackFile(path: "../escape.jar", url: unreachable, size: 1),
            mrpackFile(path: "config/nohash.txt", url: unreachable, size: 1, sha1: nil),
            mrpackFile(path: "mods/kept.jar", url: unreachable, size: keptBytes.count, sha1: try sha1(of: keptBytes)),
        ])
        let pack = try makeArchive(named: "pack.mrpack", files: [
            "modrinth.index.json": index,
            "overrides/config/options.txt": Data("from overrides".utf8),
            "client-overrides/config/client.txt": Data("from client-overrides".utf8)
        ])

        let game = try makeTemporaryDirectory().appendingPathComponent("minecraft")
        try write(keptBytes, to: game.appendingPathComponent("mods/kept.jar"))
        let result = try await ModpackInstaller.installModpack(at: pack, to: game)

        XCTAssertEqual(Set(result.failed), ["mods/mod.jar", "../escape.jar", "config/nohash.txt"])
        // Config files from the overrides are not listed, so they stay when the pack is removed
        XCTAssertEqual(result.files, ["mods/kept.jar"])
        XCTAssertTrue(server.requests.isEmpty, "nothing is fetched over http")
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("mods/kept.jar")), keptBytes, "a verified file is kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("mods/mod.jar").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("mods/server-only.jar").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.deletingLastPathComponent().appendingPathComponent("escape.jar").path))
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("config/options.txt"), encoding: .utf8), "from overrides")
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("config/client.txt"), encoding: .utf8), "from client-overrides")
    }

    func testMrpackKeepsAnExistingFileWithTheRightHashAndReportsTheWrongOne() async throws {
        let index = try mrpackIndex(files: [
            mrpackFile(path: "mods/a.jar", url: unreachable, size: 5, sha1: try sha1(of: Data("old-a".utf8))),
            mrpackFile(path: "mods/b.jar", url: unreachable, size: 12, sha1: try sha1(of: Data("new-b-longer".utf8)))
        ])
        let pack = try makeArchive(named: "pack.mrpack", files: ["modrinth.index.json": index])

        let game = try makeTemporaryDirectory()
        try write("old-a", to: game.appendingPathComponent("mods/a.jar")) // right hash: kept, no download
        try write("old", to: game.appendingPathComponent("mods/b.jar"))   // wrong: downloaded again, which fails here
        let result = try await ModpackInstaller.installModpack(at: pack, to: game)

        XCTAssertEqual(result.failed, ["mods/b.jar"])
        XCTAssertEqual(result.files, ["mods/a.jar"])
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("mods/a.jar"), encoding: .utf8), "old-a")
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("mods/b.jar"), encoding: .utf8), "old", "a failed download leaves the file alone")
    }

    func testAPackForAnotherVersionOrLoaderIsRefusedBeforeAnythingIsInstalled() async throws {
        let index = try mrpackIndex(files: [])   // 1.20.1, Fabric
        let pack = try makeArchive(named: "pack.mrpack", files: [
            "modrinth.index.json": index, "overrides/config/options.txt": Data("x".utf8),
        ])
        for target in [
            ModTarget(gameVersion: "1.21.1", loader: .fabric, kind: .modpack),
            ModTarget(gameVersion: "1.20.1", loader: .forge, kind: .modpack),
            ModTarget(gameVersion: "1.20.1", loader: nil, kind: .modpack),
        ] {
            let game = try makeTemporaryDirectory()
            do {
                try await ModpackInstaller.installModpack(at: pack, to: game, target: target)
                XCTFail("\(target) must be refused")
            } catch {
                XCTAssertEqual(error as? ModInstallError, .wrongModpackTarget)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("config/options.txt").path))
        }
        let game = try makeTemporaryDirectory()
        let result = try await ModpackInstaller.installModpack(
            at: pack, to: game, target: ModTarget(gameVersion: "1.20.1", loader: .fabric, kind: .modpack))
        XCTAssertEqual(result.failed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: game.appendingPathComponent("config/options.txt").path))

        let manifest = try JSONSerialization.data(withJSONObject: [
            "minecraft": ["version": "1.20.1", "modLoaders": [["id": "forge-47.2.0", "primary": true]]],
            "name": "CF Pack", "files": [],
        ] as [String: Any])
        let cfPack = try makeArchive(named: "cf.zip", files: ["manifest.json": manifest])
        do {
            try await ModpackInstaller.installCurseForgeModpack(
                at: cfPack, to: try makeTemporaryDirectory(), target: ModTarget(gameVersion: "1.20.1", loader: .fabric, kind: .modpack))
            XCTFail("a Forge pack must not go into a Fabric instance")
        } catch {
            XCTAssertEqual(error as? ModInstallError, .wrongModpackTarget)
        }
        let cfResult = try await ModpackInstaller.installCurseForgeModpack(
            at: cfPack, to: try makeTemporaryDirectory(), target: ModTarget(gameVersion: "1.20.1", loader: .forge, kind: .modpack))
        XCTAssertEqual(cfResult.failed, [])
    }

    func testMrpackWithoutAnIndexFailsWithA404() async throws {
        let pack = try makeArchive(named: "pack.mrpack", files: ["overrides/readme.txt": Data("x".utf8)])
        let game = try makeTemporaryDirectory()
        do {
            try await ModpackInstaller.installModpack(at: pack, to: game)
            XCTFail("expected an error")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "ModpackInstaller")
            XCTAssertEqual(error.code, 404)
        }
    }

    func testMrpackThatIsNotAZipFailsWithTheUnzipError() async throws {
        let notZip = try makeTemporaryDirectory().appendingPathComponent("broken.mrpack")
        try write("this is not a zip archive", to: notZip)
        let game = try makeTemporaryDirectory()
        do {
            try await ModpackInstaller.installModpack(at: notZip, to: game)
            XCTFail("expected an error")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "ModpackInstaller")
            #if os(Linux)
            XCTAssertEqual(error.code, -1)
            #endif
            XCTAssertTrue(error.localizedDescription.contains("Failed to unzip modpack"), error.localizedDescription)
        }
    }

    func testMrpackMovesMisplacedPacksOutOfTheModsFolder() async throws {
        let shaderPack = try makeArchive(named: "shader.zip", files: ["shaders/final.fsh": Data("void main() {}".utf8)])
        let shaderBytes = try Data(contentsOf: shaderPack)
        let index = try mrpackIndex(files: [])
        let pack = try makeArchive(named: "pack.mrpack", files: [
            "modrinth.index.json": index, "overrides/mods/SuperShaders.zip": shaderBytes,
        ])

        let game = try makeTemporaryDirectory()
        try await ModpackInstaller.installModpack(at: pack, to: game)

        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("mods/SuperShaders.zip").path))
        XCTAssertEqual(try Data(contentsOf: game.appendingPathComponent("shaderpacks/SuperShaders.zip")), shaderBytes)
    }

    // MARK: CurseForge

    func testCurseForgePackWithoutFilesCopiesTheOverridesFolderNamedInTheManifest() async throws {
        // With an empty file list there is no CurseForge API call, so this runs offline
        let manifest = try JSONSerialization.data(withJSONObject: [
            "minecraft": ["version": "1.20.1", "modLoaders": [["id": "forge-47.2.0", "primary": true]]],
            "name": "CF Pack",
            "files": [],
            "overrides": "custom-overrides"
        ] as [String: Any])
        let pack = try makeArchive(named: "cf.zip", files: [
            "manifest.json": manifest,
            "custom-overrides/config/cf.cfg": Data("cf config".utf8),
            "custom-overrides/mods/bundled.jar": Data("bundled".utf8),
            "overrides/ignored.txt": Data("not the named folder".utf8)
        ])

        let game = try makeTemporaryDirectory()
        let result = try await ModpackInstaller.installCurseForgeModpack(at: pack, to: game)

        XCTAssertEqual(result.files, ["mods/bundled.jar"], "override files in content folders belong to the pack, config does not")
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("config/cf.cfg"), encoding: .utf8), "cf config")
        XCTAssertEqual(try String(contentsOf: game.appendingPathComponent("mods/bundled.jar"), encoding: .utf8), "bundled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("ignored.txt").path))
    }

    func testCurseForgePackWithoutManifestFailsWithA404() async throws {
        let pack = try makeArchive(named: "cf.zip", files: ["overrides/readme.txt": Data("x".utf8)])
        let game = try makeTemporaryDirectory()
        do {
            try await ModpackInstaller.installCurseForgeModpack(at: pack, to: game)
            XCTFail("expected an error")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "ModpackInstaller")
            XCTAssertEqual(error.code, 404)
        }
    }

    // MARK: sanitizeModsFolder

    func testSanitizeModsFolderSortsZipsByContentAndLeavesRealModsAlone() async throws {
        let game = try makeTemporaryDirectory()
        let mods = game.appendingPathComponent("mods")
        try FileManager.default.createDirectory(at: mods, withIntermediateDirectories: true)

        func place(_ name: String, files: [String: Data]) throws {
            let archive = try makeArchive(named: name, files: files)
            try FileManager.default.copyItem(at: archive, to: mods.appendingPathComponent(name))
        }
        let marker = Data("x".utf8)
        try place("shaders.zip", files: ["shaders/a.fsh": marker])
        try place("textures.zip", files: ["pack.mcmeta": marker, "assets/minecraft/a.png": marker])
        try place("datapack.zip", files: ["pack.mcmeta": marker, "data/minecraft/a.json": marker])
        try place("fabric-as-zip.zip", files: ["fabric.mod.json": marker, "assets/mod/a.png": marker])
        try place("disabled-textures.zip.disabled", files: ["pack.mcmeta": marker, "assets/minecraft/a.png": marker])
        try write("plain jar", to: mods.appendingPathComponent("plain.jar"))

        await ModpackInstaller.sanitizeModsFolder(minecraftDirectory: game)

        func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: game.appendingPathComponent(path).path) }
        XCTAssertTrue(exists("shaderpacks/shaders.zip"))
        XCTAssertTrue(exists("resourcepacks/textures.zip"))
        XCTAssertTrue(exists("datapacks/datapack.zip"))
        XCTAssertTrue(exists("resourcepacks/disabled-textures.zip.disabled"))
        XCTAssertTrue(exists("mods/fabric-as-zip.zip"))
        XCTAssertTrue(exists("mods/plain.jar"))
        XCTAssertFalse(exists("mods/shaders.zip"))
        XCTAssertFalse(exists("mods/textures.zip"))
        XCTAssertFalse(exists("mods/datapack.zip"))
    }

    func testSanitizeModsFolderIgnoresAMissingModsFolder() async throws {
        let game = try makeTemporaryDirectory()
        await ModpackInstaller.sanitizeModsFolder(minecraftDirectory: game)
        XCTAssertFalse(FileManager.default.fileExists(atPath: game.appendingPathComponent("mods").path))
    }

    // MARK: Modrinth

    @MainActor
    func testDownloadModVerifiesTheFileKeepsAVerifiedOneAndLeavesNothingBehind() async throws {
        let server = try LoopbackHTTPServer()
        self.server = server
        let bytes = Data("sodium bytes".utf8)
        server.add("/files/sodium.jar", .data(bytes))
        server.add("/files/evil.jar", .data(Data("evil".utf8)))
        server.add("/files/missing.jar", .notFound)
        let hash = try sha1(of: bytes)

        func file(_ path: String, name: String, sha1: String?) -> ModrinthFile {
            ModrinthFile(hashes: ModrinthHashes(sha1: sha1, sha512: nil), url: server.url("/files/\(path)").absoluteString,
                         filename: name, primary: true, size: 0)
        }
        let directory = try makeTemporaryDirectory().appendingPathComponent("mods")
        let service = ModrinthService()

        let written = try await service.downloadMod(file: file("sodium.jar", name: "sodium.jar", sha1: hash), to: directory)
        XCTAssertEqual(written, directory.appendingPathComponent("sodium.jar"))
        XCTAssertEqual(try Data(contentsOf: written), bytes)

        // The file on disk already has the right hash, so the server must not be asked
        let before = server.requests.count
        _ = try await service.downloadMod(file: file("missing.jar", name: "sodium.jar", sha1: hash), to: directory)
        XCTAssertEqual(server.requests.count, before)

        try write("changed", to: written)
        _ = try await service.downloadMod(file: file("sodium.jar", name: "sodium.jar", sha1: hash), to: directory)
        XCTAssertEqual(try Data(contentsOf: written), bytes)

        do {
            _ = try await service.downloadMod(file: file("missing.jar", name: "missing.jar", sha1: nil), to: directory)
            XCTFail("expected a download error")
        } catch {
            XCTAssertEqual(error as? ModInstallError, .badStatus(404))
        }
        do {
            _ = try await service.downloadMod(file: file("evil.jar", name: "evil.jar", sha1: hash), to: directory)
            XCTFail("expected a hash mismatch")
        } catch {
            XCTAssertEqual(error as? ModInstallError, .hashMismatch("evil.jar"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["sodium.jar"], "no partial files")
    }

    func testModrinthVersionDecodesTheApiShape() throws {
        let json = """
        {"id":"v1","project_id":"p1","name":"Sodium 0.5","version_number":"0.5.0","game_versions":["1.20.1"],
         "loaders":["fabric"],"date_published":"2024-01-01T00:00:00Z",
         "files":[{"hashes":{"sha1":"aa","sha512":"bb"},"url":"https://cdn.modrinth.com/a.jar","filename":"a.jar","primary":true,"size":3}],
         "dependencies":[{"version_id":null,"project_id":"P7dR8mSH","dependency_type":"required"}]}
        """
        let version = try JSONDecoder().decode(ModrinthVersion.self, from: Data(json.utf8))
        XCTAssertEqual(version.projectId, "p1")
        XCTAssertEqual(version.files.first?.hashes.sha1, "aa")
        XCTAssertEqual(version.dependencies?.first?.projectId, "P7dR8mSH")
        XCTAssertEqual(version.dependencies?.first?.dependencyType, "required")
    }
}
