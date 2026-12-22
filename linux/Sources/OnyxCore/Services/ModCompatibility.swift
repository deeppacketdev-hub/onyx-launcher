import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// MARK: - Target

/// What a file is. Mods, modpacks and data packs have loader rules, the rest fit any loader.
enum ModContentKind: String, Sendable, CaseIterable {
    case mod
    case modpack
    case resourcePack
    case shader
    case dataPack
    case world

    init(modrinthType: ModrinthProjectType) {
        switch modrinthType {
        case .mod, .server: self = .mod
        case .modpack: self = .modpack
        case .resourcepack: self = .resourcePack
        case .shader: self = .shader
        case .datapack: self = .dataPack
        }
    }

    init(category: BrowserCategory) {
        switch category {
        case .mods: self = .mod
        case .modpacks: self = .modpack
        case .resourcePacks: self = .resourcePack
        case .shaders: self = .shader
        case .worlds: self = .world
        case .dataPacks: self = .dataPack
        }
    }
}

/// What a file has to match to go into an instance.
struct ModTarget: Sendable, Hashable {
    let gameVersion: String
    let loader: ModLoaderType?
    let kind: ModContentKind

    init(gameVersion: String, loader: ModLoaderType?, kind: ModContentKind = .mod) {
        self.gameVersion = gameVersion
        self.loader = loader
        self.kind = kind
    }

    init(instance: Instance, kind: ModContentKind = .mod) {
        self.init(gameVersion: instance.minecraftVersion, loader: instance.modLoader, kind: kind)
    }

    func with(kind: ModContentKind) -> ModTarget {
        ModTarget(gameVersion: gameVersion, loader: loader, kind: kind)
    }
}

/// Covers both Modrinth's `dependency_type` and CurseForge's `relationType`.
enum ModDependencyKind: Sendable, Equatable {
    case required
    case optional
    case incompatible
    case embedded
    case tool
    case include
    case unknown
}

// MARK: - Rules

/// Decides whether a Modrinth version or a CurseForge file fits an instance.
///
/// The file must list the exact Minecraft version: "26.1.2" doesn't fit 26.1, "1.21.10" doesn't fit 1.21.1.
/// Mods and modpacks must also match the loader. Quilt instances take Fabric files too.
enum ModCompatibility {

    // MARK: Game versions

    static func normalizedGameVersion(_ version: String) -> String {
        version.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func supportsGameVersion(_ gameVersions: [String], target gameVersion: String) -> Bool {
        let wanted = normalizedGameVersion(gameVersion)
        guard !wanted.isEmpty else { return false }
        return gameVersions.contains { normalizedGameVersion($0) == wanted }
    }

    // MARK: Loaders

    /// Modrinth loader names that fit the target, or nil when the loader doesn't matter.
    static func acceptedModrinthLoaders(for target: ModTarget) -> Set<String>? {
        switch target.kind {
        case .mod, .modpack:
            guard let loader = target.loader else { return nil }
            return acceptedLoaderNames(for: loader)
        case .dataPack:
            // A data pack project can also publish mod jars (fabric, forge).
            // Only the zip belongs in a datapacks folder.
            return ["datapack"]
        case .resourcePack, .shader, .world:
            return nil
        }
    }

    static func acceptedLoaderNames(for loader: ModLoaderType) -> Set<String> {
        switch loader {
        case .quilt: return ["quilt", "fabric"]
        case .fabric: return ["fabric"]
        case .forge: return ["forge"]
        case .neoforge: return ["neoforge"]
        }
    }

    /// Value for the `loaders` parameter of the Modrinth API.
    static func modrinthLoaderQuery(for target: ModTarget) -> [String]? {
        acceptedModrinthLoaders(for: target).map { $0.sorted() }
    }

    // MARK: Modrinth

    static func isCompatible(_ version: ModrinthVersion, target: ModTarget) -> Bool {
        guard supportsGameVersion(version.gameVersions, target: target.gameVersion) else { return false }
        guard version.files.contains(where: { safeFileName($0.filename) != nil }) else { return false }
        guard let accepted = acceptedModrinthLoaders(for: target) else { return true }
        return version.loaders.contains { accepted.contains($0.lowercased()) }
    }

    /// 0 is a release or no type at all, 1 a beta or an unknown type, 2 an alpha.
    static func releaseRank(modrinthType type: String?) -> Int {
        switch type?.lowercased() {
        case nil, "release": return 0
        case "beta": return 1
        case "alpha": return 2
        default: return 1
        }
    }

    /// Only the compatible ones: releases, then betas, then alphas, each group newest first.
    static func rankedModrinthVersions(_ versions: [ModrinthVersion], target: ModTarget) -> [ModrinthVersion] {
        versions
            .filter { isCompatible($0, target: target) }
            .sorted { lhs, rhs in
                let l = releaseRank(modrinthType: lhs.versionType)
                let r = releaseRank(modrinthType: rhs.versionType)
                if l != r { return l < r }
                return lhs.datePublished > rhs.datePublished
            }
    }

    /// Skips a version that pins a required dependency to a build for another Minecraft version, if there is a choice.
    /// Iris 1.11.4 is tagged for 26.1 but pins Sodium "mc26.1.2-0.9.2", which exists only for 26.1.2.
    /// Iris 1.10.9 pins a Sodium for 26.1, so that is the one that works there.
    static func bestModrinthVersion(
        _ versions: [ModrinthVersion],
        target: ModTarget,
        pinnedVersions: [String: ModrinthVersion] = [:]
    ) -> ModrinthVersion? {
        let ranked = rankedModrinthVersions(versions, target: target)
        return ranked.first { pinnedDependenciesAreCompatible($0, target: target, pinnedVersions: pinnedVersions) } ?? ranked.first
    }

    /// The pick of `bestModrinthVersion` first, then the other compatible versions by rank.
    static func orderedForSelection(
        _ versions: [ModrinthVersion],
        target: ModTarget,
        pinnedVersions: [String: ModrinthVersion]
    ) -> [ModrinthVersion] {
        var ranked = rankedModrinthVersions(versions, target: target)
        if let best = ranked.firstIndex(where: { pinnedDependenciesAreCompatible($0, target: target, pinnedVersions: pinnedVersions) }), best > 0 {
            let chosen = ranked.remove(at: best)
            ranked.insert(chosen, at: 0)
        }
        return ranked
    }

    /// A pin that is missing from `pinnedVersions` doesn't count against the version.
    static func pinnedDependenciesAreCompatible(
        _ version: ModrinthVersion,
        target: ModTarget,
        pinnedVersions: [String: ModrinthVersion]
    ) -> Bool {
        let dependencyTarget = target.with(kind: .mod)
        for dependency in version.dependencies ?? [] where dependencyKind(modrinth: dependency.dependencyType) == .required {
            guard let versionId = dependency.versionId, let pinned = pinnedVersions[versionId] else { continue }
            if !isCompatible(pinned, target: dependencyTarget) { return false }
        }
        return true
    }

    /// Collected up front, so all pinned versions can be fetched in one request.
    static func pinnedRequiredVersionIds(of versions: [ModrinthVersion]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for version in versions {
            for dependency in version.dependencies ?? [] where dependencyKind(modrinth: dependency.dependencyType) == .required {
                if let id = dependency.versionId, seen.insert(id).inserted {
                    result.append(id)
                }
            }
        }
        return result
    }

    static func primaryFile(of version: ModrinthVersion) -> ModrinthFile? {
        let safe = version.files.filter { safeFileName($0.filename) != nil }
        return safe.first(where: \.primary) ?? safe.first
    }

    // MARK: CurseForge

    static let cfLoaderNames: [String: ModLoaderType] = [
        "forge": .forge,
        "fabric": .fabric,
        "quilt": .quilt,
        "neoforge": .neoforge
    ]

    /// CurseForge mixes Minecraft versions, loaders and environments in one `gameVersions` list.
    static func cfLoaders(of gameVersions: [String]) -> Set<ModLoaderType> {
        Set(gameVersions.compactMap { cfLoaderNames[normalizedGameVersion($0)] })
    }

    /// Keeps what looks like a version number ("1.20.1", "26.1", "1.21-Snapshot").
    /// Loader names, "Client", "Server" and "Java 21" are dropped.
    static func cfMinecraftVersions(of gameVersions: [String]) -> [String] {
        gameVersions.filter { entry in
            let value = normalizedGameVersion(entry)
            guard let first = value.first, first.isNumber else { return false }
            return value.contains(".")
        }
    }

    static func isCompatible(_ file: CFFile, target: ModTarget) -> Bool {
        guard file.isAvailable != false else { return false }
        guard file.isServerPack != true else { return false }
        guard safeFileName(file.fileName) != nil else { return false }
        guard supportsGameVersion(file.gameVersions, target: target.gameVersion) else { return false }
        guard let loader = target.loader else { return true }
        let declared = cfLoaders(of: file.gameVersions)
        let accepted = Set(acceptedLoaderNames(for: loader).compactMap { cfLoaderNames[$0] })
        switch target.kind {
        case .mod:
            // Old CurseForge files have no loader tag. By convention those are Forge mods.
            if declared.isEmpty { return loader == .forge }
            return !declared.isDisjoint(with: accepted)
        case .modpack:
            if declared.isEmpty { return true }
            return !declared.isDisjoint(with: accepted)
        case .resourcePack, .shader, .dataPack, .world:
            return true
        }
    }

    /// CurseForge counts from one: 1 release, 2 beta, 3 alpha. The ranks are the same as for Modrinth.
    static func releaseRank(curseForgeType type: Int?) -> Int {
        switch type {
        case nil, 1: return 0
        case 2: return 1
        case 3: return 2
        default: return 1
        }
    }

    static func rankedCFFiles(_ files: [CFFile], target: ModTarget) -> [CFFile] {
        files
            .filter { isCompatible($0, target: target) }
            .sorted { lhs, rhs in
                let l = releaseRank(curseForgeType: lhs.releaseType)
                let r = releaseRank(curseForgeType: rhs.releaseType)
                if l != r { return l < r }
                if lhs.fileDate != rhs.fileDate { return lhs.fileDate > rhs.fileDate }
                return lhs.id > rhs.id
            }
    }

    static func bestCFFile(_ files: [CFFile], target: ModTarget) -> CFFile? {
        rankedCFFiles(files, target: target).first
    }

    /// Value for the `modLoaderType` parameter of the CurseForge API.
    static func cfLoaderId(for loader: ModLoaderType) -> Int {
        switch loader {
        case .forge: return 1
        case .fabric: return 4
        case .quilt: return 5
        case .neoforge: return 6
        }
    }

    /// The CDN splits the id into two integers without zero padding: 4567089 -> files/4567/89/<name>.
    static func curseForgeCDNURL(fileId: Int, fileName: String) -> URL? {
        guard fileId >= 1000, let safe = safeFileName(fileName) else { return nil }
        let encoded = safe.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? safe
        return URL(string: "https://edge.forgecdn.net/files/\(fileId / 1000)/\(fileId % 1000)/\(encoded)")
    }

    // MARK: Dependencies

    static func dependencyKind(modrinth type: String) -> ModDependencyKind {
        switch type.lowercased() {
        case "required": return .required
        case "optional": return .optional
        case "incompatible": return .incompatible
        case "embedded": return .embedded
        default: return .unknown
        }
    }

    static func dependencyKind(curseForge relationType: Int) -> ModDependencyKind {
        switch relationType {
        case 1: return .embedded
        case 2: return .optional
        case 3: return .required
        case 4: return .tool
        case 5: return .incompatible
        case 6: return .include
        default: return .unknown
        }
    }

    // MARK: File names and paths

    /// The name comes from a server, so it must not leave the folder or create a hidden file.
    /// Nil when it is not safe to use.
    static func safeFileName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 255 else { return nil }
        guard !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"), !name.contains(":") else { return nil }
        guard !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        return name
    }

    /// For paths from an archive or a pack index, like "mods/x.jar". Nil when the path could escape its base folder.
    static func safeRelativePath(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.hasPrefix("~"), !raw.contains("\\") else { return nil }
        guard !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
        let components = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else { return nil }
        for component in components {
            if component.isEmpty || component == "." || component == ".." { return nil }
            if component.contains(":") { return nil }
        }
        return components.joined(separator: "/")
    }

    /// Also true for `base` itself. Both paths are standardized first, so ".." can't get around it.
    static func isContained(_ child: URL, in base: URL) -> Bool {
        let basePath = base.standardizedFileURL.path(percentEncoded: false)
        let childPath = child.standardizedFileURL.path(percentEncoded: false)
        let normalizedBase = basePath.hasSuffix("/") ? basePath : basePath + "/"
        return childPath == basePath || childPath.hasPrefix(normalizedBase)
    }

    /// Nil when the path is unsafe or ends up outside `base`.
    static func resolve(relativePath: String, in base: URL) -> URL? {
        guard let safe = safeRelativePath(relativePath) else { return nil }
        let url = base.appendingPathComponent(safe)
        return isContained(url, in: base) ? url : nil
    }

    /// Cuts ".disabled" only at the end, never in the middle of a name.
    static func enabledFileName(_ name: String) -> String {
        name.lowercased().hasSuffix(".disabled") ? String(name.dropLast(".disabled".count)) : name
    }

    // MARK: Hashes

    static func sha1Hex(of url: URL) throws -> String {
        var hasher = Insecure.SHA1()
        try stream(url) { hasher.update(data: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha512Hex(of url: URL) throws -> String {
        var hasher = SHA512()
        try stream(url) { hasher.update(data: $0) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func stream(_ url: URL, _ body: (Data) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            do { try handle.close() } catch { /* opened for reading, nothing to lose */ }
        }
        while let chunk = try handle.read(upToCount: 1 << 16), !chunk.isEmpty {
            body(chunk)
        }
    }

    /// Checks only what is given. With a sha512 the sha1 is not looked at.
    static func verify(fileAt url: URL, sha1: String?, sha512: String?, size: Int?) throws -> Bool {
        if let size, size > 0 {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            if let actual = attributes[.size] as? NSNumber, actual.intValue != size { return false }
        }
        if let sha512, !sha512.isEmpty {
            return try sha512Hex(of: url) == sha512.lowercased()
        }
        if let sha1, !sha1.isEmpty {
            return try sha1Hex(of: url) == sha1.lowercased()
        }
        return true
    }

    /// MurmurHash2 with seed 1 over the bytes without whitespace (tab, LF, CR and space).
    static func curseForgeFingerprint(of data: Data) -> UInt32 {
        let filtered = data.filter { $0 != 9 && $0 != 10 && $0 != 13 && $0 != 32 }
        return murmurHash2(Array(filtered), seed: 1)
    }

    static func murmurHash2(_ bytes: [UInt8], seed: UInt32) -> UInt32 {
        let m: UInt32 = 0x5bd1e995
        let r: UInt32 = 24
        var h: UInt32 = seed ^ UInt32(truncatingIfNeeded: bytes.count)
        var index = 0
        while bytes.count - index >= 4 {
            var k = UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16 | UInt32(bytes[index + 3]) << 24
            k = k &* m
            k ^= k >> r
            k = k &* m
            h = h &* m
            h ^= k
            index += 4
        }
        let remaining = bytes.count - index
        if remaining == 3 { h ^= UInt32(bytes[index + 2]) << 16 }
        if remaining >= 2 { h ^= UInt32(bytes[index + 1]) << 8 }
        if remaining >= 1 {
            h ^= UInt32(bytes[index])
            h = h &* m
        }
        h ^= h >> 13
        h = h &* m
        h ^= h >> 15
        return h
    }

    // MARK: Retries

    /// Seconds to wait before the next attempt, or nil when a retry makes no sense.
    /// `Retry-After` is honoured up to 30 seconds.
    static func retryDelay(statusCode: Int, retryAfter: String?, attempt: Int) -> Double? {
        guard [429, 502, 503, 504].contains(statusCode) else { return nil }
        if let retryAfter, let seconds = Double(retryAfter.trimmingCharacters(in: .whitespaces)), seconds >= 0 {
            return min(seconds, 30)
        }
        return min(pow(2.0, Double(attempt)), 8)
    }
}
