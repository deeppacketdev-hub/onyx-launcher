import XCTest
import ZIPFoundation
@testable import OnyxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What is different on Linux: no `-XstartOnFirstThread`, only `.so` natives, and OS rules that ask for Linux.
@MainActor
final class LaunchControllerLinuxTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures/versions", isDirectory: true)

    private var appData: AppDataManager!
    private var controller: LaunchController!
    private var previousDirName: String?
    private var previousKeyring: String?

    override func setUp() async throws {
        // No super.setUp() or super.tearDown(): in swift-corelibs-xctest they are not @MainActor, so calling them from
        // this class is a Swift 6 error. They are empty anyway
        previousDirName = ProcessInfo.processInfo.environment["ONYX_DIR_NAME"]
        previousKeyring = ProcessInfo.processInfo.environment["ONYX_KEYRING"]
        setenv("ONYX_DIR_NAME", "onyx-test-launch-\(UUID().uuidString.prefix(8))", 1)
        // Tests must not touch the developer's real keyring
        setenv("ONYX_KEYRING", "file", 1)
        appData = AppDataManager()
        appData.initializeDirectories()
        controller = LaunchController(appData: appData, instanceStore: InstanceStore())
    }

    override func tearDown() async throws {
        do {
            try FileManager.default.removeItem(at: appData.baseDirectory)
        } catch CocoaError.fileNoSuchFile {
            // nothing was created
        } catch {
            XCTFail("could not remove \(appData.baseDirectory.path): \(error)")
        }
        controller = nil
        appData = nil
        if let previousDirName { setenv("ONYX_DIR_NAME", previousDirName, 1) } else { unsetenv("ONYX_DIR_NAME") }
        if let previousKeyring { setenv("ONYX_KEYRING", previousKeyring, 1) } else { unsetenv("ONYX_KEYRING") }
    }

    private func detail(_ version: String) throws -> VersionDetail {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent("\(version).json"))
        return try JSONDecoder().decode(VersionDetail.self, from: data)
    }

    private func arguments(_ version: String, libraries: Bool = false) throws -> [String] {
        let instance = Instance(name: "Snapshot", minecraftVersion: version)
        var versionDetail = try detail(version)
        if !libraries {
            versionDetail = try JSONDecoder().decode(
                VersionDetail.self,
                from: Data("""
                {"id": "\(version)", "type": "release", "mainClass": "net.minecraft.client.main.Main", "libraries": []}
                """.utf8)
            )
        }
        return controller.buildArguments(
            instance: instance,
            versionDetail: versionDetail,
            gameDir: URL(fileURLWithPath: "/game"),
            nativesDir: URL(fileURLWithPath: "/game/natives"),
            classpath: "cp.jar",
            mainClass: versionDetail.mainClass,
            fabricJvmArgs: [],
            nickname: "Steve",
            uuid: "00000000-0000-0000-0000-000000000000"
        )
    }

    // MARK: - JVM arguments

    func testNoStartOnFirstThreadForAnyVersion() throws {
        // Only macOS needs the flag, and only for LWJGL 3 (1.13+)
        for version in ["1.8.9", "1.12.2", "1.16.5", "1.18.2", "1.20.1", "1.21.4", "26.3"] {
            let args = try arguments(version)
            XCTAssertFalse(args.contains("-XstartOnFirstThread"), "\(version): \(args)")
        }
    }

    func testArgumentSnapshotForAModernVersion() throws {
        let instance = Instance(name: "Snapshot", minecraftVersion: "1.20.1")
        let args = try arguments("1.20.1")
        XCTAssertEqual(Array(args.prefix(8)), [
            "-Xms\(max(instance.ramMB / 4, 512))M",
            "-Xmx\(instance.ramMB)M",
            "-XX:+UseG1GC",
            "-XX:+UnlockExperimentalVMOptions",
            "-XX:G1NewSizePercent=20",
            "-XX:G1ReservePercent=20",
            "-XX:MaxGCPauseMillis=50",
            "-XX:G1HeapRegionSize=16m",
        ])
        XCTAssertEqual(args[8], "-Dlog4j2.formatMsgNoLookups=true")
        XCTAssertEqual(args[9], "-Djava.library.path=/game/natives")
        XCTAssertEqual(args[10], "-Dminecraft.launcher.brand=Onyx")
        XCTAssertEqual(args[11], "-Dminecraft.launcher.version=1.0")
        let cp = try XCTUnwrap(args.firstIndex(of: "-cp"))
        XCTAssertEqual(Array(args[cp...].prefix(3)), ["-cp", "cp.jar", "net.minecraft.client.main.Main"])
    }

    // MARK: - OS rules

    private func rules(_ json: String) throws -> [Rule] {
        try JSONDecoder().decode([Rule].self, from: Data(json.utf8))
    }

    func testRulesAreEvaluatedForLinux() throws {
        XCTAssertTrue(controller.shouldIncludeArgument(rules: nil))
        XCTAssertTrue(controller.shouldIncludeArgument(rules: []))
        XCTAssertTrue(controller.shouldIncludeArgument(rules: try rules(#"[{"action": "allow", "os": {"name": "linux"}}]"#)))
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(#"[{"action": "allow", "os": {"name": "osx"}}]"#)))
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(#"[{"action": "allow", "os": {"name": "macos"}}]"#)))
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(#"[{"action": "allow", "os": {"name": "windows"}}]"#)))
        // This is how Mojang writes "everywhere but Linux"
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules("""
        [{"action": "allow"}, {"action": "disallow", "os": {"name": "linux"}}]
        """)))
        XCTAssertTrue(controller.shouldIncludeArgument(rules: try rules("""
        [{"action": "allow"}, {"action": "disallow", "os": {"name": "osx"}}]
        """)))
    }

    func testArchitectureRulesUseTheHostArchitecture() throws {
        let host = PlatformInfo.arch
        let other = host == "aarch64" ? "x86_64" : "aarch64"
        XCTAssertTrue(controller.shouldIncludeArgument(rules: try rules(
            #"[{"action": "allow", "os": {"name": "linux", "arch": "\#(host)"}}]"#)))
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(
            #"[{"action": "allow", "os": {"name": "linux", "arch": "\#(other)"}}]"#)))
        // Mojang also writes the 32 bit name, and the Mac name of aarch64
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(
            #"[{"action": "allow", "os": {"arch": "x86"}}]"#)))
        XCTAssertEqual(
            controller.shouldIncludeArgument(rules: try rules(#"[{"action": "allow", "os": {"arch": "arm64"}}]"#)),
            host == "aarch64")
    }

    func testOSVersionRuleMatchesTheKernelRelease() throws {
        // `os.version` is a regex for the kernel release
        XCTAssertTrue(controller.shouldIncludeArgument(rules: try rules(
            #"[{"action": "allow", "os": {"name": "linux", "version": "^[0-9]+\\."}}]"#)))
        XCTAssertFalse(controller.shouldIncludeArgument(rules: try rules(
            #"[{"action": "allow", "os": {"name": "linux", "version": "^10\\.[0-9]+$"}}]"#)))
    }

    // MARK: - Natives

    private func makeJar(at url: URL, entries: [String: Data]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .deflate
            ) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
    }

    private func nativesDetail() throws -> VersionDetail {
        func library(_ classifier: String) -> String {
            let path = "org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3-\(classifier).jar"
            return """
            {"name": "org.lwjgl:lwjgl:3.3.3:\(classifier)",
             "downloads": {"artifact": {"path": "\(path)", "sha1": "\(String(repeating: "a", count: 40))", "size": 1, "url": "https://example.invalid/\(path)"}}}
            """
        }
        return try JSONDecoder().decode(VersionDetail.self, from: Data("""
        {"id": "1.21.4", "type": "release", "mainClass": "net.minecraft.client.main.Main",
         "libraries": [\(library("natives-linux")), \(library("natives-linux-arm64"))]}
        """.utf8))
    }

    func testNativesDirectoryHoldsOnlySharedObjects() async throws {
        // The version JSON lists a natives jar for each architecture, only the host's may be used
        let versionDetail = try nativesDetail()
        let natives = InstanceBuilder(appData: appData).nativeLibraries(for: versionDetail)
        XCTAssertEqual(natives.count, 1)
        XCTAssertTrue(try XCTUnwrap(natives.first).path.hasSuffix("\(PlatformInfo.lwjglNativesClassifier).jar"))

        for (index, artifact) in natives.enumerated() {
            let jar = appData.librariesDirectory.appendingPathComponent(artifact.path)
            try makeJar(at: jar, entries: [
                "linux/x64/org/lwjgl/liblwjgl\(index).so": Data("elf".utf8),
                "libother\(index).dylib": Data("macho".utf8),
                "libold\(index).jnilib": Data("macho".utf8),
                "lwjgl\(index).dll": Data("pe".utf8),
                "META-INF/MANIFEST.MF": Data("Manifest-Version: 1.0".utf8),
                "META-INF/LICENSE": Data("license".utf8),
            ])
        }

        let nativesDir = appData.baseDirectory.appendingPathComponent("natives-test")
        // A leftover of an earlier launch, it has to go
        try FileManager.default.createDirectory(at: nativesDir, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: nativesDir.appendingPathComponent("stale.so"))

        try await controller.extractNatives(for: versionDetail, to: nativesDir)

        // The stamp only lets the next launch skip the extraction
        let names = try FileManager.default.contentsOfDirectory(atPath: nativesDir.path)
            .filter { $0 != LaunchController.nativesStampName }.sorted()
        XCTAssertEqual(names, natives.indices.map { "liblwjgl\($0).so" }.sorted())
        for name in names {
            XCTAssertEqual(URL(fileURLWithPath: name).pathExtension, "so")
        }
    }

    func testMissingNativeJarIsSkipped() async throws {
        let versionDetail = try nativesDetail()
        let nativesDir = appData.baseDirectory.appendingPathComponent("natives-test")
        try await controller.extractNatives(for: versionDetail, to: nativesDir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: nativesDir.path), [LaunchController.nativesStampName])
    }
}
