import XCTest
@testable import OnyxCore

final class HorizonServiceTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxHorizonTests_\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: directory)
        }
        try super.tearDownWithError()
    }

    // Horizon refuses a session file other users can read
    func testSessionFileHasHorizonsFieldsAndOwnerOnlyPermissions() throws {
        let sessions = directory.appendingPathComponent("game/sessions")
        let file = try HorizonService.writeSessionFile(
            name: "Steve", uuid: "069a79f4-44e9-4726-a5be-fca90e38aaf5", accessToken: "token-123",
            xuid: "2535400000000000", in: sessions
        )

        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: String])
        XCTAssertEqual(fields, [
            "name": "Steve",
            "uuid": "069a79f4-44e9-4726-a5be-fca90e38aaf5",
            "access_token": "token-123",
            "user_type": "msa",
            "xuid": "2535400000000000",
        ])

        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int)
        XCTAssertEqual(fileMode & 0o777, 0o600)
        let folderMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: sessions.path(percentEncoded: false))[.posixPermissions] as? Int)
        XCTAssertEqual(folderMode & 0o777, 0o700)
    }

    func testSessionFileNamesAreUnique() throws {
        let a = try HorizonService.writeSessionFile(name: "Alex", uuid: "u", accessToken: "t", xuid: nil, in: directory)
        let b = try HorizonService.writeSessionFile(name: "Alex", uuid: "u", accessToken: "t", xuid: nil, in: directory)
        XCTAssertNotEqual(a, b)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: a)) as? [String: String])
        XCTAssertNil(fields["xuid"])
    }

    // Prepared resources are reused only within one output version
    func testOutputVersionIsReadFromPreparerSource() {
        let source = """
        //! The preparer.
        pub const OUTPUT_VERSION: u32 = 7;
        fn main() {}
        """
        XCTAssertEqual(HorizonService.outputVersion(inPreparerSource: source), 7)
    }

    func testOutputVersionIgnoresFormattedCopiesOfTheLine() {
        let source = """
                let line = format!("pub const OUTPUT_VERSION: u32 = {OUTPUT_VERSION};");
        """
        XCTAssertNil(HorizonService.outputVersion(inPreparerSource: source))
    }

    func testTheFirstStartGetsOnyxsFullscreenAndLanguage() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        XCTAssertTrue(HorizonService.seedGameSettings(in: directory, fullscreen: true, language: .uk))

        let lines = try String(contentsOf: directory.appendingPathComponent("options.txt"), encoding: .utf8).components(separatedBy: "\n")
        XCTAssertTrue(lines.contains("fullscreen:true"))
        XCTAssertTrue(lines.contains("lang:uk_ua"))
    }

    func testLaterStartsKeepWhatThePlayerSetInTheGame() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = directory.appendingPathComponent("options.txt")
        let playersOwn = "version:5023\nfullscreen:false\nlang:de_de\nguiScale:2\n"
        try playersOwn.write(to: options, atomically: true, encoding: .utf8)

        XCTAssertFalse(HorizonService.seedGameSettings(in: directory, fullscreen: true, language: .uk))

        XCTAssertEqual(try String(contentsOf: options, encoding: .utf8), playersOwn, "the file is not touched")
    }

    func testResearchLockReadsThePinnedVersionJSON() throws {
        let json = Data("""
        {"minecraft": {"version": "26.3", "manifest_sha1": "11f1aefe473eefba0af62e3286c33b692807b2eb",
          "client_sha1": "e877b6a07acd633fb3bb475002175cec036e7b87",
          "server_sha1": "33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c", "java_major": 25}}
        """.utf8)
        let lock = try JSONDecoder().decode(HorizonResearchLock.self, from: json)
        XCTAssertEqual(lock.minecraft.manifestSHA1, "11f1aefe473eefba0af62e3286c33b692807b2eb")
        XCTAssertEqual(lock.minecraft.javaMajor, 25)
    }

    func testResourcesLiveInTheReleasesLocalFolder() {
        let paths = HorizonPaths(baseDirectory: URL(filePath: "/base"))
        XCTAssertEqual(
            paths.resources(tag: "v0.2.94", minecraftVersion: "26.3").path(percentEncoded: false),
            "/base/horizon/releases/v0.2.94/.local/horizon-client/26.3"
        )
        XCTAssertEqual(paths.sessions.path(percentEncoded: false), "/base/horizon/game/sessions")
        XCTAssertEqual(
            paths.pinnedManifest(tag: "v0.2.95", minecraftVersion: "26.3").path(percentEncoded: false),
            "/base/horizon/releases/v0.2.95/.local/minecraft/26.3/manifest.json"
        )
    }

    // MARK: - Linux

    func testTheGameDoesNotInheritTheAppImagesLibraries() {
        let environment = HorizonService.childEnvironment([
            "APPIMAGE": "/home/me/Onyx.AppImage", "APPDIR": "/tmp/.mount_Onyx",
            "LD_LIBRARY_PATH": "/tmp/.mount_Onyx/usr/lib", "GIO_MODULE_DIR": "/tmp/.mount_Onyx/usr/lib/gio",
            "PATH": "/tmp/.mount_Onyx/usr/bin:/usr/bin:/bin", "HOME": "/home/me", "DISPLAY": ":0",
        ])
        XCTAssertNil(environment["LD_LIBRARY_PATH"])
        XCTAssertNil(environment["APPDIR"])
        XCTAssertNil(environment["APPIMAGE"])
        XCTAssertNil(environment["GIO_MODULE_DIR"])
        XCTAssertEqual(environment["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(environment["HOME"], "/home/me")
        XCTAssertEqual(environment["DISPLAY"], ":0")
    }

    func testTheSessionFileIsOwnerOnlyEvenWithAPermissiveUmask() throws {
        let previous = umask(0)
        defer { umask(previous) }
        let file = try HorizonService.writeSessionFile(
            name: "Steve", uuid: "uuid", accessToken: "secret", xuid: nil, in: directory.appendingPathComponent("sessions")
        )
        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int)
        XCTAssertEqual(fileMode & 0o777, 0o600)
    }

    @MainActor
    func testHorizonRunsOnlyOnX86_64Linux() {
        #if os(Linux) && arch(x86_64)
        XCTAssertTrue(HorizonService.isSupported)
        #elseif os(Linux)
        XCTAssertFalse(HorizonService.isSupported)
        #endif
    }
}
