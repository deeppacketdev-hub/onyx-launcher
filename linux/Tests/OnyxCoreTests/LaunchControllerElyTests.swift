import XCTest
#if canImport(FoundationXML)
import FoundationXML
#endif
@testable import OnyxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@MainActor
final class LaunchControllerElyTests: XCTestCase {

    private var tempDir: URL?
    private var previousKeyring: String?
    private var appDataManager: AppDataManager?
    private var instanceStore: InstanceStore?
    private var injectorManager: AuthlibInjectorManager?
    private var launchController: LaunchController?

    override func setUp() async throws {
        // No super.setUp() or super.tearDown(): in swift-corelibs-xctest they are not @MainActor, so calling them from
        // this class is a Swift 6 error. They are empty anyway
        let createdDir = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxLaunchElyTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: createdDir, withIntermediateDirectories: true)
        self.tempDir = createdDir
        setenv("ONYX_DIR_NAME", createdDir.lastPathComponent, 1)
        // Tests must not touch the developer's real keyring
        previousKeyring = ProcessInfo.processInfo.environment["ONYX_KEYRING"]
        setenv("ONYX_KEYRING", "file", 1)

        let appData = AppDataManager()
        appData.initializeDirectories()
        self.appDataManager = appData

        let store = InstanceStore()
        self.instanceStore = store

        let injector = AuthlibInjectorManager(appData: appData)
        self.injectorManager = injector

        let controller = LaunchController(appData: appData, instanceStore: store, authlibInjectorManager: injector)
        self.launchController = controller
    }

    override func tearDown() async throws {
        // ONYX_DIR_NAME is a folder in the real data directory of the user, not in the temp directory
        if let appDataDirectory = appDataManager?.baseDirectory {
            do {
                try FileManager.default.removeItem(at: appDataDirectory)
            } catch CocoaError.fileNoSuchFile {
                // nothing was created
            } catch {
                XCTFail("could not remove \(appDataDirectory.path): \(error)")
            }
        }
        unsetenv("ONYX_DIR_NAME")
        if let previousKeyring { setenv("ONYX_KEYRING", previousKeyring, 1) } else { unsetenv("ONYX_KEYRING") }
        if let dir = tempDir, FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                // a leftover temp directory does no harm
            }
        }
        launchController = nil
        injectorManager = nil
        instanceStore = nil
        appDataManager = nil
        tempDir = nil
    }

    private func createDummyInstalledJar() throws {
        guard let injectorManager else { return }
        var dummyData = Data([0x50, 0x4B, 0x03, 0x04])
        dummyData.append(Data(repeating: 0x00, count: 60_000))
        try dummyData.write(to: injectorManager.injectorPath, options: .atomic)
    }

    private func makeTestVersionDetail(isLegacy: Bool = false) throws -> VersionDetail {
        let json: String
        if isLegacy {
            json = """
            {
                "id": "1.12.2",
                "type": "release",
                "mainClass": "net.minecraft.client.main.Main",
                "minecraftArguments": "--username ${auth_player_name} --version ${version_name} --gameDir ${game_directory} --assetsDir ${assets_root} --assetIndex ${assets_index_name} --uuid ${auth_uuid} --accessToken ${auth_access_token} --userProperties ${user_properties} --userType ${user_type}",
                "libraries": []
            }
            """
        } else {
            json = """
            {
                "id": "1.20.1",
                "type": "release",
                "mainClass": "net.minecraft.client.main.Main",
                "libraries": []
            }
            """
        }
        return try JSONDecoder().decode(VersionDetail.self, from: Data(json.utf8))
    }

    // MARK: - Ely.by

    func testElyAccountBuildArgumentsInjectsAuthlibAgent() throws {
        guard let launchController, let injectorManager, let appDataManager else {
            XCTFail("Services should be initialized")
            return
        }

        try createDummyInstalledJar()
        XCTAssertTrue(injectorManager.isInstalled, "authlib-injector should be marked as installed")

        let instance = Instance(name: "ElyTestInstance", minecraftVersion: "1.20.1")
        let detail = try makeTestVersionDetail(isLegacy: false)
        let gameDir = appDataManager.instancesDirectory.appendingPathComponent("test-game-dir")
        let nativesDir = appDataManager.instancesDirectory.appendingPathComponent("test-natives-dir")

        let args = launchController.buildArguments(
            instance: instance,
            versionDetail: detail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: "test_classpath.jar",
            mainClass: detail.mainClass,
            fabricJvmArgs: [],
            nickname: "ElyHero",
            uuid: "11111111-2222-3333-4444-555555555555",
            accessToken: "ely_valid_token_xyz",
            userType: "mojang",
            accountType: .ely
        )

        let expectedAgent = "-javaagent:\(injectorManager.injectorPath.path(percentEncoded: false))=https://authserver.ely.by/api/authlib-injector"
        XCTAssertTrue(args.contains(expectedAgent), "Arguments must include Ely.by -javaagent")

        guard let agentIndex = args.firstIndex(of: expectedAgent),
              let cpIndex = args.firstIndex(of: "-cp") else {
            XCTFail("Both -javaagent and -cp must be present")
            return
        }
        XCTAssertLessThan(agentIndex, cpIndex, "-javaagent must come before -cp")

        if let userTypeIndex = args.firstIndex(of: "--userType"), userTypeIndex + 1 < args.count {
            XCTAssertEqual(args[userTypeIndex + 1], "mojang", "Ely.by accounts must use --userType mojang")
        } else {
            XCTFail("Missing --userType argument")
        }

        if let uuidIndex = args.firstIndex(of: "--uuid"), uuidIndex + 1 < args.count {
            XCTAssertEqual(args[uuidIndex + 1], "11111111-2222-3333-4444-555555555555")
        } else {
            XCTFail("Missing --uuid argument")
        }

        if let tokenIndex = args.firstIndex(of: "--accessToken"), tokenIndex + 1 < args.count {
            XCTAssertEqual(args[tokenIndex + 1], "ely_valid_token_xyz")
        } else {
            XCTFail("Missing --accessToken argument")
        }
    }

    func testElyAccountWithoutInstalledJarDoesNotInjectAgent() throws {
        guard let launchController, let injectorManager, let appDataManager else {
            XCTFail("Services should be initialized")
            return
        }

        XCTAssertFalse(injectorManager.isInstalled, "JAR is not yet created, should not be installed")

        let instance = Instance(name: "ElyTestInstance", minecraftVersion: "1.20.1")
        let detail = try makeTestVersionDetail(isLegacy: false)
        let gameDir = appDataManager.instancesDirectory.appendingPathComponent("test-game-dir")
        let nativesDir = appDataManager.instancesDirectory.appendingPathComponent("test-natives-dir")

        let args = launchController.buildArguments(
            instance: instance,
            versionDetail: detail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: "test_classpath.jar",
            mainClass: detail.mainClass,
            fabricJvmArgs: [],
            nickname: "ElyHero",
            uuid: "11111111-2222-3333-4444-555555555555",
            accessToken: "ely_valid_token_xyz",
            userType: "mojang",
            accountType: .ely
        )

        let containsJavaAgent = args.contains(where: { $0.hasPrefix("-javaagent:") })
        XCTAssertFalse(containsJavaAgent, "If JAR is missing, -javaagent should not be injected")
    }

    // MARK: - Microsoft and offline

    func testMicrosoftAccountDoesNotInjectJavaAgent() throws {
        guard let launchController, let appDataManager else {
            XCTFail("Services should be initialized")
            return
        }

        try createDummyInstalledJar()

        let instance = Instance(name: "MSInstance", minecraftVersion: "1.20.1")
        let detail = try makeTestVersionDetail(isLegacy: false)
        let gameDir = appDataManager.instancesDirectory.appendingPathComponent("test-game-dir")
        let nativesDir = appDataManager.instancesDirectory.appendingPathComponent("test-natives-dir")

        let args = launchController.buildArguments(
            instance: instance,
            versionDetail: detail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: "test_classpath.jar",
            mainClass: detail.mainClass,
            fabricJvmArgs: [],
            nickname: "MojangPlayer",
            uuid: "ms-uuid-1234",
            accessToken: "ms-token-abcd",
            userType: "msa",
            accountType: .microsoft
        )

        let containsJavaAgent = args.contains(where: { $0.hasPrefix("-javaagent:") })
        XCTAssertFalse(containsJavaAgent, "no -javaagent for Microsoft accounts")

        if let userTypeIndex = args.firstIndex(of: "--userType"), userTypeIndex + 1 < args.count {
            XCTAssertEqual(args[userTypeIndex + 1], "msa")
        } else {
            XCTFail("Missing --userType argument")
        }
    }

    func testOfflineAccountDoesNotInjectJavaAgent() throws {
        guard let launchController, let appDataManager else {
            XCTFail("Services should be initialized")
            return
        }

        try createDummyInstalledJar()

        let instance = Instance(name: "OfflineInstance", minecraftVersion: "1.20.1")
        let detail = try makeTestVersionDetail(isLegacy: false)
        let gameDir = appDataManager.instancesDirectory.appendingPathComponent("test-game-dir")
        let nativesDir = appDataManager.instancesDirectory.appendingPathComponent("test-natives-dir")

        let args = launchController.buildArguments(
            instance: instance,
            versionDetail: detail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: "test_classpath.jar",
            mainClass: detail.mainClass,
            fabricJvmArgs: [],
            nickname: "OfflinePlayer",
            uuid: "offline-uuid-5678",
            accessToken: "0",
            userType: "legacy",
            accountType: .offline
        )

        let containsJavaAgent = args.contains(where: { $0.hasPrefix("-javaagent:") })
        XCTAssertFalse(containsJavaAgent, "no -javaagent for offline accounts")

        if let userTypeIndex = args.firstIndex(of: "--userType"), userTypeIndex + 1 < args.count {
            XCTAssertEqual(args[userTypeIndex + 1], "legacy")
        } else {
            XCTFail("Missing --userType argument")
        }

        if let tokenIndex = args.firstIndex(of: "--accessToken"), tokenIndex + 1 < args.count {
            XCTAssertEqual(args[tokenIndex + 1], "0")
        } else {
            XCTFail("Missing --accessToken argument")
        }
    }

    // MARK: - Legacy versions

    func testLegacyArgumentsWithElyAccount() throws {
        guard let launchController, let injectorManager, let appDataManager else {
            XCTFail("Services should be initialized")
            return
        }

        try createDummyInstalledJar()

        let instance = Instance(name: "LegacyInstance", minecraftVersion: "1.12.2")
        let detail = try makeTestVersionDetail(isLegacy: true)
        let gameDir = appDataManager.instancesDirectory.appendingPathComponent("test-game-dir")
        let nativesDir = appDataManager.instancesDirectory.appendingPathComponent("test-natives-dir")

        let args = launchController.buildArguments(
            instance: instance,
            versionDetail: detail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: "test_classpath.jar",
            mainClass: detail.mainClass,
            fabricJvmArgs: [],
            forgeGameArgs: detail.minecraftArguments?.components(separatedBy: " ").filter { !$0.isEmpty } ?? [],
            isLegacyArgs: true,
            nickname: "LegacyEly",
            uuid: "legacy-uuid-1234",
            accessToken: "legacy-token-5678",
            userType: "mojang",
            accountType: .ely
        )

        let expectedAgent = "-javaagent:\(injectorManager.injectorPath.path(percentEncoded: false))=https://authserver.ely.by/api/authlib-injector"
        XCTAssertTrue(args.contains(expectedAgent), "Legacy instances must also include Ely.by -javaagent")

        let combined = args.joined(separator: " ")
        XCTAssertTrue(combined.contains("--userType mojang"), "Legacy args must contain --userType mojang")
        XCTAssertTrue(combined.contains("--uuid legacy-uuid-1234"), "Legacy args must contain --uuid")
        XCTAssertTrue(combined.contains("--accessToken legacy-token-5678"), "Legacy args must contain --accessToken")
    }

    // MARK: - Log4Shell

    private func versionDetail(log4j: String?) throws -> VersionDetail {
        let libraries = log4j.map { #"{"name": "org.apache.logging.log4j:log4j-core:\#($0)"}"# } ?? ""
        let json = """
        {"id": "test", "type": "release", "mainClass": "net.minecraft.client.main.Main", "libraries": [
            {"name": "org.apache.logging.log4j:log4j-api:9.9"}\(libraries.isEmpty ? "" : ", " + libraries)
        ]}
        """
        return try JSONDecoder().decode(VersionDetail.self, from: Data(json.utf8))
    }

    /// 1.7 - 1.11.2 ship 2.0-beta9 (two snapshots have 2.0-rc2), 1.12 - 1.16.5 ship 2.8.1, 1.17 has 2.14.1.
    func testOldLog4jGetsALoggingConfig() throws {
        let controller = try XCTUnwrap(launchController)
        let folder = try XCTUnwrap(tempDir)
        let expected: [(log4j: String?, fileName: String?)] = [
            ("2.0-beta9", "log4j2-onyx-filter.xml"), ("2.0-rc2", "log4j2-onyx-filter.xml"),
            ("2.8.1", "log4j2-onyx-nolookups.xml"), ("2.14.1", nil), ("2.24.1", nil), (nil, nil)
        ]
        for (log4j, fileName) in expected {
            let args = controller.buildArguments(
                instance: Instance(name: "Log4j", minecraftVersion: "1.8.9"),
                versionDetail: try versionDetail(log4j: log4j),
                gameDir: folder,
                nativesDir: folder,
                classpath: "test_classpath.jar",
                mainClass: "net.minecraft.client.main.Main",
                fabricJvmArgs: [],
                nickname: "Player",
                uuid: "uuid"
            )
            let path = args.first { $0.hasPrefix("-Dlog4j.configurationFile=") }?.dropFirst("-Dlog4j.configurationFile=".count)
            XCTAssertEqual(path.map { URL(filePath: String($0)).lastPathComponent }, fileName, log4j ?? "no log4j")
            if let path {
                XCTAssertNoThrow(try XMLDocument(contentsOf: URL(filePath: String(path))), log4j ?? "")
            }
        }
    }

    func testEveryPatternTurnsLookupsOff() throws {
        let config = try XCTUnwrap(LaunchController.log4jMitigationConfig(log4jVersion: "2.8.1"))
        let patterns = try XMLDocument(xmlString: config.xml).nodes(forXPath: "//PatternLayout/@pattern").compactMap(\.stringValue)
        XCTAssertEqual(patterns.count, 2)
        for pattern in patterns {
            XCTAssertTrue(pattern.contains("%msg{nolookups}"), pattern)
        }
    }

    /// Log4j 2.0 ignores `%msg{nolookups}`, so only a filter stops lookups there. The token line is dropped everywhere.
    func testFiltersDropLookupsAndTheToken() throws {
        func isDropped(_ line: String, log4j: String) throws -> Bool {
            let config = try XCTUnwrap(LaunchController.log4jMitigationConfig(log4jVersion: log4j))
            let filters = try XMLDocument(xmlString: config.xml).nodes(forXPath: "//Root/filters/RegexFilter[@onMatch='DENY']/@regex")
            return try filters.compactMap(\.stringValue).contains { filter in
                // Log4j wants the regex to match the whole line
                let regex = try NSRegularExpression(pattern: #"\A(?:"# + filter + #")\z"#)
                return regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
            }
        }
        for line in ["${jndi:x}", "<Bob> hi ${${lower:j}ndi:x} bye", "one\n${jndi:x}\ntwo", "a ${java:version}"] {
            XCTAssertTrue(try isDropped(line, log4j: "2.0-beta9"), line)
            XCTAssertFalse(try isDropped(line, log4j: "2.8.1"), line)
        }
        for log4j in ["2.0-beta9", "2.8.1"] {
            XCTAssertTrue(try isDropped("(Session ID is token:secret-token-1234:uuid)", log4j: log4j), log4j)
            for line in ["<Bob> 5$ for {this}", "Loaded 1234 recipes", "$ {jndi:x}", "", "Setting user: Bob", "<Bob> my Session ID is 5"] {
                XCTAssertFalse(try isDropped(line, log4j: log4j), line)
            }
        }
    }

    // MARK: - Tokens in the console

    func testTokenIsMaskedWithAndWithoutAFlag() throws {
        let controller = try XCTUnwrap(launchController)
        let folder = try XCTUnwrap(tempDir)
        let gameArgsOf152 = "${auth_player_name} ${auth_session} --gameDir ${game_directory}"
        let gameArgsOf164 = "--username ${auth_player_name} --session ${auth_session}"
        for gameArgs in [gameArgsOf152, gameArgsOf164] {
            let args = controller.buildArguments(
                instance: Instance(name: "Old", minecraftVersion: "1.5.2"),
                versionDetail: try versionDetail(log4j: nil),
                gameDir: folder,
                nativesDir: folder,
                classpath: "test_classpath.jar",
                mainClass: "net.minecraft.launchwrapper.Launch",
                fabricJvmArgs: [],
                forgeGameArgs: gameArgs.components(separatedBy: " "),
                isLegacyArgs: true,
                nickname: "Player",
                uuid: "uuid",
                accessToken: "secret-token-1234"
            )
            XCTAssertTrue(args.contains("secret-token-1234"), "the game itself still needs the token")
            let shown = LaunchController.maskedArguments(args, secrets: ["secret-token-1234"])
            XCTAssertEqual(shown, args.map { $0 == "secret-token-1234" ? "********" : $0 })
        }
        XCTAssertEqual(
            LaunchController.maskedArguments(["--accessToken", "0", "token:secret-token-1234:uuid", "--width", "800"], secrets: ["secret-token-1234"]),
            ["--accessToken", "********", "token:********:uuid", "--width", "800"]
        )
        XCTAssertEqual(LaunchController.maskedArguments(["--session", "0", "-Xmx2000M"], secrets: []), ["--session", "********", "-Xmx2000M"])
    }
}
