import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModDependencyResolver")

// MARK: - Installed index

/// What an instance already has. Only whole ids and names match: by substring, Sodium Extra would pass for Sodium.
/// CurseForge keys look like "cf-123". Mod ids are the ones declared inside the jars.
struct InstalledModIndex: Sendable {
    var modrinthProjectIds: Set<String> = []
    var curseForgeKeys: Set<String> = []
    var modIds: Set<String> = []
    /// Lowercased, without a trailing ".disabled".
    var fileNames: Set<String> = []
    /// "sodium-fabric-0.5.8+mc1.20.1.jar" -> "sodium".
    var baseNames: Set<String> = []

    /// Mods that stand in for another one: with Quilted Fabric API there is no need for Fabric API.
    static let providedAliases: [String: [String]] = [
        "quilted-fabric-api": ["fabric-api", "fabric"],
        "qsl": ["fabric-api"]
    ]

    static func normalizeId(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "-")
    }

    /// Lowercase ASCII letters and digits, without loader tags: "Sodium (Fabric)" -> "sodium".
    static func normalizedName(_ name: String) -> String {
        var value = name.lowercased()
        for tag in ["(fabric/forge)", "(forge/fabric)", "(fabric/quilt)", "(fabric)", "[fabric]", "(forge)", "[forge]",
                    "(neoforge)", "[neoforge]", "(quilt)", "[quilt]", "fabric edition", "forge edition", "neoforge edition"] {
            value = value.replacingOccurrences(of: tag, with: "")
        }
        return value.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(String.init).joined()
    }

    /// "fabric-api-0.92.0+1.20.1.jar" -> "fabricapi", "appleskin-fabric-mc1.20.1-2.5.1.jar" -> "appleskin".
    static func baseName(fromFileName fileName: String) -> String {
        var clean = ModCompatibility.enabledFileName(fileName).lowercased()
        for ext in [".jar", ".zip", ".mrpack"] where clean.hasSuffix(ext) {
            clean = String(clean.dropLast(ext.count))
        }
        for loader in ["-fabric", "-forge", "-neoforge", "-quilt", "_fabric", "_forge", "_neoforge", "_quilt", "+fabric", "+forge", "+neoforge", "+quilt"] {
            clean = clean.replacingOccurrences(of: loader, with: "")
        }
        clean = clean.replacingOccurrences(of: "[-+_]?mc?[0-9]+(\\.[0-9]+)+", with: "", options: .regularExpression)
        clean = clean.replacingOccurrences(of: "[-+_]v?[0-9]+(\\.[0-9]+)*.*$", with: "", options: .regularExpression)
        let result = normalizedName(clean)
        return result.isEmpty ? normalizedName(fileName) : result
    }

    /// A guess at the project slug: "fabric-api-0.92.0+1.20.1.jar" -> "fabric-api".
    static func slugCandidate(fromFileName fileName: String) -> String? {
        // A launcher's own jars (see `LauncherFiles`) are not on Modrinth, their name could only match another project
        guard !LauncherFiles.isOwnMod(named: fileName) else { return nil }
        var clean = ModCompatibility.enabledFileName(fileName).lowercased()
        for ext in [".jar", ".zip"] where clean.hasSuffix(ext) {
            clean = String(clean.dropLast(ext.count))
        }
        if let range = clean.range(of: "[-_+](mc)?[0-9]", options: .regularExpression) {
            clean = String(clean[..<range.lowerBound])
        }
        let slug = clean.trimmingCharacters(in: CharacterSet(charactersIn: "-_+. "))
        guard !slug.isEmpty, slug.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return slug
    }

    mutating func insert(modIds ids: Set<String>) {
        for id in ids {
            let normalized = Self.normalizeId(id)
            guard !normalized.isEmpty else { continue }
            modIds.insert(normalized)
            for alias in Self.providedAliases[normalized] ?? [] { modIds.insert(alias) }
        }
    }

    mutating func insert(fileName: String) {
        let enabled = ModCompatibility.enabledFileName(fileName).lowercased()
        fileNames.insert(enabled)
        baseNames.insert(Self.baseName(fromFileName: enabled))
    }

    mutating func merge(_ other: InstalledModIndex) {
        modrinthProjectIds.formUnion(other.modrinthProjectIds)
        curseForgeKeys.formUnion(other.curseForgeKeys)
        modIds.formUnion(other.modIds)
        fileNames.formUnion(other.fileNames)
        baseNames.formUnion(other.baseNames)
    }

    func containsFile(named name: String) -> Bool {
        fileNames.contains(ModCompatibility.enabledFileName(name).lowercased())
    }

    private func matches(slug: String?, title: String?) -> Bool {
        if let slug, !slug.isEmpty {
            if modIds.contains(Self.normalizeId(slug)) { return true }
            let normalizedSlug = Self.normalizedName(slug)
            if !normalizedSlug.isEmpty, baseNames.contains(normalizedSlug) { return true }
        }
        if let title {
            let normalizedTitle = Self.normalizedName(title)
            if !normalizedTitle.isEmpty, baseNames.contains(normalizedTitle) || modIds.contains(normalizedTitle) { return true }
        }
        return false
    }

    func containsModrinth(projectId: String?, slug: String?, title: String?) -> Bool {
        if let projectId, modrinthProjectIds.contains(projectId) { return true }
        return matches(slug: slug, title: title)
    }

    func containsCurseForge(modId: Int, slug: String?, title: String?) -> Bool {
        if curseForgeKeys.contains("cf-\(modId)") { return true }
        return matches(slug: slug, title: title)
    }
}

// MARK: - Scanning

/// Keyed by path, size and modification date, so an unchanged jar is read only once.
actor ModFileInfoCache {
    static let shared = ModFileInfoCache()

    struct Hashes: Sendable {
        let sha1: String
        let fingerprint: UInt32
    }

    private var modIdsByKey: [String: Set<String>] = [:]
    private var hashesByKey: [String: Hashes] = [:]

    func modIds(forKey key: String) -> Set<String>? { loadIfNeeded(); return modIdsByKey[key] }
    func store(modIds: Set<String>, forKey key: String) { loadIfNeeded(); modIdsByKey[key] = modIds; scheduleSave() }
    func hashes(forKey key: String) -> Hashes? { loadIfNeeded(); return hashesByKey[key] }
    func store(hashes: Hashes, forKey key: String) { loadIfNeeded(); hashesByKey[key] = hashes; scheduleSave() }

    // MARK: Disk copy
    // 200 mods are about 1 GB, too much to hash and unzip again after every start.
    // A changed jar gets a new key, its old entry is just never read again.

    private struct Stored: Codable {
        var modIds: [String: [String]] = [:]
        var sha1: [String: String] = [:]
        var fingerprint: [String: UInt32] = [:]
    }

    private static let maxStoredEntries = 5000
    private var loaded = false
    private var saveScheduled = false

    private static var storeURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(AppDataManager.defaultDirectoryName, isDirectory: true)
            .appendingPathComponent("mod-file-info.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let url = Self.storeURL, FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            let stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: url))
            for (key, ids) in stored.modIds { modIdsByKey[key] = Set(ids) }
            for (key, sha1) in stored.sha1 {
                if let fingerprint = stored.fingerprint[key] { hashesByKey[key] = Hashes(sha1: sha1, fingerprint: fingerprint) }
            }
        } catch {
            logger.warning("Mod file cache unreadable, starting empty: \(error.localizedDescription)")
        }
    }

    /// A first scan adds hundreds of entries, so wait a little and write them all at once.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            await self?.save()
        }
    }

    private func save() {
        saveScheduled = false
        guard let url = Self.storeURL else { return }
        // Entries of deleted files pile up. Past the cap, throw those out.
        if modIdsByKey.count + hashesByKey.count > Self.maxStoredEntries {
            let fm = FileManager.default
            let exists: (String) -> Bool = { key in
                fm.fileExists(atPath: String(key.split(separator: "|").first ?? ""))
            }
            modIdsByKey = modIdsByKey.filter { exists($0.key) }
            hashesByKey = hashesByKey.filter { exists($0.key) }
        }
        var stored = Stored()
        for (key, ids) in modIdsByKey { stored.modIds[key] = ids.sorted() }
        for (key, hashes) in hashesByKey {
            stored.sha1[key] = hashes.sha1
            stored.fingerprint[key] = hashes.fingerprint
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: url, options: .atomic)
        } catch {
            logger.warning("Could not save the mod file cache: \(error.localizedDescription)")
        }
    }

    nonisolated static func key(for url: URL) -> String? {
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values.fileSize ?? -1
            let date = values.contentModificationDate?.timeIntervalSince1970 ?? 0
            return "\(url.path(percentEncoded: false))|\(size)|\(date)"
        } catch {
            return nil
        }
    }

    /// Reading the jar blocks the thread, so it runs in a detached task.
    nonisolated static func modIds(of url: URL) async -> Set<String> {
        let key = Self.key(for: url)
        if let key, let cached = await shared.modIds(forKey: key) { return cached }
        let ids = await Task.detached(priority: .utility) { ModJarMetadataExtractor.modIds(inJarAt: url) }.value
        if let key { await shared.store(modIds: ids, forKey: key) }
        return ids
    }

    nonisolated static func hashes(of url: URL) async throws -> Hashes {
        let key = Self.key(for: url)
        if let key, let cached = await shared.hashes(forKey: key) { return cached }
        let hashes = try await Task.detached(priority: .utility) { () throws -> Hashes in
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return Hashes(sha1: sha1, fingerprint: ModCompatibility.curseForgeFingerprint(of: data))
        }.value
        if let key { await shared.store(hashes: hashes, forKey: key) }
        return hashes
    }
}

extension InstalledModIndex {
    static let contentFolders = ["mods", "resourcepacks", "shaderpacks", "datapacks", "saves"]

    /// Skips hidden files and partial downloads.
    static func listContent(_ folder: URL) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path(percentEncoded: false)) else { return [] }
        do {
            return try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
                .filter { !$0.lastPathComponent.hasSuffix(".part") }
        } catch {
            logger.error("Could not list \(folder.lastPathComponent): \(error.localizedDescription)")
            return []
        }
    }

    static func isModJar(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".jar") || name.hasSuffix(".jar.disabled")
    }

    /// Reads the file names of every content folder and the mod ids inside the jars.
    /// Project ids saved in `instance` count only while their file is still there.
    static func scan(minecraftDirectory: URL, instance: Instance?) async -> InstalledModIndex {
        let folders = contentFolders.map { minecraftDirectory.appendingPathComponent($0) }
        // Skip what the launcher added itself, see `LauncherFiles`
        let listing = await Task.detached(priority: .userInitiated) {
            folders.flatMap { listContent($0) }.filter { !LauncherFiles.isOwnFile($0) }
        }.value

        var index = InstalledModIndex()
        for url in listing { index.insert(fileName: url.lastPathComponent) }

        if let instance {
            for (projectId, fileName) in instance.installedModrinthFiles ?? [:] where index.containsFile(named: fileName) {
                // Instances saved by old versions have CurseForge keys ("cf-123") in this map too
                if projectId.hasPrefix("cf-") {
                    index.curseForgeKeys.insert(projectId)
                } else {
                    index.modrinthProjectIds.insert(projectId)
                }
            }
            for (key, values) in instance.installedCFMeta ?? [:] {
                if let fileName = values.first, index.containsFile(named: fileName) {
                    index.curseForgeKeys.insert(key)
                }
            }
        }

        let jars = listing.filter(isModJar)
        let ids = await withTaskGroup(of: Set<String>.self) { group in
            var all = Set<String>()
            var running = 0
            for jar in jars {
                if running >= 6, let next = await group.next() {
                    all.formUnion(next)
                    running -= 1
                }
                group.addTask { await ModFileInfoCache.modIds(of: jar) }
                running += 1
            }
            for await next in group { all.formUnion(next) }
            return all
        }
        index.insert(modIds: ids)
        return index
    }

    /// Looks the jars up by hash: sha1 on Modrinth, fingerprint on CurseForge.
    /// That way mods added by hand or by a modpack are recognised too.
    mutating func identifyMods(
        in minecraftDirectory: URL,
        modrinth: ModrinthService,
        curseForge: CurseForgeService
    ) async {
        let modsDir = minecraftDirectory.appendingPathComponent("mods")
        let jars = await Task.detached(priority: .userInitiated) {
            InstalledModIndex.listContent(modsDir).filter { InstalledModIndex.isModJar($0) && !LauncherFiles.isOwnFile($0) }
        }.value
        guard !jars.isEmpty else { return }

        var hashes: [ModFileInfoCache.Hashes] = []
        for jar in jars {
            do {
                hashes.append(try await ModFileInfoCache.hashes(of: jar))
            } catch {
                logger.error("Could not hash \(jar.lastPathComponent): \(error.localizedDescription)")
            }
        }

        do {
            let identified = try await modrinth.identifyByHashes(hashes.map(\.sha1))
            modrinthProjectIds.formUnion(identified.values.map(\.projectId))
        } catch {
            logger.error("Modrinth hash identification failed: \(error.localizedDescription)")
        }
        do {
            let identified = try await curseForge.identifyByFingerprints(hashes.map(\.fingerprint))
            curseForgeKeys.formUnion(identified.values.map { "cf-\($0.modId)" })
        } catch {
            logger.error("CurseForge fingerprint identification failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Results

enum ModSource: Equatable, Sendable {
    case modrinth
    case curseForge
    case unknown
}

struct ResolvedDependency: Identifiable, Hashable, Sendable {
    /// Modrinth project id or "cf-<modId>".
    let projectId: String
    let source: ModSource
    let name: String
    var slug: String? = nil
    let fileUrl: String
    let fileName: String
    /// Name of the mod that needs it.
    var requiredBy: String = ""
    var isOptional: Bool = false

    // Already fetched while resolving, so the caller doesn't have to ask again
    var modrinthProject: ModrinthProject? = nil
    var modrinthVersion: ModrinthVersion? = nil
    var modrinthFile: ModrinthFile? = nil

    var cfMod: CFMod? = nil
    var cfFile: CFFile? = nil

    var id: String { projectId }

    func hash(into hasher: inout Hasher) {
        hasher.combine(projectId)
    }
    static func == (lhs: ResolvedDependency, rhs: ResolvedDependency) -> Bool {
        lhs.projectId == rhs.projectId
    }
}

/// Something the user has to know: a required dependency has no file for the target,
/// or a mod declares a conflict with one that is installed or selected.
struct DependencyIssue: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case unavailable
        case incompatible
    }

    let kind: Kind
    /// The missing dependency, or the installed or selected mod that is in conflict.
    let name: String
    /// The mod that needs the dependency or declares the conflict.
    let requiredBy: String

    var id: String { "\(kind.rawValue)|\(name)|\(requiredBy)" }
}

struct DependencyResolution: Sendable {
    var required: [ResolvedDependency] = []
    var optional: [ResolvedDependency] = []
    var issues: [DependencyIssue] = []
}

/// A mod that is about to be installed and may need others.
enum DependencyRoot: Sendable {
    case modrinth(version: ModrinthVersion, name: String, slug: String?)
    case curseForge(file: CFFile, name: String, slug: String?)
}

// MARK: - Resolver

/// Walks the dependencies of the selected mods for one exact Minecraft version and loader.
///
/// Required mods are returned for install, and their own dependencies are followed. Optional ones are only offered.
/// Embedded, tool and include ones are ignored. A build pinned by `version_id` is used when it fits the target,
/// otherwise the best version of the project. Mods that are installed or selected are skipped, even if they came
/// from the other catalog (matched by slug).
@MainActor
final class ModDependencyResolver {
    static let maxDepth = 8

    private let modrinth: ModrinthService
    private let curseForge: CurseForgeService
    private let target: ModTarget
    private let installed: InstalledModIndex

    private var plannedProjectKeys = Set<String>()
    private var plannedSlugs = Set<String>()
    private var required: [String: ResolvedDependency] = [:]
    private var requiredOrder: [String] = []
    private var optional: [String: ResolvedDependency] = [:]
    private var optionalOrder: [String] = []
    private var issues: [DependencyIssue] = []
    private var issueIds = Set<String>()
    private var visitedNodes = Set<String>()

    private var projectCache: [String: ModrinthProjectDetail] = [:]
    private var missingProjects = Set<String>()
    private var versionCache: [String: ModrinthVersion] = [:]
    private var cfModCache: [Int: CFMod] = [:]

    init(modrinth: ModrinthService, curseForge: CurseForgeService, target: ModTarget, installed: InstalledModIndex) {
        self.modrinth = modrinth
        self.curseForge = curseForge
        self.target = target.with(kind: .mod)
        self.installed = installed
    }

    func resolve(_ roots: [DependencyRoot]) async -> DependencyResolution {
        // Selected mods count as present, otherwise they would pull each other in again
        for root in roots {
            switch root {
            case .modrinth(let version, _, let slug):
                plannedProjectKeys.insert(version.projectId)
                if let slug { plannedSlugs.insert(InstalledModIndex.normalizeId(slug)) }
            case .curseForge(let file, _, let slug):
                plannedProjectKeys.insert("cf-\(file.modId)")
                if let slug { plannedSlugs.insert(InstalledModIndex.normalizeId(slug)) }
            }
        }

        var queue: [(DependencyRoot, Int)] = roots.map { ($0, 0) }
        while !queue.isEmpty {
            let (node, depth) = queue.removeFirst()
            guard depth < Self.maxDepth else {
                logger.error("Dependency depth limit reached")
                continue
            }
            switch node {
            case .modrinth(let version, let name, _):
                guard visitedNodes.insert("mr:\(version.id)").inserted else { continue }
                queue += await processModrinth(version: version, requiredBy: name).map { ($0, depth + 1) }
            case .curseForge(let file, let name, _):
                guard visitedNodes.insert("cf:\(file.id)").inserted else { continue }
                queue += await processCurseForge(file: file, requiredBy: name).map { ($0, depth + 1) }
            }
            if Task.isCancelled { break }
        }

        var result = DependencyResolution()
        result.required = requiredOrder.compactMap { required[$0] }
        let requiredSlugs = Set(required.values.compactMap { $0.slug.map(InstalledModIndex.normalizeId) })
        result.optional = optionalOrder.compactMap { optional[$0] }.filter { dependency in
            required[dependency.projectId] == nil
                && !(dependency.slug.map { requiredSlugs.contains(InstalledModIndex.normalizeId($0)) } ?? false)
        }
        result.issues = issues
        return result
    }

    // MARK: Modrinth

    private func processModrinth(version: ModrinthVersion, requiredBy: String) async -> [DependencyRoot] {
        let dependencies = (version.dependencies ?? []).filter {
            let kind = ModCompatibility.dependencyKind(modrinth: $0.dependencyType)
            return kind == .required || kind == .optional || kind == .incompatible
        }
        guard !dependencies.isEmpty else { return [] }

        await prefetchVersions(dependencies.compactMap(\.versionId))
        let projectIds = dependencies.compactMap { $0.projectId ?? $0.versionId.flatMap { versionCache[$0]?.projectId } }
        await prefetchProjects(projectIds)

        var next: [DependencyRoot] = []
        for dependency in dependencies {
            let kind = ModCompatibility.dependencyKind(modrinth: dependency.dependencyType)
            if kind == .incompatible {
                reportModrinthIncompatibility(dependency, declaredBy: requiredBy)
            } else if let root = await resolveModrinthDependency(dependency, kind: kind, requiredBy: requiredBy) {
                next.append(root)
            }
        }
        return next
    }

    private func reportModrinthIncompatibility(_ dependency: ModrinthDependency, declaredBy: String) {
        guard let projectId = dependency.projectId ?? dependency.versionId.flatMap({ versionCache[$0]?.projectId }) else { return }
        let project = projectCache[projectId]
        let present = plannedProjectKeys.contains(projectId)
            || installed.containsModrinth(projectId: projectId, slug: project?.slug, title: project?.title)
            || (project.map { plannedSlugs.contains(InstalledModIndex.normalizeId($0.slug)) } ?? false)
        if present {
            addIssue(DependencyIssue(kind: .incompatible, name: project?.title ?? projectId, requiredBy: declaredBy))
        }
    }

    private func resolveModrinthDependency(_ dependency: ModrinthDependency, kind: ModDependencyKind, requiredBy: String) async -> DependencyRoot? {
        let pinned = dependency.versionId.flatMap { versionCache[$0] }
        var projectId = dependency.projectId ?? pinned?.projectId

        if projectId == nil, let fileName = dependency.fileName {
            if installed.containsFile(named: fileName) { return nil }
            projectId = await lookupProjectId(forFileName: fileName)
            if projectId == nil {
                if kind == .required {
                    addIssue(DependencyIssue(kind: .unavailable, name: fileName, requiredBy: requiredBy))
                }
                return nil
            }
        }
        guard let projectId else { return nil }
        if plannedProjectKeys.contains(projectId) || (kind == .optional && optional[projectId] != nil) { return nil }

        if projectCache[projectId] == nil, !missingProjects.contains(projectId) {
            await prefetchProjects([projectId])
        }
        let project = projectCache[projectId]
        if installed.containsModrinth(projectId: projectId, slug: project?.slug, title: project?.title) { return nil }
        if let slug = project?.slug, plannedSlugs.contains(InstalledModIndex.normalizeId(slug)) { return nil }

        let projectKind = project?.projectType.flatMap(ModrinthProjectType.init(rawValue:)).map(ModContentKind.init(modrinthType:)) ?? .mod
        let dependencyTarget = target.with(kind: projectKind)

        var chosen: ModrinthVersion?
        if let pinned, pinned.projectId == projectId, ModCompatibility.isCompatible(pinned, target: dependencyTarget) {
            chosen = pinned
        } else {
            do {
                chosen = try await modrinth.compatibleVersions(projectId: projectId, target: dependencyTarget).first
            } catch {
                logger.error("Versions of dependency \(projectId) failed: \(error.localizedDescription)")
            }
        }

        let name = project?.title ?? projectId
        guard let version = chosen, let file = ModCompatibility.primaryFile(of: version) else {
            if kind == .required {
                addIssue(DependencyIssue(kind: .unavailable, name: name, requiredBy: requiredBy))
            }
            return nil
        }

        let resolved = ResolvedDependency(
            projectId: projectId,
            source: .modrinth,
            name: name,
            slug: project?.slug,
            fileUrl: file.url,
            fileName: file.filename,
            requiredBy: requiredBy,
            isOptional: kind == .optional,
            modrinthProject: project.map(ModrinthProject.init(detail:)),
            modrinthVersion: version,
            modrinthFile: file
        )

        if kind == .required {
            markPlanned(key: projectId, slug: project?.slug)
            required[projectId] = resolved
            requiredOrder.append(projectId)
            return .modrinth(version: version, name: name, slug: project?.slug)
        }
        if optional[projectId] == nil {
            optional[projectId] = resolved
            optionalOrder.append(projectId)
        }
        return nil
    }

    /// Some dependencies only name a file. Guess the slug from it and accept nothing but an exact match.
    private func lookupProjectId(forFileName fileName: String) async -> String? {
        guard let slug = InstalledModIndex.slugCandidate(fromFileName: fileName) else { return nil }
        do {
            guard let project = try await modrinth.fetchProject(slugOrId: slug), project.slug.lowercased() == slug else { return nil }
            projectCache[project.id] = project
            return project.id
        } catch {
            logger.error("Lookup of \(fileName) failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: CurseForge

    private func processCurseForge(file: CFFile, requiredBy: String) async -> [DependencyRoot] {
        let dependencies = (file.dependencies ?? []).filter {
            let kind = ModCompatibility.dependencyKind(curseForge: $0.relationType)
            return kind == .required || kind == .optional || kind == .incompatible
        }
        guard !dependencies.isEmpty else { return [] }

        let missing = dependencies.map(\.modId).filter { cfModCache[$0] == nil }
        if !missing.isEmpty {
            do {
                for mod in try await curseForge.fetchMods(modIds: missing) { cfModCache[mod.id] = mod }
            } catch {
                logger.error("CurseForge dependency details failed: \(error.localizedDescription)")
            }
        }

        var next: [DependencyRoot] = []
        for dependency in dependencies {
            let kind = ModCompatibility.dependencyKind(curseForge: dependency.relationType)
            let key = "cf-\(dependency.modId)"
            let mod = cfModCache[dependency.modId]
            let present = plannedProjectKeys.contains(key)
                || installed.containsCurseForge(modId: dependency.modId, slug: mod?.slug, title: mod?.name)
                || (mod.map { plannedSlugs.contains(InstalledModIndex.normalizeId($0.slug)) } ?? false)

            if kind == .incompatible {
                if present {
                    addIssue(DependencyIssue(kind: .incompatible, name: mod?.name ?? key, requiredBy: requiredBy))
                }
                continue
            }
            if present || (kind == .optional && optional[key] != nil) { continue }
            if let root = await resolveCurseForgeDependency(modId: dependency.modId, mod: mod, kind: kind, requiredBy: requiredBy) {
                next.append(root)
            }
        }
        return next
    }

    private func resolveCurseForgeDependency(modId: Int, mod: CFMod?, kind: ModDependencyKind, requiredBy: String) async -> DependencyRoot? {
        let key = "cf-\(modId)"
        let name = mod?.name ?? key
        let dependencyTarget = target.with(kind: ModContentKind(category: BrowserCategory.from(cfClassId: mod?.classId)))

        var file: CFFile?
        do {
            file = try await curseForge.findCompatibleFile(modId: modId, target: dependencyTarget)
        } catch {
            logger.error("Files of CurseForge dependency \(modId) failed: \(error.localizedDescription)")
        }

        // The author doesn't allow third-party downloads, so look for the same project on Modrinth
        if let found = file, found.downloadUrl == nil || mod?.allowModDistribution == false {
            file = nil
        }
        if let file, let url = CurseForgeService.downloadURL(for: file) {
            let resolved = ResolvedDependency(
                projectId: key,
                source: .curseForge,
                name: name,
                slug: mod?.slug,
                fileUrl: url.absoluteString,
                fileName: file.fileName,
                requiredBy: requiredBy,
                isOptional: kind == .optional,
                cfMod: mod,
                cfFile: file
            )
            if kind == .required {
                markPlanned(key: key, slug: mod?.slug)
                required[key] = resolved
                requiredOrder.append(key)
                return .curseForge(file: file, name: name, slug: mod?.slug)
            }
            optional[key] = resolved
            optionalOrder.append(key)
            return nil
        }

        if let mod {
            let twin = await modrinthTwin(of: mod, kind: kind, requiredBy: requiredBy)
            // If the twin has no fitting version, resolving it has already reported that
            if twin.found { return twin.root }
        }
        if kind == .required {
            addIssue(DependencyIssue(kind: .unavailable, name: name, requiredBy: requiredBy))
        }
        return nil
    }

    /// The same project on Modrinth. The name must match too, the slug can belong to somebody else's mod there.
    private func modrinthTwin(of mod: CFMod, kind: ModDependencyKind, requiredBy: String) async -> (found: Bool, root: DependencyRoot?) {
        let project: ModrinthProjectDetail
        do {
            guard let found = try await modrinth.fetchProject(slugOrId: mod.slug),
                  found.slug.lowercased() == mod.slug.lowercased(),
                  InstalledModIndex.normalizedName(found.title) == InstalledModIndex.normalizedName(mod.name) else {
                return (false, nil)
            }
            project = found
        } catch {
            logger.error("Modrinth lookup of \(mod.slug) failed: \(error.localizedDescription)")
            return (false, nil)
        }
        projectCache[project.id] = project
        let dependency = ModrinthDependency(versionId: nil, projectId: project.id, fileName: nil, dependencyType: kind == .required ? "required" : "optional")
        return (true, await resolveModrinthDependency(dependency, kind: kind, requiredBy: requiredBy))
    }

    // MARK: Helpers

    private func markPlanned(key: String, slug: String?) {
        plannedProjectKeys.insert(key)
        if let slug { plannedSlugs.insert(InstalledModIndex.normalizeId(slug)) }
    }

    private func addIssue(_ issue: DependencyIssue) {
        if issueIds.insert(issue.id).inserted {
            issues.append(issue)
        }
    }

    private func prefetchVersions(_ ids: [String]) async {
        let missing = Array(Set(ids.filter { versionCache[$0] == nil }))
        guard !missing.isEmpty else { return }
        do {
            for version in try await modrinth.fetchVersions(ids: missing) { versionCache[version.id] = version }
        } catch {
            logger.error("Pinned dependency versions failed: \(error.localizedDescription)")
        }
    }

    private func prefetchProjects(_ ids: [String]) async {
        let missing = Array(Set(ids.filter { projectCache[$0] == nil && !missingProjects.contains($0) }))
        guard !missing.isEmpty else { return }
        do {
            let projects = try await modrinth.fetchProjects(ids: missing)
            for project in projects {
                projectCache[project.id] = project
                projectCache[project.slug] = project
            }
            let found = Set(projects.flatMap { [$0.id, $0.slug] })
            missingProjects.formUnion(missing.filter { !found.contains($0) })
        } catch {
            logger.error("Dependency project details failed: \(error.localizedDescription)")
        }
    }
}
