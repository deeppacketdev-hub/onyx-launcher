import XCTest
@testable import OnyxCore

/// Needs no network: a cached installer jar is not downloaded again, and `java` is a shell script that records how it
/// was started.
@MainActor
final class ModLoaderTests: XCTestCase {
    private var appData: AppDataManager!
    private var scratch: URL!
    private var previousDirName: String?
    private var savedEnvironment: [String: String?] = [:]

    override func setUp() async throws {
        // No `super.setUp()`: in swift-corelibs-xctest it is not @MainActor, so calling it from here is an error in
        // Swift 6. It is empty anyway, and so is `tearDown()`
        previousDirName = ProcessInfo.processInfo.environment["ONYX_DIR_NAME"]
        setenv("ONYX_DIR_NAME", "onyx-test-loaders-\(UUID().uuidString.prefix(8))", 1)
        appData = AppDataManager()
        appData.initializeDirectories()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-loaders-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for (key, value) in savedEnvironment {
            if let value { setenv(key, value, 1) } else { unsetenv(key) }
        }
        savedEnvironment = [:]
        // The settings may still be on their way to the disk, let that finish before the folder is removed
        try await Task.sleep(for: .milliseconds(450))
        do {
            try FileManager.default.removeItem(at: scratch)
            try FileManager.default.removeItem(at: appData.baseDirectory)
        } catch {
            XCTFail("cleanup failed: \(error)")
        }
        if let previousDirName { setenv("ONYX_DIR_NAME", previousDirName, 1) } else { unsetenv("ONYX_DIR_NAME") }
    }

    private func setEnvironment(_ key: String, _ value: String) {
        if savedEnvironment[key] == nil { savedEnvironment[key] = ProcessInfo.processInfo.environment[key] }
        setenv(key, value, 1)
    }

    /// `installForge` only checks that a cached jar starts like a zip, so the contents do not matter.
    private func seedInstaller(named name: String) throws {
        let source = scratch.appendingPathComponent("installer-src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appendingPathComponent("install_profile.json"))
        try ZipCompat.zipDirectory(source, to: appData.cacheDirectory.appendingPathComponent(name))
    }

    /// Writes its environment, its arguments and what it read from stdin next to itself.
    private func makeFakeJava(status: Int = 0) throws -> (java: String, envFile: URL, stdinFile: URL, argsFile: URL) {
        let envFile = scratch.appendingPathComponent("env.txt")
        let stdinFile = scratch.appendingPathComponent("stdin.txt")
        let argsFile = scratch.appendingPathComponent("args.txt")
        let java = scratch.appendingPathComponent("java")
        let script = """
        #!/bin/sh
        env > '\(envFile.path)'
        printf '%s\\n' "$@" > '\(argsFile.path)'
        if read -r line; then echo "line:$line" > '\(stdinFile.path)'; else echo eof > '\(stdinFile.path)'; fi
        exit \(status)
        """
        try script.write(to: java, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: java.path)
        return (java.path, envFile, stdinFile, argsFile)
    }

    // MARK: - ForgeInstaller child process

    func testInstallerRunsWithNullStdinAndWithoutTheAppImageEnvironment() async throws {
        try seedInstaller(named: "forge-installer-1.20.1-47.3.0.jar")
        let fake = try makeFakeJava()
        setEnvironment("APPIMAGE", "/tmp/Onyx.AppImage")
        setEnvironment("APPDIR", "/tmp/.mount_Onyx")
        setEnvironment("LD_LIBRARY_PATH", "/tmp/.mount_Onyx/usr/lib")
        setEnvironment("ONYX_TEST_KEEP", "kept")

        let installer = ForgeInstaller(appData: appData)
        try await installer.installForge(mcVersion: "1.20.1", forgeVersion: "47.3.0", javaPath: fake.java, isNeoForge: false)

        let env = try String(contentsOf: fake.envFile, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertFalse(env.contains { $0.hasPrefix("LD_LIBRARY_PATH=") }, "LD_LIBRARY_PATH leaked into the installer")
        XCTAssertFalse(env.contains { $0.hasPrefix("APPDIR=") || $0.hasPrefix("APPIMAGE=") })
        XCTAssertTrue(env.contains("ONYX_TEST_KEEP=kept"), "ordinary variables must survive")
        XCTAssertEqual(try String(contentsOf: fake.stdinFile, encoding: .utf8), "eof\n", "stdin must be /dev/null")

        let args = try String(contentsOf: fake.argsFile, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(args.first, "-jar")
        XCTAssertEqual(args.suffix(2).first, "--installClient")
        XCTAssertEqual(args.last, appData.cacheDirectory.path(percentEncoded: false))
        XCTAssertTrue(installer.status.contains("installed successfully"), installer.status)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: appData.cacheDirectory.appendingPathComponent("forge-installer-1.20.1-47.3.0.jar").path),
            "the installer jar is removed after a successful run")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: appData.cacheDirectory.appendingPathComponent("launcher_profiles.json").path),
            "the installer needs a launcher_profiles.json")
    }

    func testNeoForgeInstallerUsesTheNeoForgeJarNameAndFailsOnANonZeroExit() async throws {
        try seedInstaller(named: "neoforge-installer-21.1.172.jar")
        let fake = try makeFakeJava(status: 3)
        let installer = ForgeInstaller(appData: appData)
        do {
            try await installer.installForge(mcVersion: "1.21.1", forgeVersion: "21.1.172", javaPath: fake.java, isNeoForge: true)
            XCTFail("a failing installer must throw")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "ForgeInstaller")
            XCTAssertEqual(error.code, 3)
            XCTAssertTrue(error.localizedDescription.contains("NeoForge"), error.localizedDescription)
        }
        XCTAssertFalse(installer.isInstalling)
    }
}
