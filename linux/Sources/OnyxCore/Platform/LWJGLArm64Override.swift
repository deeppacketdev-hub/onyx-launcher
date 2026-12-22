import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

/// Mojang has no arm64 natives for Linux, so on aarch64 the LWJGL libraries of a version have to be changed before
/// `InstanceBuilder` gets it.
///
/// LWJGL 3 (Minecraft 1.13 and newer) gets them from Maven Central. If one module has none there, the whole set becomes
/// 3.3.3. That is always so for 3.2.2. LWJGL 2 is replaced with the set in `LWJGL2`. Prism Launcher does the same.
struct LWJGLArm64Override: Sendable {
    static let fallbackLWJGL3Version = "3.3.3"
    static let mavenRepository = "https://repo1.maven.org/maven2"

    enum Strategy: Equatable, Sendable {
        /// The version has no LWJGL for Linux.
        case notNeeded
        /// Same LWJGL version, only the arm64 natives are added.
        case lwjgl3Natives
        case lwjgl3Replaced(version: String)
        case lwjgl2
    }

    struct Result: Sendable {
        let detail: VersionDetail
        let strategy: Strategy
    }

    enum OverrideError: Error, Equatable, LocalizedError {
        case noArm64Natives(module: String, version: String)

        var errorDescription: String? {
            switch self {
            case .noArm64Natives(let module, let version):
                return "LWJGL module \(module) \(version) has no linux-arm64 natives (also not in \(LWJGLArm64Override.fallbackLWJGL3Version))"
            }
        }
    }

    let resolver: any LWJGLArtifactResolver

    init(resolver: any LWJGLArtifactResolver) {
        self.resolver = resolver
    }

    static func live(cacheDirectory: URL) -> LWJGLArm64Override {
        LWJGLArm64Override(resolver: CachedLWJGLArtifactResolver(
            base: MavenCentralResolver(),
            cacheFile: cacheDirectory.appendingPathComponent("lwjgl-arm64.json")))
    }

    // MARK: Entry point

    func apply(to detail: VersionDetail) async throws -> Result {
        // Some older versions list a second LWJGL that is only for macOS, that one must not count
        let applicable = detail.libraries.filter { InstanceBuilder.shouldInclude($0, target: .aarch64) }
        var current = detail
        var strategy = Strategy.notNeeded

        if applicable.contains(where: { Self.isLWJGL2Library($0.name) }) {
            current = Self.patchLWJGL2(current)
            strategy = .lwjgl2
        }
        if let lwjgl3 = try await patchLWJGL3(current, applicable: applicable) {
            current = lwjgl3.detail
            strategy = lwjgl3.strategy
        }
        return Result(detail: current, strategy: strategy)
    }

    // MARK: LWJGL 3

    private struct Module: Equatable {
        let name: String
        let version: String
    }

    /// Splits `org.lwjgl:<module>:<version>[:<classifier>]`. Nil for any other library, LWJGL 2 included.
    static func lwjgl3Coordinates(_ name: String) -> (module: String, version: String, classifier: String?)? {
        let parts = name.split(separator: ":").map(String.init)
        guard parts.count >= 3, parts[0] == "org.lwjgl" else { return nil }
        return (parts[1], parts[2], parts.count >= 4 ? parts[3] : nil)
    }

    private static func isLWJGL2Library(_ name: String) -> Bool {
        name.hasPrefix("org.lwjgl.lwjgl:")
    }

    private func patchLWJGL3(
        _ detail: VersionDetail,
        applicable: [Library]
    ) async throws -> (detail: VersionDetail, strategy: Strategy)? {
        var modules: [Module] = []
        for library in applicable {
            guard let coordinates = Self.lwjgl3Coordinates(library.name) else { continue }
            let module = Module(name: coordinates.module, version: coordinates.version)
            if !modules.contains(where: { $0.name == module.name }) { modules.append(module) }
        }
        guard !modules.isEmpty else { return nil }

        // lwjgl-vulkan (Minecraft 26.x) loads the system's libvulkan, so it has no Linux natives for any architecture
        let withNatives = Self.modulesWithLinuxNatives(detail.libraries)

        // If Mojang ships arm64 natives one day, use those
        let shipped = Set(applicable.compactMap { library -> String? in
            guard InstanceBuilder.linuxNativesArch(ofName: library.name) == "aarch64",
                  let coordinates = Self.lwjgl3Coordinates(library.name) else { return nil }
            return "\(coordinates.module):\(coordinates.version)"
        })

        var natives: [String: LWJGLArtifactInfo] = [:]
        var missing = false
        for module in modules where withNatives.contains(module.name) && !shipped.contains("\(module.name):\(module.version)") {
            if let info = try await resolver.lookup(path: Self.nativesPath(module.name, module.version)) {
                natives["\(module.name):\(module.version)"] = info
            } else {
                missing = true
                break
            }
        }

        let nonLWJGL = detail.libraries.filter { Self.lwjgl3Coordinates($0.name) == nil }
        let firstLWJGLIndex = detail.libraries.firstIndex { Self.lwjgl3Coordinates($0.name) != nil } ?? nonLWJGL.count
        var generated: [Library] = []
        let strategy: Strategy

        if !missing {
            for module in modules {
                let key = "\(module.name):\(module.version)"
                if let jar = Self.originalJar(of: module, in: applicable) { generated.append(jar) }
                if shipped.contains(key) {
                    generated.append(contentsOf: applicable.filter {
                        InstanceBuilder.linuxNativesArch(ofName: $0.name) == "aarch64"
                            && Self.lwjgl3Coordinates($0.name)?.module == module.name
                            && Self.lwjgl3Coordinates($0.name)?.version == module.version
                    })
                } else if let info = natives[key] {
                    generated.append(Self.mavenNativesLibrary(module.name, module.version, info))
                }
            }
            strategy = .lwjgl3Natives
        } else {
            // Modules of different LWJGL versions do not work together, so replace all of them
            let version = Self.fallbackLWJGL3Version
            for module in modules {
                guard let jarInfo = try await resolver.lookup(path: Self.jarPath(module.name, version)) else {
                    throw OverrideError.noArm64Natives(module: module.name, version: version)
                }
                generated.append(Self.mavenJarLibrary(module.name, version, jarInfo))
                guard withNatives.contains(module.name) else { continue }
                guard let nativesInfo = try await resolver.lookup(path: Self.nativesPath(module.name, version)) else {
                    throw OverrideError.noArm64Natives(module: module.name, version: version)
                }
                generated.append(Self.mavenNativesLibrary(module.name, version, nativesInfo))
            }
            strategy = .lwjgl3Replaced(version: version)
        }

        var libraries = nonLWJGL
        libraries.insert(contentsOf: generated, at: min(firstLWJGLIndex, libraries.count))
        return (Self.withLibraries(detail, libraries), strategy)
    }

    /// For any architecture. 1.19 and newer list the natives as a library of their own, 1.13-1.18.2 have them in the
    /// `natives` map of the module.
    static func modulesWithLinuxNatives(_ libraries: [Library]) -> Set<String> {
        Set(libraries.compactMap { library -> String? in
            guard let coordinates = lwjgl3Coordinates(library.name) else { return nil }
            let hasNatives = InstanceBuilder.linuxNativesArch(ofName: library.name) != nil
                || library.natives?["linux"] != nil || library.natives?["linux-arm64"] != nil
            return hasNatives ? coordinates.module : nil
        })
    }

    /// Drops the `natives` map, because the arm64 natives are added as a library of their own.
    private static func originalJar(of module: Module, in libraries: [Library]) -> Library? {
        libraries.first {
            guard let coordinates = lwjgl3Coordinates($0.name) else { return false }
            return coordinates.module == module.name && coordinates.version == module.version
                && coordinates.classifier == nil
        }.map { Library(name: $0.name, downloads: LibraryDownloads(artifact: $0.downloads?.artifact, classifiers: nil),
                        rules: nil, natives: nil, url: $0.url) }
    }

    static func jarPath(_ module: String, _ version: String) -> String {
        "org/lwjgl/\(module)/\(version)/\(module)-\(version).jar"
    }

    static func nativesPath(_ module: String, _ version: String) -> String {
        "org/lwjgl/\(module)/\(version)/\(module)-\(version)-natives-linux-arm64.jar"
    }

    private static func mavenJarLibrary(_ module: String, _ version: String, _ info: LWJGLArtifactInfo) -> Library {
        let path = jarPath(module, version)
        return Library(
            name: "org.lwjgl:\(module):\(version)",
            downloads: LibraryDownloads(
                artifact: LibraryArtifact(path: path, sha1: info.sha1, size: info.size, url: "\(mavenRepository)/\(path)"),
                classifiers: nil),
            rules: nil, natives: nil, url: nil)
    }

    private static func mavenNativesLibrary(_ module: String, _ version: String, _ info: LWJGLArtifactInfo) -> Library {
        let path = nativesPath(module, version)
        return Library(
            name: "org.lwjgl:\(module):\(version):natives-linux-arm64",
            downloads: LibraryDownloads(
                artifact: LibraryArtifact(path: path, sha1: info.sha1, size: info.size, url: "\(mavenRepository)/\(path)"),
                classifiers: nil),
            rules: [Rule(action: "allow", os: OSRule(name: "linux", arch: nil, version: nil), features: nil)],
            natives: nil, url: nil)
    }

    // MARK: LWJGL 2 + JInput

    /// The files, sizes and SHA-1s are the ones in Prism Launcher's metadata. The jars are Mojang's, the arm64 natives
    /// are a third-party build.
    enum LWJGL2 {
        static let version = "2.9.4-nightly-20150209"
        static let arm64Repository = "https://github.com/theofficialgman/lwjgl3-binaries-arm64/raw/lwjgl-2.9.4"

        static let lwjglJar = LibraryArtifact(
            path: "org/lwjgl/lwjgl/lwjgl/\(version)/lwjgl-\(version).jar",
            sha1: "697517568c68e78ae0b4544145af031c81082dfe", size: 1_047_168,
            url: "https://libraries.minecraft.net/org/lwjgl/lwjgl/lwjgl/\(version)/lwjgl-\(version).jar")
        static let utilJar = LibraryArtifact(
            path: "org/lwjgl/lwjgl/lwjgl_util/\(version)/lwjgl_util-\(version).jar",
            sha1: "d51a7c040a721d13efdfbd34f8b257b2df882ad0", size: 173_887,
            url: "https://libraries.minecraft.net/org/lwjgl/lwjgl/lwjgl_util/\(version)/lwjgl_util-\(version).jar")
        static let platformNativesX64 = LibraryArtifact(
            path: "org/lwjgl/lwjgl/lwjgl-platform/\(version)/lwjgl-platform-\(version)-natives-linux.jar",
            sha1: "931074f46c795d2f7b30ed6395df5715cfd7675b", size: 578_680,
            url: "https://libraries.minecraft.net/org/lwjgl/lwjgl/lwjgl-platform/\(version)/lwjgl-platform-\(version)-natives-linux.jar")
        static let platformNativesArm64 = LibraryArtifact(
            path: "org/lwjgl/lwjgl/lwjgl-platform/\(version)/lwjgl-platform-\(version)-natives-linux-arm64.jar",
            sha1: "63ac7da0f4a4785c7eadc0f8edc1e9dcc4dd08cb", size: 579_979,
            url: "\(arm64Repository)/lwjgl-platform-\(version)-natives-linux.jar")
        static let jinputNativesArm64 = LibraryArtifact(
            path: "net/java/jinput/jinput-platform/2.0.5/jinput-platform-2.0.5-natives-linux-arm64.jar",
            sha1: "42b388ccb7c63cec4e9f24f4dddef33325f8b212", size: 10_932,
            url: "\(arm64Repository)/jinput-platform-2.0.5-natives-linux.jar")
    }

    private static func patchLWJGL2(_ detail: VersionDetail) -> VersionDetail {
        var libraries: [Library] = []
        var insertedSet = false
        for library in detail.libraries {
            if isLWJGL2Library(library.name) {
                // One set replaces all the LWJGL 2 entries, the ones for macOS too
                if !insertedSet {
                    libraries.append(contentsOf: lwjgl2Set())
                    insertedSet = true
                }
            } else if library.name.hasPrefix("net.java.jinput:jinput-platform:") {
                libraries.append(withArm64Natives(library, artifact: LWJGL2.jinputNativesArm64))
            } else {
                libraries.append(library)
            }
        }
        return withLibraries(detail, libraries)
    }

    private static func lwjgl2Set() -> [Library] {
        let v = LWJGL2.version
        let platform = Library(
            name: "org.lwjgl.lwjgl:lwjgl-platform:\(v)",
            downloads: LibraryDownloads(artifact: nil, classifiers: [
                "natives-linux": LWJGL2.platformNativesX64,
                "natives-linux-arm64": LWJGL2.platformNativesArm64,
            ]),
            rules: nil,
            natives: ["linux": "natives-linux", "linux-arm64": "natives-linux-arm64"],
            url: nil)
        return [
            Library(name: "org.lwjgl.lwjgl:lwjgl:\(v)", downloads: LibraryDownloads(artifact: LWJGL2.lwjglJar, classifiers: nil),
                    rules: nil, natives: nil, url: nil),
            Library(name: "org.lwjgl.lwjgl:lwjgl_util:\(v)", downloads: LibraryDownloads(artifact: LWJGL2.utilJar, classifiers: nil),
                    rules: nil, natives: nil, url: nil),
            platform,
        ]
    }

    private static func withArm64Natives(_ library: Library, artifact: LibraryArtifact) -> Library {
        var classifiers = library.downloads?.classifiers ?? [:]
        classifiers["natives-linux-arm64"] = artifact
        var natives = library.natives ?? [:]
        natives["linux-arm64"] = "natives-linux-arm64"
        return Library(
            name: library.name,
            downloads: LibraryDownloads(artifact: library.downloads?.artifact, classifiers: classifiers),
            rules: library.rules, natives: natives, url: library.url)
    }

    // MARK: Helpers

    static func withLibraries(_ detail: VersionDetail, _ libraries: [Library]) -> VersionDetail {
        VersionDetail(
            id: detail.id, inheritsFrom: detail.inheritsFrom, type: detail.type, mainClass: detail.mainClass,
            minecraftArguments: detail.minecraftArguments, arguments: detail.arguments, libraries: libraries,
            downloads: detail.downloads, assetIndex: detail.assetIndex, assets: detail.assets,
            javaVersion: detail.javaVersion, logging: detail.logging)
    }
}

// MARK: - Artifact lookup

struct LWJGLArtifactInfo: Codable, Sendable, Equatable {
    let sha1: String
    let size: Int
}

/// Nil means that the file does not exist. If the lookup itself fails, it throws.
protocol LWJGLArtifactResolver: Sendable {
    func lookup(path: String) async throws -> LWJGLArtifactInfo?
}

/// Maven Central has a `.sha1` file next to every artifact. The size comes from a HEAD request.
struct MavenCentralResolver: LWJGLArtifactResolver {
    struct LookupError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var repository = LWJGLArm64Override.mavenRepository

    func lookup(path: String) async throws -> LWJGLArtifactInfo? {
        guard let url = URL(string: "\(repository)/\(path)"),
              let sha1URL = URL(string: "\(repository)/\(path).sha1") else {
            throw LookupError(message: "Invalid Maven path \(path)")
        }

        let (sha1Data, sha1Response) = try await URLSession.onyxSession.data(from: sha1URL)
        guard let http = sha1Response as? HTTPURLResponse else { throw LookupError(message: "No HTTP response for \(sha1URL)") }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw LookupError(message: "HTTP \(http.statusCode) for \(sha1URL)") }
        let sha1 = String(decoding: sha1Data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").first.map(String.init) ?? ""
        guard sha1.count == 40, sha1.allSatisfy(\.isHexDigit) else {
            throw LookupError(message: "Unexpected checksum for \(sha1URL)")
        }

        var head = URLRequest(url: url)
        head.httpMethod = "HEAD"
        let (_, headResponse) = try await URLSession.onyxSession.data(for: head)
        guard let headHTTP = headResponse as? HTTPURLResponse else { throw LookupError(message: "No HTTP response for \(url)") }
        if headHTTP.statusCode == 404 { return nil }
        guard headHTTP.statusCode == 200, headHTTP.expectedContentLength > 0 else {
            throw LookupError(message: "HTTP \(headHTTP.statusCode) for \(url)")
        }
        return LWJGLArtifactInfo(sha1: sha1.lowercased(), size: Int(headHTTP.expectedContentLength))
    }
}

/// Remembers found and missing artifacts in a JSON file. A failed lookup is not saved, so it is tried again next time.
actor CachedLWJGLArtifactResolver: LWJGLArtifactResolver {
    private struct Entry: Codable {
        let info: LWJGLArtifactInfo?
    }

    private static let logger = Logger(subsystem: "com.onyx.launcher", category: "LWJGLArm64Override")

    private let base: any LWJGLArtifactResolver
    private let cacheFile: URL
    private var entries: [String: Entry]?

    init(base: any LWJGLArtifactResolver, cacheFile: URL) {
        self.base = base
        self.cacheFile = cacheFile
    }

    func lookup(path: String) async throws -> LWJGLArtifactInfo? {
        var cache = loadEntries()
        if let hit = cache[path] { return hit.info }
        let info = try await base.lookup(path: path)
        cache[path] = Entry(info: info)
        entries = cache
        save(cache)
        return info
    }

    private func loadEntries() -> [String: Entry] {
        if let entries { return entries }
        var loaded: [String: Entry] = [:]
        if FileManager.default.fileExists(atPath: cacheFile.path) {
            do {
                loaded = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: cacheFile))
            } catch {
                Self.logger.error("Ignoring unreadable \(self.cacheFile.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        entries = loaded
        return loaded
    }

    private func save(_ cache: [String: Entry]) {
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(cache).write(to: cacheFile, options: .atomic)
        } catch {
            Self.logger.error("Cannot write \(self.cacheFile.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
