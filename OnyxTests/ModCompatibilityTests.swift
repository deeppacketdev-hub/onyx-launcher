import XCTest
@testable import Onyx

final class ModCompatibilityTests: XCTestCase {

    // MARK: - Fixtures

    private func file(_ name: String = "mod.jar", sha1: String? = "abc") -> ModrinthFile {
        ModrinthFile(hashes: ModrinthHashes(sha1: sha1, sha512: nil), url: "https://cdn.modrinth.com/\(name)", filename: name, primary: true, size: 10)
    }

    private func version(
        _ id: String,
        project: String = "proj",
        games: [String],
        loaders: [String] = ["fabric"],
        date: String = "2026-01-01T00:00:00Z",
        type: String? = "release",
        deps: [ModrinthDependency] = [],
        fileName: String = "mod.jar"
    ) -> ModrinthVersion {
        ModrinthVersion(
            id: id, projectId: project, name: id, versionNumber: id,
            gameVersions: games, loaders: loaders, files: [file(fileName)],
            dependencies: deps, datePublished: date, versionType: type
        )
    }

    private func cfFile(_ id: Int, games: [String], date: String = "2026-01-01T00:00:00Z", release: Int? = 1, name: String = "mod.jar") -> CFFile {
        CFFile(id: id, modId: 1, displayName: name, fileName: name, fileLength: 10, downloadUrl: "https://edge.forgecdn.net/x", gameVersions: games, dependencies: nil, fileDate: date, releaseType: release)
    }

    private let fabric261 = ModTarget(gameVersion: "26.1", loader: .fabric, kind: .mod)

    // MARK: - Game versions

    func testExactGameVersionOnly() {
        XCTAssertTrue(ModCompatibility.supportsGameVersion(["26.1", "26.1.1"], target: "26.1"))
        XCTAssertFalse(ModCompatibility.supportsGameVersion(["26.1.2"], target: "26.1"), "26.1.2 must never match a 26.1 instance")
        XCTAssertFalse(ModCompatibility.supportsGameVersion(["1.21.10"], target: "1.21.1"), "no prefix matching")
        XCTAssertFalse(ModCompatibility.supportsGameVersion(["1.21.1"], target: "1.21.10"))
        XCTAssertTrue(ModCompatibility.supportsGameVersion([" 1.20.1 "], target: "1.20.1"), "whitespace is normalised")
        XCTAssertFalse(ModCompatibility.supportsGameVersion([], target: "1.20.1"))
        XCTAssertFalse(ModCompatibility.supportsGameVersion(["1.20.1"], target: ""))
    }

    func testModrinthVersionForOtherGameVersionIsIncompatible() {
        let v = version("a", games: ["26.1.2"])
        XCTAssertFalse(ModCompatibility.isCompatible(v, target: fabric261))
        XCTAssertNil(ModCompatibility.bestModrinthVersion([v], target: fabric261), "no silent fallback to another version")
    }

    // MARK: - Loaders

    func testLoaderMatching() {
        let fabricOnly = version("f", games: ["26.1"], loaders: ["fabric"])
        let forgeOnly = version("g", games: ["26.1"], loaders: ["forge"])
        XCTAssertTrue(ModCompatibility.isCompatible(fabricOnly, target: fabric261))
        XCTAssertFalse(ModCompatibility.isCompatible(forgeOnly, target: fabric261))

        let quilt = ModTarget(gameVersion: "26.1", loader: .quilt, kind: .mod)
        XCTAssertTrue(ModCompatibility.isCompatible(fabricOnly, target: quilt), "Quilt runs Fabric mods")
        XCTAssertFalse(ModCompatibility.isCompatible(fabricOnly, target: ModTarget(gameVersion: "26.1", loader: .neoforge, kind: .mod)))
        XCTAssertFalse(ModCompatibility.isCompatible(forgeOnly, target: ModTarget(gameVersion: "26.1", loader: .neoforge, kind: .mod)),
                       "NeoForge does not take Forge files")
    }

    func testResourcePackHasNoLoaderRequirementButNeedsExactVersion() {
        let pack = version("rp", games: ["26.3"], loaders: ["minecraft"])
        let target = ModTarget(gameVersion: "26.1", loader: .fabric, kind: .resourcePack)
        XCTAssertFalse(ModCompatibility.isCompatible(pack, target: target), "a 26.3 resource pack is not offered to 26.1")
        let ok = version("rp2", games: ["26.1", "26.1.1"], loaders: ["minecraft"])
        XCTAssertTrue(ModCompatibility.isCompatible(ok, target: target))
    }

    func testDataPackOnlyAcceptsDatapackLoader() {
        let target = ModTarget(gameVersion: "26.1", loader: .fabric, kind: .dataPack)
        XCTAssertTrue(ModCompatibility.isCompatible(version("d", games: ["26.1"], loaders: ["datapack"]), target: target))
        XCTAssertFalse(ModCompatibility.isCompatible(version("j", games: ["26.1"], loaders: ["fabric"]), target: target),
                       "the mod-jar variant of a data pack does not belong in a datapacks folder")
    }

    // MARK: - Ranking

    func testReleasePreferredThenNewest() {
        let oldRelease = version("old", games: ["26.1"], date: "2026-01-01T00:00:00Z", type: "release")
        let newBeta = version("beta", games: ["26.1"], date: "2026-05-01T00:00:00Z", type: "beta")
        let newRelease = version("new", games: ["26.1"], date: "2026-03-01T00:00:00Z", type: "release")
        let other = version("other", games: ["26.1.2"], date: "2026-09-01T00:00:00Z")
        let ranked = ModCompatibility.rankedModrinthVersions([oldRelease, newBeta, other, newRelease], target: fabric261)
        XCTAssertEqual(ranked.map(\.id), ["new", "old", "beta"])
    }

    /// A real case. Iris 1.11.4 is tagged for 26.1 but pins Sodium "mc26.1.2-0.9.2", which is only for 26.1.2.
    /// Iris 1.10.9 pins a Sodium that fits 26.1.
    func testPinnedDependencyForOtherVersionIsAvoided() {
        let sodium092 = version("tZQ3jqnf", project: "sodium", games: ["26.1.2"])
        let sodium089 = version("uGvVQBnw", project: "sodium", games: ["26.1", "26.1.1", "26.1.2"])
        let iris1114 = version("iris-1.11.4", project: "iris", games: ["26.1", "26.1.1", "26.1.2"], date: "2026-09-13T00:00:00Z",
                               deps: [ModrinthDependency(versionId: "tZQ3jqnf", projectId: "sodium", fileName: nil, dependencyType: "required")])
        let iris1109 = version("iris-1.10.9", project: "iris", games: ["26.1", "26.1.1", "26.1.2"], date: "2026-04-03T00:00:00Z",
                               deps: [ModrinthDependency(versionId: "uGvVQBnw", projectId: "sodium", fileName: nil, dependencyType: "required")])
        let pinned = [sodium092.id: sodium092, sodium089.id: sodium089]

        XCTAssertEqual(ModCompatibility.bestModrinthVersion([iris1114, iris1109], target: fabric261, pinnedVersions: pinned)?.id, "iris-1.10.9")
        // On 26.1.2 the newest one is fine
        let t2612 = ModTarget(gameVersion: "26.1.2", loader: .fabric)
        XCTAssertEqual(ModCompatibility.bestModrinthVersion([iris1114, iris1109], target: t2612, pinnedVersions: pinned)?.id, "iris-1.11.4")
        // A pin that was not fetched doesn't count against the version
        XCTAssertEqual(ModCompatibility.bestModrinthVersion([iris1114, iris1109], target: fabric261, pinnedVersions: [:])?.id, "iris-1.11.4")
        // The skipped version stays in the list, after the best one
        XCTAssertEqual(ModCompatibility.orderedForSelection([iris1114, iris1109], target: fabric261, pinnedVersions: pinned).map(\.id),
                       ["iris-1.10.9", "iris-1.11.4"])
        XCTAssertEqual(ModCompatibility.pinnedRequiredVersionIds(of: [iris1114, iris1109]), ["tZQ3jqnf", "uGvVQBnw"])
    }

    // MARK: - CurseForge

    func testCurseForgeExactVersionAndLoader() {
        let target = ModTarget(gameVersion: "1.21.1", loader: .fabric, kind: .mod)
        XCTAssertTrue(ModCompatibility.isCompatible(cfFile(1, games: ["1.21.1", "Fabric", "Client", "Java 21"]), target: target))
        XCTAssertFalse(ModCompatibility.isCompatible(cfFile(2, games: ["1.21.10", "Fabric"]), target: target))
        XCTAssertFalse(ModCompatibility.isCompatible(cfFile(3, games: ["1.21.1", "Forge"]), target: target))
        XCTAssertFalse(ModCompatibility.isCompatible(cfFile(4, games: ["1.21.1"]), target: target), "untagged files are Forge by convention")
        XCTAssertTrue(ModCompatibility.isCompatible(cfFile(5, games: ["1.12.2"]), target: ModTarget(gameVersion: "1.12.2", loader: .forge)))
        XCTAssertTrue(ModCompatibility.isCompatible(cfFile(6, games: ["1.21.1", "Fabric"]), target: ModTarget(gameVersion: "1.21.1", loader: .quilt)))
        XCTAssertTrue(ModCompatibility.isCompatible(cfFile(7, games: ["1.21.1"]), target: ModTarget(gameVersion: "1.21.1", loader: .fabric, kind: .shader)))
    }

    func testCurseForgeVersionAndLoaderLists() {
        let games = ["1.20.1", "Forge", "NeoForge", "Client", "Server", "Java 17", "1.20"]
        XCTAssertEqual(ModCompatibility.cfMinecraftVersions(of: games), ["1.20.1", "1.20"])
        XCTAssertEqual(ModCompatibility.cfLoaders(of: games), [.forge, .neoforge])
    }

    func testCurseForgeRanking() {
        let target = ModTarget(gameVersion: "1.20.1", loader: .forge)
        let files = [
            cfFile(10, games: ["1.20.1", "Forge"], date: "2026-01-01T00:00:00Z", release: 1),
            cfFile(11, games: ["1.20.1", "Forge"], date: "2026-06-01T00:00:00Z", release: 3),
            cfFile(12, games: ["1.20.4", "Forge"], date: "2026-07-01T00:00:00Z", release: 1),
            cfFile(13, games: ["1.20.1", "Forge"], date: "2026-03-01T00:00:00Z", release: 1)
        ]
        XCTAssertEqual(ModCompatibility.rankedCFFiles(files, target: target).map(\.id), [13, 10, 11])
        XCTAssertEqual(ModCompatibility.bestCFFile(files, target: target)?.id, 13)
    }

    func testCurseForgeCDNURLUsesIntegerParts() {
        XCTAssertEqual(ModCompatibility.curseForgeCDNURL(fileId: 4567089, fileName: "a.jar")?.absoluteString,
                       "https://edge.forgecdn.net/files/4567/89/a.jar")
        XCTAssertEqual(ModCompatibility.curseForgeCDNURL(fileId: 3000005, fileName: "a b.jar")?.absoluteString,
                       "https://edge.forgecdn.net/files/3000/5/a%20b.jar")
        XCTAssertNil(ModCompatibility.curseForgeCDNURL(fileId: 4567089, fileName: "../x.jar"))
    }

    func testDependencyKinds() {
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 1), .embedded)
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 2), .optional)
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 3), .required)
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 4), .tool)
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 5), .incompatible)
        XCTAssertEqual(ModCompatibility.dependencyKind(curseForge: 6), .include)
        XCTAssertEqual(ModCompatibility.dependencyKind(modrinth: "required"), .required)
        XCTAssertEqual(ModCompatibility.dependencyKind(modrinth: "embedded"), .embedded)
        XCTAssertEqual(ModCompatibility.dependencyKind(modrinth: "incompatible"), .incompatible)
        XCTAssertEqual(ModCompatibility.dependencyKind(modrinth: "optional"), .optional)
    }

    // MARK: - Paths

    func testSafeFileName() {
        XCTAssertEqual(ModCompatibility.safeFileName("sodium-0.5.jar"), "sodium-0.5.jar")
        XCTAssertNil(ModCompatibility.safeFileName("../evil.jar"))
        XCTAssertNil(ModCompatibility.safeFileName("mods/evil.jar"))
        XCTAssertNil(ModCompatibility.safeFileName("..\\evil.jar"))
        XCTAssertNil(ModCompatibility.safeFileName(".hidden"))
        XCTAssertNil(ModCompatibility.safeFileName(""))
        XCTAssertNil(ModCompatibility.safeFileName("a\u{0}b.jar"))
    }

    func testSafeRelativePath() {
        let base = URL(fileURLWithPath: "/tmp/inst/.minecraft", isDirectory: true)
        XCTAssertEqual(ModCompatibility.safeRelativePath("mods/a.jar"), "mods/a.jar")
        XCTAssertNil(ModCompatibility.safeRelativePath("mods/../../../Library/LaunchAgents/x.plist"))
        XCTAssertNil(ModCompatibility.safeRelativePath("/etc/passwd"))
        XCTAssertNil(ModCompatibility.safeRelativePath("~/x"))
        XCTAssertNil(ModCompatibility.safeRelativePath("mods//a.jar"))
        XCTAssertNotNil(ModCompatibility.resolve(relativePath: "config/a/b.toml", in: base))
        XCTAssertNil(ModCompatibility.resolve(relativePath: "../x", in: base))
        XCTAssertTrue(ModCompatibility.isContained(base.appendingPathComponent("mods/a.jar"), in: base))
        XCTAssertFalse(ModCompatibility.isContained(URL(fileURLWithPath: "/tmp/inst/other"), in: base))
    }

    func testEnabledFileName() {
        XCTAssertEqual(ModCompatibility.enabledFileName("a.jar.disabled"), "a.jar")
        XCTAssertEqual(ModCompatibility.enabledFileName("a.disabled-fix.jar"), "a.disabled-fix.jar")
    }

    // MARK: - Hashes and retries

    func testMurmurHash2ReferenceVectors() {
        // CurseForge uses seed 1
        XCTAssertEqual(ModCompatibility.murmurHash2([], seed: 1), 0x5BD15E36)
        XCTAssertEqual(ModCompatibility.murmurHash2(Array("abcd".utf8), seed: 1), murmurReference(Array("abcd".utf8), seed: 1))
        XCTAssertEqual(ModCompatibility.murmurHash2(Array("hello world!".utf8), seed: 1), murmurReference(Array("hello world!".utf8), seed: 1))
        // The fingerprint ignores whitespace
        XCTAssertEqual(ModCompatibility.curseForgeFingerprint(of: Data("a b\tc\r\nd".utf8)),
                       ModCompatibility.curseForgeFingerprint(of: Data("abcd".utf8)))
    }

    /// A second, plain implementation to compare with.
    private func murmurReference(_ data: [UInt8], seed: UInt32) -> UInt32 {
        let m: UInt64 = 0x5bd1e995
        var h = UInt64(seed ^ UInt32(data.count))
        var i = 0
        func mul(_ a: UInt64, _ b: UInt64) -> UInt64 { (a &* b) & 0xFFFF_FFFF }
        while data.count - i >= 4 {
            var k = UInt64(data[i]) | UInt64(data[i + 1]) << 8 | UInt64(data[i + 2]) << 16 | UInt64(data[i + 3]) << 24
            k = mul(k, m); k ^= k >> 24; k = mul(k, m)
            h = mul(h, m); h ^= k
            i += 4
        }
        let rest = data.count - i
        if rest == 3 { h ^= UInt64(data[i + 2]) << 16 }
        if rest >= 2 { h ^= UInt64(data[i + 1]) << 8 }
        if rest >= 1 { h ^= UInt64(data[i]); h = mul(h, m) }
        h ^= h >> 13; h = mul(h, m); h ^= h >> 15
        return UInt32(h & 0xFFFF_FFFF)
    }

    func testVerifyFileHashes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-hash-\(UUID().uuidString)")
        try Data("hello".utf8).write(to: url)
        defer { ModHTTP.removeQuietly(url) }
        XCTAssertEqual(try ModCompatibility.sha1Hex(of: url), "aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d")
        XCTAssertTrue(try ModCompatibility.verify(fileAt: url, sha1: "AAF4C61DDCC5E8A2DABEDE0F3B482CD9AEA9434D", sha512: nil, size: 5))
        XCTAssertFalse(try ModCompatibility.verify(fileAt: url, sha1: "0000", sha512: nil, size: nil))
        XCTAssertFalse(try ModCompatibility.verify(fileAt: url, sha1: nil, sha512: nil, size: 6))
    }

    func testRetryPolicy() {
        XCTAssertEqual(ModCompatibility.retryDelay(statusCode: 429, retryAfter: "3", attempt: 1), 3)
        XCTAssertEqual(ModCompatibility.retryDelay(statusCode: 429, retryAfter: "120", attempt: 1), 30)
        XCTAssertEqual(ModCompatibility.retryDelay(statusCode: 503, retryAfter: nil, attempt: 2), 4)
        XCTAssertNil(ModCompatibility.retryDelay(statusCode: 404, retryAfter: nil, attempt: 1))
        XCTAssertNil(ModCompatibility.retryDelay(statusCode: 200, retryAfter: nil, attempt: 1))
    }

    // MARK: - NeoForge and modpacks

    func testNeoForgeVersionsForExactMinecraftVersion() {
        let all = [
            "21.1.77", "21.10.5-beta", "21.1.9",
            "26.1.0.0-alpha.1+snapshot-1", "26.1.0.8-beta", "26.1.0.10-beta",
            "26.1.1.3-beta", "26.1.2.33-beta", "26.1.2.9-beta", "26.3.0.85"
        ]
        XCTAssertEqual(ModLoaderService.neoForgeVersions(for: "26.1", from: all), ["26.1.0.10-beta", "26.1.0.8-beta"],
                       "a 26.1 instance must not get NeoForge for 26.1.2 nor snapshot builds")
        XCTAssertEqual(ModLoaderService.neoForgeVersions(for: "26.1.2", from: all), ["26.1.2.33-beta", "26.1.2.9-beta"])
        XCTAssertEqual(ModLoaderService.neoForgeVersions(for: "1.21.1", from: all), ["21.1.77", "21.1.9"])
        XCTAssertEqual(ModLoaderService.neoForgeVersions(for: "1.21.10", from: all), ["21.10.5-beta"])
        XCTAssertEqual(ModLoaderService.neoForgeVersions(for: "26.1-snapshot-1", from: all), [])
    }

    func testModpackTargetCheck() {
        let target = ModTarget(gameVersion: "26.1", loader: .fabric, kind: .modpack)
        XCTAssertTrue(ModpackInstaller.packMatches(target: target, packVersion: "26.1", packLoaders: [.fabric]))
        XCTAssertFalse(ModpackInstaller.packMatches(target: target, packVersion: "26.1.2", packLoaders: [.fabric]))
        XCTAssertFalse(ModpackInstaller.packMatches(target: target, packVersion: "26.1", packLoaders: [.forge]))
        XCTAssertTrue(ModpackInstaller.packMatches(target: ModTarget(gameVersion: "26.1", loader: .quilt), packVersion: "26.1", packLoaders: [.fabric]))
        XCTAssertEqual(ModpackInstaller.loader(fromManifestId: "neoforge-21.1.1"), .neoforge)
        XCTAssertEqual(ModpackInstaller.loader(fromManifestId: "forge-47.2.0"), .forge)
    }
}
