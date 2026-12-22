import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let packsLogger = Logger(subsystem: "com.onyx.launcher", category: "HorizonResourcePacks")

/// A Modrinth resource pack Onyx installed into Horizon's `resourcepacks/`.
struct HorizonResourcePack: Codable, Sendable, Equatable, Identifiable {
    let projectID: String
    let slug: String
    let title: String
    let author: String?
    let versionID: String
    let versionNumber: String
    let fileName: String
    let iconURL: String?

    var id: String { projectID }
}

enum HorizonPackError: Error, Equatable, Sendable {
    case modrinth(String)
    case noVersion
    case checksum
    case download(String)
    case inTheWay
    case files(String)
    case notReady

    var localizationKey: String {
        switch self {
        case .modrinth: return "horizon_rp_error_modrinth"
        case .noVersion: return "horizon_mods_error_no_version"
        case .checksum: return "horizon_mods_error_checksum"
        case .download: return "horizon_rp_error_download"
        case .inTheWay: return "horizon_mods_error_in_the_way"
        case .files: return "horizon_mods_error_files"
        case .notReady: return "horizon_mods_error_not_ready"
        }
    }
}

/// The `resourcePacks:[...]` line of `options.txt` in vanilla's format: a JSON array of pack ids, `vanilla` first.
/// A pack in `resourcepacks/` is `file/<name>`. Later packs are drawn over earlier ones.
enum HorizonPackOptions {
    static let key = "resourcePacks"

    static func packs(in text: String) -> [String] {
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) where line.hasPrefix(key + ":") {
            do {
                return try JSONDecoder().decode([String].self, from: Data(line.dropFirst(key.count + 1).utf8))
            } catch {
                packsLogger.error("options.txt has a resourcePacks line Onyx can't read: \(error.localizedDescription)")
                return []
            }
        }
        return []
    }

    /// File names of the `file/` packs that are on.
    static func enabledFiles(in text: String) -> Set<String> {
        Set(packs(in: text).compactMap { $0.hasPrefix("file/") ? String($0.dropFirst(5)) : nil })
    }

    /// Turning a pack on puts it on top of the others. Every other line of `text` stays.
    static func setting(_ text: String, fileName: String, on: Bool) -> String {
        let id = "file/" + fileName
        var packs = packs(in: text)
        packs.removeAll { $0 == id }
        if !packs.contains("vanilla") { packs.insert("vanilla", at: 0) }
        if on { packs.append(id) }
        let line = key + ":" + encode(packs)

        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.hasPrefix(key + ":") }) {
            lines[index] = line
        } else if let last = lines.last, last.isEmpty {
            lines.insert(line, at: lines.count - 1)
        } else {
            lines.append(line)
        }
        var result = lines.joined(separator: "\n")
        if !result.hasSuffix("\n") { result += "\n" }
        return result
    }

    static func encode(_ packs: [String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(packs), as: UTF8.self)
        } catch {
            packsLogger.error("Could not encode the resource pack list: \(error.localizedDescription)")
            return "[\"vanilla\"]"
        }
    }
}

/// Java Edition resource packs from Modrinth, for the Minecraft version Horizon plays. Installs them into its
/// `resourcepacks/` after checking Modrinth's checksum, and turns them on or off in its `options.txt`. The game
/// rewrites that file when it quits, so it is only edited while the game isn't running.
@MainActor
@Observable
final class HorizonResourcePacksService {
    // MARK: Dependencies

    var appData: AppDataManager?
    var horizon: HorizonService?

    // MARK: State

    private(set) var results: [ModrinthProject] = []
    private(set) var isSearching = false
    private(set) var searchFailed = false
    private(set) var installed: [HorizonResourcePack] = []
    private(set) var enabledFiles: Set<String> = []
    private(set) var working: Set<String> = []
    private(set) var lastError: HorizonPackError?
    private(set) var lastErrorProject: String?

    @ObservationIgnored private var searchGeneration = 0

    private var recordFile: URL? { horizon?.rootDirectory?.appendingPathComponent("onyx-resourcepacks.json") }
    private var packsFolder: URL? { horizon?.gameDirectory?.appendingPathComponent("resourcepacks") }
    private var optionsFile: URL? { horizon?.gameDirectory?.appendingPathComponent("options.txt") }

    func installedPack(_ projectID: String) -> HorizonResourcePack? {
        installed.first { $0.projectID == projectID }
    }

    func isEnabled(_ pack: HorizonResourcePack) -> Bool { enabledFiles.contains(pack.fileName) }

    func dismissError() {
        lastError = nil
        lastErrorProject = nil
    }

    // MARK: Search

    /// Packs for Horizon's Minecraft version: the most downloaded ones, or the best matches for `query`.
    func search(_ query: String) async {
        guard let version = horizon?.minecraftVersion,
              var components = URLComponents(string: "\(ModrinthService.baseURL)/search") else {
            results = []
            return
        }
        searchGeneration += 1
        let generation = searchGeneration
        isSearching = true
        defer { if generation == searchGeneration { isSearching = false } }

        let facets = ModrinthService.searchFacets(projectType: .resourcepack, gameVersion: version, loader: nil, categoryTag: nil, categoryTags: nil)
        var items = [
            URLQueryItem(name: "facets", value: Self.json(facets)),
            URLQueryItem(name: "limit", value: "30"),
            URLQueryItem(name: "index", value: query.isEmpty ? "downloads" : "relevance"),
        ]
        if !query.isEmpty { items.append(URLQueryItem(name: "query", value: query)) }
        components.queryItems = items
        guard let url = components.url else { return }
        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let found = try await ModHTTP.json(ModrinthSearchResult.self, for: request)
            guard generation == searchGeneration else { return }
            results = found.hits
            searchFailed = false
        } catch {
            guard generation == searchGeneration, !Task.isCancelled else { return }
            packsLogger.error("Modrinth resource pack search failed: \(error.localizedDescription)")
            searchFailed = true
        }
    }

    // MARK: Install, remove, turn on and off

    func install(_ project: ModrinthProject) async {
        guard !working.contains(project.projectId) else { return }
        working.insert(project.projectId)
        defer { working.remove(project.projectId) }
        dismissError()
        do {
            try await installChecked(project)
        } catch let error as HorizonPackError {
            record(error, project: project.projectId)
        } catch {
            record(.files(error.localizedDescription), project: project.projectId)
        }
    }

    private func installChecked(_ project: ModrinthProject) async throws {
        guard horizon?.isInstalled == true, let version = horizon?.minecraftVersion, let folder = packsFolder else {
            throw HorizonPackError.notReady
        }
        let chosen = try await newestVersion(of: project.projectId, for: version)
        guard let file = chosen.files.first(where: \.primary) ?? chosen.files.first,
              file.filename.lowercased().hasSuffix(".zip"),
              let url = URL(string: file.url), url.scheme == "https" else {
            throw HorizonPackError.noVersion
        }
        guard !(file.hashes.sha512 ?? "").isEmpty || !(file.hashes.sha1 ?? "").isEmpty else {
            throw HorizonPackError.download("Modrinth lists no checksum for \(file.filename)")
        }

        let previous = installedPack(project.projectId)
        guard let fileName = ModCompatibility.safeFileName(file.filename) else { throw HorizonPackError.noVersion }
        let destination = folder.appendingPathComponent(fileName)
        // Only this project's own earlier file may be replaced, never a pack the player added or another project's
        if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)), previous?.fileName != fileName {
            throw HorizonPackError.inTheWay
        }

        let placed: URL
        do {
            placed = try await ModFileInstaller.install(from: url, fileName: fileName, into: folder, expected: file.expected)
        } catch ModInstallError.hashMismatch {
            throw HorizonPackError.checksum
        } catch {
            throw HorizonPackError.download(error.localizedDescription)
        }

        let wasOn = previous.map(isEnabled) ?? true
        if let previous, previous.fileName != placed.lastPathComponent {
            removeFile(previous.fileName)
            try setOption(previous.fileName, on: false)
        }
        installed.removeAll { $0.projectID == project.projectId }
        installed.insert(HorizonResourcePack(
            projectID: project.projectId,
            slug: project.slug,
            title: project.title,
            author: project.author,
            versionID: chosen.id,
            versionNumber: chosen.versionNumber,
            fileName: placed.lastPathComponent,
            iconURL: project.iconUrl
        ), at: 0)
        try saveInstalled()
        try setOption(placed.lastPathComponent, on: wasOn)
    }

    /// The newest release for `gameVersion`, or the newest beta or alpha if there is none. Modrinth lists newest first.
    private func newestVersion(of projectID: String, for gameVersion: String) async throws -> ModrinthVersion {
        guard var components = URLComponents(string: "\(ModrinthService.baseURL)/project/\(projectID)/version") else {
            throw HorizonPackError.noVersion
        }
        components.queryItems = [
            URLQueryItem(name: "game_versions", value: Self.json([gameVersion])),
            URLQueryItem(name: "loaders", value: Self.json(["minecraft"])),
        ]
        guard let url = components.url else { throw HorizonPackError.noVersion }
        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        let versions: [ModrinthVersion]
        do {
            versions = try await ModHTTP.json([ModrinthVersion].self, for: request)
        } catch {
            packsLogger.error("Modrinth versions of \(projectID, privacy: .public) failed: \(error.localizedDescription)")
            throw HorizonPackError.modrinth(error.localizedDescription)
        }
        let made = versions.filter { $0.gameVersions.contains(gameVersion) }
        guard let chosen = made.first(where: { ($0.versionType ?? "release") == "release" }) ?? made.first else {
            throw HorizonPackError.noVersion
        }
        return chosen
    }

    func remove(_ projectID: String) {
        guard let pack = installedPack(projectID) else { return }
        dismissError()
        removeFile(pack.fileName)
        installed.removeAll { $0.projectID == projectID }
        do {
            try saveInstalled()
            try setOption(pack.fileName, on: false)
        } catch {
            record(.files(error.localizedDescription), project: projectID)
        }
    }

    func setEnabled(_ pack: HorizonResourcePack, _ on: Bool) {
        dismissError()
        do {
            try setOption(pack.fileName, on: on)
        } catch {
            record(.files(error.localizedDescription), project: pack.projectID)
        }
    }

    // MARK: Disk

    /// Reads what Onyx installed and which packs `options.txt` turns on.
    func load() {
        installed = []
        if let recordFile, FileManager.default.fileExists(atPath: recordFile.path(percentEncoded: false)) {
            do {
                installed = try JSONDecoder().decode([HorizonResourcePack].self, from: Data(contentsOf: recordFile))
            } catch {
                packsLogger.error("Could not read onyx-resourcepacks.json: \(error.localizedDescription)")
            }
        }
        enabledFiles = []
        if let optionsFile, FileManager.default.fileExists(atPath: optionsFile.path(percentEncoded: false)) {
            do {
                enabledFiles = HorizonPackOptions.enabledFiles(in: try String(contentsOf: optionsFile, encoding: .utf8))
            } catch {
                packsLogger.error("Could not read Horizon's options.txt: \(error.localizedDescription)")
            }
        }
    }

    private func saveInstalled() throws {
        guard let recordFile else { return }
        do {
            try FileManager.default.createDirectory(at: recordFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(installed).write(to: recordFile, options: .atomic)
        } catch {
            packsLogger.error("Could not write onyx-resourcepacks.json: \(error.localizedDescription)")
            throw HorizonPackError.files(error.localizedDescription)
        }
    }

    /// Does nothing while the game runs, because it would overwrite the change when it quits.
    private func setOption(_ fileName: String, on: Bool) throws {
        guard let optionsFile, horizon?.isRunning != true else { return }
        do {
            let path = optionsFile.path(percentEncoded: false)
            let text = FileManager.default.fileExists(atPath: path) ? try String(contentsOf: optionsFile, encoding: .utf8) : ""
            let updated = HorizonPackOptions.setting(text, fileName: fileName, on: on)
            try FileManager.default.createDirectory(at: optionsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try updated.write(to: optionsFile, atomically: true, encoding: .utf8)
            enabledFiles = HorizonPackOptions.enabledFiles(in: updated)
        } catch {
            packsLogger.error("Could not update Horizon's options.txt: \(error.localizedDescription)")
            throw HorizonPackError.files(error.localizedDescription)
        }
    }

    private func removeFile(_ fileName: String) {
        guard let folder = packsFolder, let name = ModCompatibility.safeFileName(fileName) else { return }
        let file = folder.appendingPathComponent(name)
        guard ModCompatibility.isContained(file, in: folder),
              FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            packsLogger.error("Could not remove the resource pack \(name, privacy: .public): \(error.localizedDescription)")
        }
    }

    private func record(_ error: HorizonPackError, project: String) {
        lastError = error
        lastErrorProject = project
        packsLogger.error("Resource pack \(project, privacy: .public): \(error.localizedKeyForLog, privacy: .public)")
    }

    private static func json<T: Encodable>(_ value: T) -> String {
        do {
            return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        } catch {
            packsLogger.error("Could not encode a Modrinth query: \(error.localizedDescription)")
            return "[]"
        }
    }
}

private extension HorizonPackError {
    var localizedKeyForLog: String {
        switch self {
        case .modrinth(let detail), .download(let detail), .files(let detail): return "\(localizationKey): \(detail)"
        default: return localizationKey
        }
    }
}
