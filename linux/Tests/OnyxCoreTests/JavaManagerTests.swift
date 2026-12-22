import XCTest
@testable import OnyxCore

final class JavaManagerTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-java-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func remove(_ dir: URL) {
        do {
            try FileManager.default.removeItem(at: dir)
        } catch {
            XCTFail("cannot clean up \(dir.path): \(error)")
        }
    }

    private func installFakeJDK(_ name: String, in dir: URL, layout: String = "bin") throws {
        let bin = dir.appendingPathComponent("\(name)/\(layout)")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data().write(to: bin.appendingPathComponent("java"))
        // Without this marker JavaManager takes it for an incomplete JDK
        try Data().write(to: dir.appendingPathComponent("\(name)/.onyx-complete"))
    }

    func testDownloadURLsAskAdoptiumForLinux() {
        XCTAssertEqual(
            JavaManager.adoptiumDownloadURLString(majorVersion: 21, arch: "aarch64"),
            "https://api.adoptium.net/v3/binary/latest/21/ga/linux/aarch64/jdk/hotspot/normal/eclipse")
        XCTAssertEqual(
            JavaManager.adoptiumDownloadURLString(majorVersion: 8, arch: "x64"),
            "https://api.adoptium.net/v3/binary/latest/8/ga/linux/x64/jdk/hotspot/normal/eclipse")
    }

    func testOnlyTheHostArchitectureIsTried() {
        XCTAssertEqual(JavaManager.architecturesToTry(hostArch: "aarch64"), ["aarch64"])
        XCTAssertEqual(JavaManager.architecturesToTry(hostArch: "x64"), ["x64"])
    }

    func testJDKDownloadTimeoutOutlivesTheSessionDefaults() {
        // On Linux this limits the whole download, and a JDK is about 200 MB
        XCTAssertGreaterThanOrEqual(JavaManager.downloadTimeout, 30 * 60)
    }

    func testArchLabelsAreTheKernelNames() {
        XCTAssertEqual(JavaManager.archLabel("aarch64"), "aarch64")
        XCTAssertEqual(JavaManager.archLabel("x64"), "x86_64")
    }

    @MainActor
    func testAnInstalledJDKIsFoundThroughBinJavaOnly() throws {
        let dir = try makeDirectory()
        defer { remove(dir) }
        let name = "temurin-21-\(PlatformInfo.adoptiumArch)"
        let manager = JavaManager(javaDirectory: dir)
        XCTAssertFalse(manager.isJavaAvailable(majorVersion: 21))

        // The layout of a JDK for macOS
        try installFakeJDK(name, in: dir, layout: "Contents/Home/bin")
        XCTAssertFalse(manager.isJavaAvailable(majorVersion: 21))

        try installFakeJDK(name, in: dir)
        XCTAssertTrue(manager.isJavaAvailable(majorVersion: 21))
        // `preferX64` changes nothing on Linux
        XCTAssertTrue(manager.isJavaAvailable(majorVersion: 21, preferX64: true))
        // 16 is rounded up to 17, which is not installed
        XCTAssertFalse(manager.isJavaAvailable(majorVersion: 16))
    }

    @MainActor
    func testAJDKOfAnotherArchitectureDoesNotCount() throws {
        let dir = try makeDirectory()
        defer { remove(dir) }
        let other = PlatformInfo.adoptiumArch == "x64" ? "aarch64" : "x64"
        try installFakeJDK("temurin-17-\(other)", in: dir)
        XCTAssertFalse(JavaManager(javaDirectory: dir).isJavaAvailable(majorVersion: 17))
    }

    /// The JDKs are Linux builds, so on macOS the test installs just one and does not run it.
    @MainActor
    func testRealJDKsInstallAndRun() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_NETWORK_TESTS"] == "1", "set ONYX_NETWORK_TESTS=1 (downloads ~200 MB per version)")
        let dir = try makeDirectory()
        defer { remove(dir) }
        let manager = JavaManager(javaDirectory: dir)
        #if os(Linux)
        let versions = [8, 17, 21]
        #else
        let versions = [21]
        #endif
        for version in versions {
            let java = try await manager.javaExecutable(forMajorVersion: version)
            XCTAssertTrue(java.hasSuffix("/bin/java"), java)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: java), java)
            XCTAssertTrue(manager.isJavaAvailable(majorVersion: version))
            #if os(Linux)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: java)
            process.arguments = ["-version"]
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, output)
            XCTAssertTrue(output.contains(version == 8 ? "1.8.0" : "\"\(version)."), output)
            #endif
        }
        XCTAssertEqual(manager.installedVersions(), versions)
    }
}
