import XCTest
@testable import OnyxCore

/// The version JSONs in `fixtures/versions` are Mojang's, unchanged. With `LibraryTarget` both architectures can be
/// tested on any computer.
final class InstanceBuilderLinuxTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("fixtures/versions", isDirectory: true)

    /// Two with LWJGL 2, two with 3.2.2 (no arm64 natives on Maven Central), then 3.3.1, 3.3.3 and 3.4.3.
    private static let versions = ["1.8.9", "1.12.2", "1.16.5", "1.18.2", "1.20.1", "1.21.4", "26.3"]

    private func detail(_ version: String) throws -> VersionDetail {
        let data = try Data(contentsOf: Self.fixtures.appendingPathComponent("\(version).json"))
        return try JSONDecoder().decode(VersionDetail.self, from: data)
    }

    @MainActor
    private func builder(_ target: LibraryTarget) -> InstanceBuilder {
        InstanceBuilder(appData: AppDataManager(), target: target)
    }

    private struct FakeResolver: LWJGLArtifactResolver {
        var missing: @Sendable (String) -> Bool = { _ in false }

        func lookup(path: String) async throws -> LWJGLArtifactInfo? {
            missing(path) ? nil : LWJGLArtifactInfo(sha1: String(repeating: "ab", count: 20), size: 1234)
        }
    }

    private func override(missing: @escaping @Sendable (String) -> Bool = { _ in false }) -> LWJGLArm64Override {
        LWJGLArm64Override(resolver: FakeResolver(missing: missing))
    }

    @MainActor
    private func nativeNames(_ version: VersionDetail, _ target: LibraryTarget) -> [String] {
        builder(target).nativeLibraries(for: version).map { ($0.path as NSString).lastPathComponent }
    }

    // MARK: x86_64

    @MainActor
    func testX86_64SelectsOnlyLinuxX64NativesForEveryVersion() throws {
        for version in Self.versions {
            let detail = try detail(version)
            let natives = builder(.x86_64).nativeLibraries(for: detail)
            XCTAssertFalse(natives.isEmpty, version)
            for artifact in natives {
                let file = (artifact.path as NSString).lastPathComponent
                XCTAssertTrue(file.hasSuffix("natives-linux.jar"), "\(version): \(file)")
                XCTAssertFalse(artifact.url.contains("arm64"), "\(version): \(artifact.url)")
            }
            let classpath = builder(.x86_64).buildClasspath(for: detail)
            for forbidden in ["arm64", "macos", "osx", "windows", "natives-linux-"] {
                XCTAssertFalse(classpath.contains(forbidden), "\(version) classpath contains \(forbidden)")
            }
            XCTAssertTrue(classpath.hasSuffix("/\(version)/\(version).jar"), version)
            XCTAssertFalse(classpath.contains(";"), version)
        }
    }

    @MainActor
    func testLegacyVersionsUseTheNativesMapAndSkipTheMacOnlyLWJGL() throws {
        let natives = nativeNames(try detail("1.12.2"), .x86_64)
        XCTAssertTrue(natives.contains("lwjgl-platform-2.9.4-nightly-20150209-natives-linux.jar"))
        XCTAssertTrue(natives.contains("jinput-platform-2.0.5-natives-linux.jar"))
        XCTAssertTrue(natives.contains("text2speech-1.10.3-natives-linux.jar"))
        XCTAssertFalse(natives.contains { $0.contains("2.9.2") }, "the macOS-only LWJGL 2.9.2 must not be used")

        let classpath = builder(.x86_64).buildClasspath(for: try detail("1.12.2"))
        XCTAssertTrue(classpath.contains("lwjgl-2.9.4-nightly-20150209.jar"))
        XCTAssertFalse(classpath.contains("2.9.2"))
    }

    @MainActor
    func testModernVersionsTakeTheNativesLinuxArtifactsOfEveryModule() throws {
        let lwjgl331 = nativeNames(try detail("1.20.1"), .x86_64)
        XCTAssertEqual(
            Set(lwjgl331),
            ["lwjgl-3.3.1-natives-linux.jar", "lwjgl-glfw-3.3.1-natives-linux.jar", "lwjgl-jemalloc-3.3.1-natives-linux.jar",
             "lwjgl-openal-3.3.1-natives-linux.jar", "lwjgl-opengl-3.3.1-natives-linux.jar", "lwjgl-stb-3.3.1-natives-linux.jar",
             "lwjgl-tinyfd-3.3.1-natives-linux.jar"])
        // Here the natives of LWJGL 3.2.2 are in the `natives` map. The 3.2.1 in the same JSON is only for macOS
        for version in ["1.16.5", "1.18.2"] {
            let natives = nativeNames(try detail(version), .x86_64)
            XCTAssertTrue(natives.contains("lwjgl-3.2.2-natives-linux.jar"), version)
            XCTAssertFalse(natives.contains { $0.contains("3.2.1") }, version)
        }
        XCTAssertTrue(nativeNames(try detail("26.3"), .x86_64).contains("lwjgl-sdl-3.4.3-natives-linux.jar"))
    }

    @MainActor
    func testDownloadListHasNoMacOrWindowsFiles() throws {
        for version in Self.versions {
            let items = builder(.x86_64).buildDownloadList(for: try detail(version))
            for item in items {
                let url = item.url.absoluteString
                XCTAssertFalse(url.contains("natives-windows") || url.contains("natives-macos") || url.contains("natives-osx"),
                               "\(version): \(url)")
            }
            XCTAssertTrue(items.contains { $0.url.absoluteString.contains("natives-linux") }, version)
        }
    }

    // MARK: aarch64 without the override

    @MainActor
    func testAarch64NeverUsesX86NativesEvenWithoutTheOverride() throws {
        for version in Self.versions {
            let detail = try detail(version)
            XCTAssertTrue(builder(.aarch64).nativeLibraries(for: detail).isEmpty,
                          "\(version): Mojang ships no linux-arm64 natives, so an x86_64 .so must not be picked")
            XCTAssertFalse(builder(.aarch64).buildClasspath(for: detail).contains("natives-linux"), version)
            XCTAssertFalse(builder(.aarch64).hasArm64Natives(for: detail), version)
            XCTAssertFalse(builder(.aarch64).buildDownloadList(for: detail).contains {
                $0.url.absoluteString.hasSuffix("natives-linux.jar")
            }, version)
        }
    }

    // MARK: aarch64 with the override

    @MainActor
    func testOverrideGivesEveryVersionArm64NativesOnly() async throws {
        for version in Self.versions {
            let result = try await override().apply(to: try detail(version))
            XCTAssertNotEqual(result.strategy, .notNeeded, version)
            XCTAssertTrue(builder(.aarch64).hasArm64Natives(for: result.detail), version)

            let natives = builder(.aarch64).nativeLibraries(for: result.detail)
            XCTAssertFalse(natives.isEmpty, version)
            for artifact in natives {
                let file = (artifact.path as NSString).lastPathComponent
                XCTAssertTrue(file.hasSuffix("natives-linux-arm64.jar"), "\(version): \(file)")
            }

            // Nothing that the override added may reach x86_64
            let x64 = builder(.x86_64)
            XCTAssertFalse(x64.buildClasspath(for: result.detail).contains("arm64"), version)
            XCTAssertTrue(x64.nativeLibraries(for: result.detail).allSatisfy { !$0.url.contains("arm64") }, version)
        }
    }

    @MainActor
    func testLWJGL3KeepsTheManifestVersionWhenMavenHasArm64NativesForIt() async throws {
        let detail = try detail("1.20.1")
        let result = try await override().apply(to: detail)
        XCTAssertEqual(result.strategy, .lwjgl3Natives)

        let names = result.detail.libraries.map(\.name)
        XCTAssertTrue(names.contains("org.lwjgl:lwjgl:3.3.1"))
        XCTAssertTrue(names.contains("org.lwjgl:lwjgl:3.3.1:natives-linux-arm64"))
        XCTAssertFalse(names.contains { $0.hasSuffix(":natives-linux") || $0.contains("3.3.3") })
        XCTAssertEqual(
            Set(nativeNames(result.detail, .aarch64)),
            Set(nativeNames(detail, .x86_64).map { $0.replacingOccurrences(of: "natives-linux.jar", with: "natives-linux-arm64.jar") }))

        // The jar keeps Mojang's checksum, the natives have the one from the resolver
        let originalJar = try XCTUnwrap(detail.libraries.first { $0.name == "org.lwjgl:lwjgl:3.3.1" }?.downloads?.artifact)
        let jar = try XCTUnwrap(result.detail.libraries.first { $0.name == "org.lwjgl:lwjgl:3.3.1" }?.downloads?.artifact)
        XCTAssertEqual(jar.sha1, originalJar.sha1)
        let natives = try XCTUnwrap(result.detail.libraries.first { $0.name == "org.lwjgl:lwjgl:3.3.1:natives-linux-arm64" }?.downloads?.artifact)
        XCTAssertEqual(natives.url, "https://repo1.maven.org/maven2/org/lwjgl/lwjgl/3.3.1/lwjgl-3.3.1-natives-linux-arm64.jar")
        XCTAssertEqual(natives.path, "org/lwjgl/lwjgl/3.3.1/lwjgl-3.3.1-natives-linux-arm64.jar")
        XCTAssertEqual(natives.sha1, String(repeating: "ab", count: 20))
    }

    @MainActor
    func testLWJGL3WithoutArm64NativesIsReplacedByTheWholeFallbackSet() async throws {
        let detail = try detail("1.16.5")
        // As on Maven Central: 3.3.3 has arm64 natives, 3.2.2 has none
        let resolver = override { path in path.contains("/3.2.2/") }
        let result = try await resolver.apply(to: detail)
        XCTAssertEqual(result.strategy, .lwjgl3Replaced(version: "3.3.3"))

        let lwjglNames = result.detail.libraries.map(\.name).filter { $0.hasPrefix("org.lwjgl:") }
        XCTAssertFalse(lwjglNames.isEmpty)
        XCTAssertTrue(lwjglNames.allSatisfy { $0.contains(":3.3.3") }, "\(lwjglNames)")
        let modules = ["lwjgl", "lwjgl-glfw", "lwjgl-jemalloc", "lwjgl-openal", "lwjgl-opengl", "lwjgl-stb", "lwjgl-tinyfd"]
        for module in modules {
            XCTAssertTrue(lwjglNames.contains("org.lwjgl:\(module):3.3.3"), module)
            XCTAssertTrue(lwjglNames.contains("org.lwjgl:\(module):3.3.3:natives-linux-arm64"), module)
        }
        XCTAssertEqual(lwjglNames.count, modules.count * 2)

        // The other libraries stay in the same order
        let others = { (d: VersionDetail) in d.libraries.map(\.name).filter { !$0.hasPrefix("org.lwjgl:") } }
        XCTAssertEqual(others(result.detail), others(detail))

        let classpath = builder(.aarch64).buildClasspath(for: result.detail)
        XCTAssertFalse(classpath.contains("3.2.2/lwjgl"))
        XCTAssertTrue(classpath.contains("lwjgl-3.3.3.jar"))
        XCTAssertEqual(nativeNames(result.detail, .aarch64).count, modules.count)
    }

    @MainActor
    func testModulesWithoutLinuxNativesNeedNoArm64Natives() async throws {
        // Maven Central has no Linux natives of lwjgl-vulkan at all. If the override asks for them, no 26.x version
        // starts on aarch64
        let maven = override { $0.contains("/lwjgl-vulkan/") && $0.contains("natives-linux") }
        let detail = try detail("26.3")
        XCTAssertFalse(LWJGLArm64Override.modulesWithLinuxNatives(detail.libraries).contains("lwjgl-vulkan"))
        XCTAssertTrue(LWJGLArm64Override.modulesWithLinuxNatives(detail.libraries).contains("lwjgl-sdl"))

        let result = try await maven.apply(to: detail)
        XCTAssertEqual(result.strategy, .lwjgl3Natives)
        let names = result.detail.libraries.map(\.name)
        XCTAssertTrue(names.contains("org.lwjgl:lwjgl-vulkan:3.4.3"))
        XCTAssertFalse(names.contains { $0.hasPrefix("org.lwjgl:lwjgl-vulkan:") && $0.contains("natives") })
        XCTAssertFalse(names.contains { $0.contains("3.3.3") })
        // jtracy has natives too, but it is Mojang's and not a part of LWJGL
        let lwjgl = { (files: [String]) in Set(files.filter { $0.hasPrefix("lwjgl") }) }
        XCTAssertEqual(
            lwjgl(nativeNames(result.detail, .aarch64)),
            lwjgl(nativeNames(detail, .x86_64).map { $0.replacingOccurrences(of: "natives-linux.jar", with: "natives-linux-arm64.jar") }))
        XCTAssertEqual(lwjgl(nativeNames(result.detail, .aarch64)).count, 10)

        // No vulkan natives in the fallback set either
        let fallback = try await override { $0.contains("/3.4.3/") || ($0.contains("/lwjgl-vulkan/") && $0.contains("natives-linux")) }
            .apply(to: detail)
        XCTAssertEqual(fallback.strategy, .lwjgl3Replaced(version: "3.3.3"))
        XCTAssertTrue(fallback.detail.libraries.contains { $0.name == "org.lwjgl:lwjgl-vulkan:3.3.3" })
        XCTAssertFalse(fallback.detail.libraries.contains { $0.name == "org.lwjgl:lwjgl-vulkan:3.3.3:natives-linux-arm64" })
    }

    @MainActor
    func testOneModuleWithoutArm64NativesReplacesTheWholeSet() async throws {
        // 1.20.1 has LWJGL 3.3.1. Pretend that only stb has no natives for it
        let result = try await override { $0 == "org/lwjgl/lwjgl-stb/3.3.1/lwjgl-stb-3.3.1-natives-linux-arm64.jar" }
            .apply(to: try detail("1.20.1"))
        XCTAssertEqual(result.strategy, .lwjgl3Replaced(version: "3.3.3"))
        XCTAssertFalse(result.detail.libraries.contains { $0.name.contains("3.3.1") && $0.name.hasPrefix("org.lwjgl:") })
    }

    @MainActor
    func testNothingToFallBackToIsAnErrorNotASilentX86Launch() async throws {
        let nothing = override { _ in true }
        do {
            _ = try await nothing.apply(to: try detail("1.16.5"))
            XCTFail("expected noArm64Natives")
        } catch let error as LWJGLArm64Override.OverrideError {
            XCTAssertEqual(error, .noArm64Natives(module: "lwjgl", version: "3.3.3"))
            XCTAssertNotNil(error.errorDescription)
        }
    }

    @MainActor
    func testLWJGL2GetsThePinnedArm64Natives() async throws {
        for version in ["1.8.9", "1.12.2"] {
            let detail = try detail(version)
            let result = try await override().apply(to: detail)
            XCTAssertEqual(result.strategy, .lwjgl2, version)

            let natives = Set(nativeNames(result.detail, .aarch64))
            XCTAssertEqual(natives, ["lwjgl-platform-2.9.4-nightly-20150209-natives-linux-arm64.jar",
                                     "jinput-platform-2.0.5-natives-linux-arm64.jar"], version)

            // The 2.9.2 entries for macOS are gone
            let lwjgl = result.detail.libraries.map(\.name).filter { $0.hasPrefix("org.lwjgl.lwjgl:") }
            XCTAssertEqual(lwjgl, ["org.lwjgl.lwjgl:lwjgl:2.9.4-nightly-20150209",
                                   "org.lwjgl.lwjgl:lwjgl_util:2.9.4-nightly-20150209",
                                   "org.lwjgl.lwjgl:lwjgl-platform:2.9.4-nightly-20150209"], version)

            // The x86_64 natives are still in the list
            let x64 = nativeNames(result.detail, .x86_64)
            XCTAssertTrue(x64.contains("lwjgl-platform-2.9.4-nightly-20150209-natives-linux.jar"), version)
            XCTAssertTrue(x64.contains("jinput-platform-2.0.5-natives-linux.jar"), version)
            XCTAssertFalse(x64.contains { $0.contains("arm64") }, version)
        }
    }

    @MainActor
    func testLWJGL2PinnedArtifactsAreWellFormed() {
        typealias Pinned = LWJGLArm64Override.LWJGL2
        let artifacts: [LibraryArtifact] = [Pinned.lwjglJar, Pinned.utilJar, Pinned.platformNativesX64,
                                            Pinned.platformNativesArm64, Pinned.jinputNativesArm64]
        for artifact in artifacts {
            XCTAssertEqual(artifact.sha1.count, 40, artifact.path)
            XCTAssertTrue(artifact.sha1.allSatisfy { $0.isHexDigit }, artifact.path)
            XCTAssertGreaterThan(artifact.size, 0, artifact.path)
            XCTAssertTrue(artifact.url.hasPrefix("https://"), artifact.path)
        }
        XCTAssertEqual(LWJGLArm64Override.LWJGL2.platformNativesArm64.size, 579_979)
    }

    @MainActor
    func testVersionsWithoutLWJGLAreLeftAlone() async throws {
        let plain = LWJGLArm64Override.withLibraries(try detail("1.20.1"), [
            Library(name: "com.google.guava:guava:31.0.1", downloads: nil, rules: nil, natives: nil, url: nil)])
        let result = try await override().apply(to: plain)
        XCTAssertEqual(result.strategy, .notNeeded)
        XCTAssertEqual(result.detail.libraries.map(\.name), ["com.google.guava:guava:31.0.1"])
    }

    @MainActor
    func testNativesMojangAlreadyShipsForArm64AreKept() async throws {
        // No version has natives-linux-arm64 so far, so build one that does. It must not need a lookup
        struct Forbidden: LWJGLArtifactResolver {
            func lookup(path: String) async throws -> LWJGLArtifactInfo? {
                XCTFail("unexpected lookup \(path)")
                return nil
            }
        }
        func lib(_ name: String, rules: [Rule]? = nil) -> Library {
            let parts = name.split(separator: ":").map(String.init)
            let file = parts[1] + "-" + parts[2] + (parts.count > 3 ? "-" + parts[3] : "") + ".jar"
            let path = "org/lwjgl/\(parts[1])/\(parts[2])/\(file)"
            return Library(
                name: name,
                downloads: LibraryDownloads(artifact: LibraryArtifact(path: path, sha1: "1", size: 1, url: "https://example.com/\(path)"), classifiers: nil),
                rules: rules, natives: nil, url: nil)
        }
        let linux = [Rule(action: "allow", os: OSRule(name: "linux", arch: nil, version: nil), features: nil)]
        let manifest = LWJGLArm64Override.withLibraries(try detail("1.20.1"), [
            lib("org.lwjgl:lwjgl:3.3.3"),
            lib("org.lwjgl:lwjgl:3.3.3:natives-linux", rules: linux),
            lib("org.lwjgl:lwjgl:3.3.3:natives-linux-arm64", rules: linux),
        ])
        let result = try await LWJGLArm64Override(resolver: Forbidden()).apply(to: manifest)
        XCTAssertEqual(result.strategy, .lwjgl3Natives)
        XCTAssertEqual(nativeNames(result.detail, .aarch64), ["lwjgl-3.3.3-natives-linux-arm64.jar"])
        XCTAssertTrue(builder(.aarch64).hasArm64Natives(for: manifest))
    }

    // MARK: Rules

    @MainActor
    func testRuleEvaluationUsesLinuxArchAndKernelRelease() {
        func library(_ os: OSRule?, action: String = "allow") -> Library {
            Library(name: "x:y:1", downloads: nil, rules: [Rule(action: action, os: os, features: nil)], natives: nil, url: nil)
        }
        let linuxTarget = LibraryTarget(arch: "x86_64", osVersion: "6.8.0-45-generic")
        func included(_ library: Library, _ target: LibraryTarget = .x86_64) -> Bool {
            InstanceBuilder.shouldInclude(library, target: target)
        }
        XCTAssertTrue(included(library(OSRule(name: "linux", arch: nil, version: nil))))
        XCTAssertTrue(included(library(nil)))
        XCTAssertFalse(included(library(OSRule(name: "osx", arch: nil, version: nil))))
        XCTAssertFalse(included(library(OSRule(name: "macos", arch: nil, version: nil))))
        XCTAssertFalse(included(library(OSRule(name: "windows", arch: nil, version: nil))))
        // `x86` means 32 bit only
        XCTAssertFalse(included(library(OSRule(name: nil, arch: "x86", version: nil))))
        XCTAssertTrue(included(library(OSRule(name: nil, arch: "x86_64", version: nil))))
        XCTAssertFalse(included(library(OSRule(name: nil, arch: "x86_64", version: nil)), .aarch64))
        XCTAssertTrue(included(library(OSRule(name: nil, arch: "aarch64", version: nil)), .aarch64))
        XCTAssertTrue(included(library(OSRule(name: nil, arch: "arm64", version: nil)), .aarch64))
        // os.version is a regex for the kernel release. The last one is Mojang's pattern for Mac OS X 10.5
        XCTAssertTrue(included(library(OSRule(name: "linux", arch: nil, version: "^6\\.8\\.")), linuxTarget))
        XCTAssertFalse(included(library(OSRule(name: "linux", arch: nil, version: "^5\\.")), linuxTarget))
        XCTAssertFalse(included(library(OSRule(name: nil, arch: nil, version: "^10\\.5\\.\\d$")), linuxTarget))
        // The last rule that matches wins
        let both = Library(name: "x:y:1", downloads: nil, rules: [
            Rule(action: "allow", os: nil, features: nil),
            Rule(action: "disallow", os: OSRule(name: "linux", arch: nil, version: nil), features: nil)], natives: nil, url: nil)
        XCTAssertFalse(included(both))
    }

    @MainActor
    func testArchPlaceholderInTheNativesMapMeansBitness() throws {
        let appData = AppDataManager()
        let natives = LibraryDownloads(artifact: nil, classifiers: [
            "natives-linux-64": LibraryArtifact(path: "a/b-natives-linux-64.jar", sha1: "1", size: 1, url: "https://example.com/b")])
        let library = Library(name: "a:b:1", downloads: natives, rules: nil, natives: ["linux": "natives-linux-${arch}"], url: nil)
        let manifest = LWJGLArm64Override.withLibraries(try detail("1.8.9"), [library])
        XCTAssertEqual(InstanceBuilder(appData: appData, target: .x86_64).nativeLibraries(for: manifest).map(\.path), ["a/b-natives-linux-64.jar"])
        XCTAssertTrue(InstanceBuilder(appData: appData, target: .aarch64).nativeLibraries(for: manifest).isEmpty)
    }

    func testNativesClassifierArchitecture() {
        XCTAssertEqual(InstanceBuilder.linuxNativesArch(ofName: "org.lwjgl:lwjgl:3.3.3:natives-linux"), "x86_64")
        XCTAssertEqual(InstanceBuilder.linuxNativesArch(ofName: "org.lwjgl:lwjgl:3.3.3:natives-linux-arm64"), "aarch64")
        XCTAssertEqual(InstanceBuilder.linuxNativesArch(ofName: "org.lwjgl:lwjgl:3.3.3:natives-linux-arm32"), "other")
        XCTAssertNil(InstanceBuilder.linuxNativesArch(ofName: "org.lwjgl:lwjgl:3.3.3:natives-windows"))
        XCTAssertNil(InstanceBuilder.linuxNativesArch(ofName: "org.lwjgl:lwjgl:3.3.3"))
        XCTAssertEqual(PlatformInfo.nativesClassifier(forArch: "aarch64"), "natives-linux-arm64")
    }

    func testLibraryTargetNormalisesTheArchitecture() {
        XCTAssertEqual(LibraryTarget(arch: "arm64", osVersion: "").arch, "aarch64")
        XCTAssertEqual(LibraryTarget(arch: "amd64", osVersion: "").arch, "x86_64")
        XCTAssertTrue(LibraryTarget.aarch64.isArm64)
        XCTAssertFalse(LibraryTarget.x86_64.isArm64)
        XCTAssertEqual(LibraryTarget.host.arch, PlatformInfo.arch)
        XCTAssertEqual(LibraryTarget.host.osVersion, PlatformInfo.kernelRelease)
    }

    // MARK: Artifact cache

    private actor CountingResolver: LWJGLArtifactResolver {
        private(set) var calls: [String] = []
        let answers: [String: LWJGLArtifactInfo]
        var failures = 0

        init(answers: [String: LWJGLArtifactInfo], failures: Int = 0) {
            self.answers = answers
            self.failures = failures
        }

        func lookup(path: String) async throws -> LWJGLArtifactInfo? {
            calls.append(path)
            if failures > 0 {
                failures -= 1
                throw URLError(.notConnectedToInternet)
            }
            return answers[path]
        }
    }

    func testCachedResolverRemembersHitsAndMissesOnDiskButNotFailures() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-lwjgl-cache-\(UUID().uuidString)")
        defer {
            do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("cleanup: \(error)") }
        }
        let file = dir.appendingPathComponent("cache/lwjgl-arm64.json")
        let hit = LWJGLArtifactInfo(sha1: String(repeating: "c", count: 40), size: 7)
        let base = CountingResolver(answers: ["a.jar": hit], failures: 1)

        let first = CachedLWJGLArtifactResolver(base: base, cacheFile: file)
        do {
            _ = try await first.lookup(path: "a.jar")
            XCTFail("the first lookup should have failed")
        } catch {
            // A failed lookup must not be cached
        }
        let found = try await first.lookup(path: "a.jar")
        XCTAssertEqual(found, hit)
        let missing = try await first.lookup(path: "b.jar")
        XCTAssertNil(missing)
        _ = try await first.lookup(path: "a.jar")
        _ = try await first.lookup(path: "b.jar")
        let calls = await base.calls
        XCTAssertEqual(calls, ["a.jar", "a.jar", "b.jar"])

        // Like the next launch: the answers come from the file
        let second = CachedLWJGLArtifactResolver(base: CountingResolver(answers: [:]), cacheFile: file)
        let again = try await second.lookup(path: "a.jar")
        XCTAssertEqual(again, hit)
        let stillMissing = try await second.lookup(path: "b.jar")
        XCTAssertNil(stillMissing)
    }

    func testCachedResolverIgnoresACorruptCacheFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-lwjgl-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("cleanup: \(error)") }
        }
        let file = dir.appendingPathComponent("lwjgl-arm64.json")
        try Data("not json".utf8).write(to: file)
        let hit = LWJGLArtifactInfo(sha1: String(repeating: "d", count: 40), size: 1)
        let cached = CachedLWJGLArtifactResolver(base: CountingResolver(answers: ["a.jar": hit]), cacheFile: file)
        let found = try await cached.lookup(path: "a.jar")
        XCTAssertEqual(found, hit)
    }

    // MARK: Network (opt-in)

    /// LWJGL 3.3.1 has arm64 natives, 3.2.2 has none. That is why 1.16.5 and 1.18.2 get 3.3.3.
    func testMavenCentralKnowsWhichLWJGLVersionsHaveArm64Natives() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_NETWORK_TESTS"] == "1", "set ONYX_NETWORK_TESTS=1 to ask Maven Central")
        let resolver = MavenCentralResolver()
        let glfw = try await resolver.lookup(path: LWJGLArm64Override.nativesPath("lwjgl-glfw", "3.3.1"))
        XCTAssertEqual(glfw, LWJGLArtifactInfo(sha1: "513eb39b866d0fe131a18d5c517087805433b029", size: 112_350))
        let old = try await resolver.lookup(path: LWJGLArm64Override.nativesPath("lwjgl", "3.2.2"))
        XCTAssertNil(old)
        let fallback = try await resolver.lookup(path: LWJGLArm64Override.jarPath("lwjgl", LWJGLArm64Override.fallbackLWJGL3Version))
        XCTAssertNotNil(fallback)
        let vulkan = try await resolver.lookup(path: LWJGLArm64Override.nativesPath("lwjgl-vulkan", "3.4.3"))
        XCTAssertNil(vulkan, "lwjgl-vulkan has no Linux natives")
    }
}
