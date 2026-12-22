import AppKit
import CryptoKit
import Foundation
import Observation
import OSLog

private let modsLogger = Logger(subsystem: "com.onyx.launcher", category: "HorizonModsService")

// Horizon's mod registry, https://github.com/horizon-rust/horizon-mods. One reviewed index.json lists every mod,
// resource pack and shader pack. Each file is pinned by SHA-256, and signed when its author has a key.
// Horizon describes the format in docs/modding/src/reference/registry-index.md. Its launcher reads it in
// launcher/src/browser/horizon.rs.

// MARK: - Kinds

/// What Onyx installs from the registry. The index also lists native mods (they run native code with the player's
/// rights), modpacks (they need profiles) and maybe kinds Onyx doesn't know. Those are not offered.
enum HorizonModKind: String, CaseIterable, Identifiable, Sendable {
    case mod
    case resourcepack
    case shader

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .mod: return "hmod"
        case .resourcepack: return "zip"
        case .shader: return "hshader"
        }
    }

    /// Where the game reads this kind, relative to `HORIZON_HOME`.
    var folder: String {
        switch self {
        case .mod: return "horizon-mods"
        case .resourcepack: return "resourcepacks"
        case .shader: return "shaderpacks"
        }
    }

    /// Relative to the game folder. A mod is always `horizon-mods/<id>.hmod`, the others keep their file name.
    func relativePath(id: String, fileName: String) -> String {
        switch self {
        case .mod: return "\(folder)/\(id).hmod"
        case .resourcepack, .shader: return "\(folder)/\(fileName)"
        }
    }
}

// MARK: - Index

/// `index.json`, schema 1. Unknown fields are ignored, unknown kinds are kept but not offered.
struct HorizonModIndex: Decodable, Sendable {
    static let supportedSchema = 1
    static let url = "https://horizon-rust.github.io/horizon-mods/index.json"
    /// 16 MB, more than any index should need.
    static let maxIndexBytes = 16 << 20
    /// The registry's own limit for one file, 64 MB.
    static let maxFileBytes: Int64 = 64 << 20

    let schema: Int
    let generated: String?
    let projects: [Project]
    let revoked: [Revoked]

    struct Project: Decodable, Sendable, Identifiable, Equatable {
        let id: String
        let kind: String
        let name: String
        let summary: String
        let authors: [String]
        let license: String
        let source: String
        let icon: String?
        /// The author's minisign public key. With one, every file has to carry a valid signature.
        let key: String?
        let downloads: Int?
        /// Newest first.
        let versions: [Version]

        var offeredKind: HorizonModKind? { HorizonModKind(rawValue: kind) }
        /// Made by the Horizon project itself. The registry calls these "Official".
        var isOfficial: Bool { authors == ["Horizon"] && source.hasPrefix("https://github.com/horizon-rust/") }

        enum CodingKeys: String, CodingKey {
            case id, kind, name, summary, authors, license, source, icon, key, downloads, versions
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            kind = try c.decode(String.self, forKey: .kind)
            name = try c.decode(String.self, forKey: .name)
            summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
            authors = try c.decodeIfPresent([String].self, forKey: .authors) ?? []
            license = try c.decodeIfPresent(String.self, forKey: .license) ?? ""
            source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
            icon = try c.decodeIfPresent(String.self, forKey: .icon)
            key = try c.decodeIfPresent(String.self, forKey: .key)
            downloads = try c.decodeIfPresent(Int.self, forKey: .downloads)
            versions = try c.decodeIfPresent([Version].self, forKey: .versions) ?? []
        }
    }

    struct Version: Decodable, Sendable, Equatable {
        let version: String
        let published: String?
        let capabilities: [String]
        /// The mod API level its code needs. Often nil: the live index sends `api` instead.
        let apiLevel: Int?
        let game: String
        let file: File

        enum CodingKeys: String, CodingKey {
            case version, published, capabilities, game, file
            case apiLevel = "api_level"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(String.self, forKey: .version)
            published = try c.decodeIfPresent(String.self, forKey: .published)
            capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
            apiLevel = try c.decodeIfPresent(Int.self, forKey: .apiLevel)
            game = try c.decodeIfPresent(String.self, forKey: .game) ?? ""
            file = try c.decode(File.self, forKey: .file)
        }
    }

    struct File: Decodable, Sendable, Equatable {
        let name: String
        let url: String
        let size: Int64
        let sha256: String
        /// The `.minisig` text, when the project has a key.
        let signature: String?
    }

    struct Revoked: Decodable, Sendable, Equatable {
        let id: String
        /// Nil when every version of `id` was taken down.
        let sha256: String?
        let reason: String
    }

    enum CodingKeys: String, CodingKey {
        case schema, generated, projects, revoked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        generated = try c.decodeIfPresent(String.self, forKey: .generated)
        projects = try c.decodeIfPresent([Project].self, forKey: .projects) ?? []
        revoked = try c.decodeIfPresent([Revoked].self, forKey: .revoked) ?? []
    }

    /// Refuses a schema newer than `supportedSchema` rather than misread it.
    static func parse(_ data: Data) throws -> HorizonModIndex {
        struct Header: Decodable { let schema: Int }
        let header: Header
        do {
            header = try JSONDecoder().decode(Header.self, from: data)
        } catch {
            throw HorizonModsError.badIndex(error.localizedDescription)
        }
        guard header.schema <= supportedSchema else { throw HorizonModsError.unsupportedSchema(header.schema) }
        do {
            return try JSONDecoder().decode(HorizonModIndex.self, from: data)
        } catch {
            throw HorizonModsError.badIndex(error.localizedDescription)
        }
    }

    /// Projects Onyx can install: a kind it knows and a valid id.
    var offered: [Project] {
        projects.filter { $0.offeredKind != nil && HorizonModChecks.isValidID($0.id) }
    }

    func project(_ id: String) -> Project? {
        projects.first { $0.id == id }
    }

    /// The takedown that covers this file, if there is one.
    func revoked(id: String, sha256: String) -> Revoked? {
        revoked.first { entry in
            entry.id == id && (entry.sha256.map { $0.caseInsensitiveCompare(sha256) == .orderedSame } ?? true)
        }
    }

    enum Availability: Equatable, Sendable {
        case installable(Version)
        case takenDown(reason: String)
        case needsNewerHorizon
        case noVersionForGame
    }

    /// The newest version for Minecraft `game` that wasn't taken down and that a Horizon with mod API `level` can run,
    /// or why there is none.
    func availability(of project: Project, game: String, level: Int) -> Availability {
        var takenDown: Revoked?
        var tooNew = false
        for version in project.versions where version.game == game {
            if let entry = revoked(id: project.id, sha256: version.file.sha256) {
                if takenDown == nil { takenDown = entry }
            } else if let needed = version.apiLevel, needed > level {
                tooNew = true
            } else {
                return .installable(version)
            }
        }
        if tooNew { return .needsNewerHorizon }
        if let takenDown { return .takenDown(reason: takenDown.reason) }
        return .noVersionForGame
    }
}

/// A file Onyx installed from the registry, recorded in `<horizon root>/onyx-mods.json`. Only recorded files are
/// replaced or removed, never one the player put in the game folder.
struct HorizonInstalledMod: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let kind: String
    let name: String
    let version: String
    /// Relative to the game folder, e.g. `horizon-mods/zoom.hmod`.
    let file: String
    let sha256: String
}

// MARK: - Errors

enum HorizonModsError: Error, Equatable, Sendable {
    case network(String)
    case unsupportedSchema(Int)
    case badIndex(String)
    case notHTTPS
    case tooLarge
    case sizeMismatch
    case checksumMismatch
    case badSignature
    case invalidName
    case takenDown(String)
    case needsNewerHorizon
    case noVersionForGame
    case inTheWay(String)
    case fileSystem(String)
    case notReady
    case gameRunning

    var localizationKey: String {
        switch self {
        case .network: return "horizon_mods_error_network"
        case .unsupportedSchema: return "horizon_mods_error_schema"
        case .badIndex: return "horizon_mods_error_index"
        case .notHTTPS: return "horizon_mods_error_not_https"
        case .tooLarge: return "horizon_mods_error_too_large"
        case .sizeMismatch: return "horizon_mods_error_size"
        case .checksumMismatch: return "horizon_mods_error_checksum"
        case .badSignature: return "horizon_mods_error_signature"
        case .invalidName: return "horizon_mods_error_name"
        case .takenDown: return "horizon_mods_error_taken_down"
        case .needsNewerHorizon: return "horizon_mods_needs_newer"
        case .noVersionForGame: return "horizon_mods_error_no_version"
        case .inTheWay: return "horizon_mods_error_in_the_way"
        case .fileSystem: return "horizon_mods_error_files"
        case .notReady: return "horizon_mods_error_not_ready"
        case .gameRunning: return "horizon_mods_running"
        }
    }

    /// For the log. For a takedown it is the registry's own reason.
    var detail: String? {
        switch self {
        case .network(let d), .badIndex(let d), .takenDown(let d), .inTheWay(let d), .fileSystem(let d):
            return d
        case .unsupportedSchema(let schema):
            return "schema \(schema)"
        default:
            return nil
        }
    }
}

// MARK: - Checks

/// What a registry file has to pass before it reaches the game folder. Horizon's own `check_file` also reads the
/// manifest inside the file, this does not.
enum HorizonModChecks {
    /// `[a-z0-9_]{1,64}`, the id rule of mod manifests.
    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte) || byte == 0x5F
        }
    }

    /// One plain file name: no folder, no hidden file, nothing a file system could read as something else.
    static func isPlainName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 128, !name.hasPrefix(".") else { return false }
        return name.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x2E || byte == 0x5F || byte == 0x2D || byte == 0x2B
        }
    }

    static func isHex64(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    static func isHTTPS(_ text: String) -> Bool {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty else { return false }
        return !text.contains(where: \.isWhitespace)
    }

    /// Checks what the index says about a file, before anything is downloaded.
    static func validate(file: HorizonModIndex.File, kind: HorizonModKind, projectID: String, key: String?) throws {
        guard isValidID(projectID), isPlainName(file.name), file.name.hasSuffix(".\(kind.fileExtension)"),
              isHex64(file.sha256) else {
            throw HorizonModsError.invalidName
        }
        guard isHTTPS(file.url) else { throw HorizonModsError.notHTTPS }
        guard file.size > 0, file.size <= HorizonModIndex.maxFileBytes else { throw HorizonModsError.tooLarge }
        if key != nil, file.signature == nil { throw HorizonModsError.badSignature }
    }

    /// Size, SHA-256 and, when the project has a key, the author's signature.
    static func check(_ data: Data, file: HorizonModIndex.File, key: String?) throws {
        guard Int64(data.count) == file.size else { throw HorizonModsError.sizeMismatch }
        guard sha256Hex(data) == file.sha256.lowercased() else { throw HorizonModsError.checksumMismatch }
        if let key {
            guard let signature = file.signature, Minisign.verify(publicKey: key, signature: signature, data: data) else {
                throw HorizonModsError.badSignature
            }
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The mod API level a game binary carries as `horizon-mod-api-level:NNNN;` (`read_mark` in Horizon v0.2.97).
    /// Nil without the mark: the build is older than the mark and serves level 0.
    static func apiLevel(inProgram data: Data) -> Int? {
        let prefix = Data("horizon-mod-api-level:".utf8)
        var searchStart = data.startIndex
        while searchStart < data.endIndex, let found = data.range(of: prefix, in: searchStart..<data.endIndex) {
            let digitsStart = found.upperBound
            let semicolon = digitsStart + 4
            if semicolon < data.endIndex, data[semicolon] == UInt8(ascii: ";") {
                let digits = data[digitsStart..<semicolon]
                if digits.allSatisfy({ (0x30...0x39).contains($0) }), let text = String(bytes: digits, encoding: .ascii),
                   let level = Int(text) {
                    return level
                }
            }
            searchStart = found.lowerBound + 1
        }
        return nil
    }
}

// MARK: - horizon-mods.txt

/// `horizon-mods.txt`, next to `options.txt`. `mod.<id>:true` turns a mod on. The file also holds key binds, so
/// lines that aren't about the mod have to stay.
enum HorizonModList {
    static let fileName = "horizon-mods.txt"

    static func isEnabled(_ text: String, id: String) -> Bool {
        let key = "mod.\(id)"
        return text.split(whereSeparator: \.isNewline).contains { line in
            guard let colon = line.firstIndex(of: ":") else { return false }
            return line[..<colon].trimmingCharacters(in: .whitespaces) == key
                && line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) == "true"
        }
    }

    /// Turning a mod off removes its line.
    static func setting(_ text: String, id: String, on: Bool) -> String {
        let key = "mod.\(id)"
        var lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { line in
            guard let colon = line.firstIndex(of: ":") else { return true }
            return line[..<colon].trimmingCharacters(in: .whitespaces) != key
        }
        if on { lines.append("\(key):true") }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    static func enabledIDs(_ text: String) -> Set<String> {
        var ids = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard key.hasPrefix("mod."), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) == "true" else {
                continue
            }
            ids.insert(String(key.dropFirst(4)))
        }
        return ids
    }
}

// MARK: - Service

/// Installs mods, resource packs and shader packs from Horizon's registry into its game folder.
@MainActor
@Observable
final class HorizonModsService {
    // MARK: Dependencies

    var appData: AppDataManager?
    var horizon: HorizonService?
    var localization: Localization?

    // MARK: State

    private(set) var index: HorizonModIndex?
    private(set) var isLoading = false
    /// The last fetch failed, so `index` is an older copy.
    private(set) var isOffline = false
    /// Set only when there is no index at all, not even a saved one.
    private(set) var indexError: HorizonModsError?
    private(set) var installed: [HorizonInstalledMod] = []
    private(set) var enabledMods: Set<String> = []
    /// Mod API level of the installed game, 0 when it has no mark.
    private(set) var gameAPILevel = 0
    /// Ids of the projects being installed, updated or removed.
    private(set) var working: Set<String> = []
    private(set) var lastError: HorizonModsError?
    private(set) var lastErrorProject: String?

    @ObservationIgnored private var lastFetch: Date?
    @ObservationIgnored private var apiLevelTag: String?
    @ObservationIgnored private var icons: [String: NSImage] = [:]
    @ObservationIgnored private var iconLoads: [String: Task<NSImage?, Never>] = [:]

    private static let freshFor: TimeInterval = 600
    private static let maxIconBytes = 512 * 1024
    private static let userAgent = "OnyxLauncher"

    private var root: URL? { horizon?.rootDirectory }
    private var game: URL? { horizon?.gameDirectory }
    private var indexCache: URL? { root?.appendingPathComponent("mod-index.json") }
    private var installedFile: URL? { root?.appendingPathComponent("onyx-mods.json") }
    private var downloads: URL? { root?.appendingPathComponent("mod-downloads") }
    private var modList: URL? { game?.appendingPathComponent(HorizonModList.fileName) }

    // MARK: Queries

    func installedEntry(_ id: String) -> HorizonInstalledMod? {
        installed.first { $0.id == id }
    }

    func availability(of project: HorizonModIndex.Project) -> HorizonModIndex.Availability {
        guard let index, let game = horizon?.minecraftVersion else { return .noVersionForGame }
        return index.availability(of: project, game: game, level: gameAPILevel)
    }

    /// The version an installed project can move to, nil when it is up to date. After a takedown it may be older.
    func update(for project: HorizonModIndex.Project) -> HorizonModIndex.Version? {
        guard let entry = installedEntry(project.id), case .installable(let version) = availability(of: project) else { return nil }
        return version.version == entry.version && version.file.sha256 == entry.sha256 ? nil : version
    }

    /// The registry's reason when the installed file was taken down.
    func takenDown(_ id: String) -> String? {
        guard let entry = installedEntry(id) else { return nil }
        return index?.revoked(id: id, sha256: entry.sha256)?.reason
    }

    func isEnabled(_ id: String) -> Bool { enabledMods.contains(id) }

    // MARK: Index

    /// Reads what is installed, then the registry's index. An index under ten minutes old is not fetched again unless
    /// `force`. When that fails, the copy saved last time is used.
    func refresh(force: Bool = false) async {
        guard root != nil, game != nil else { return }
        loadInstalled()
        readModList()
        await refreshAPILevel()
        if !force, index != nil, let lastFetch, Date().timeIntervalSince(lastFetch) < Self.freshFor {
            turnOffTakenDown()
            return
        }
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            let data = try await Self.fetchIndex()
            let fetched = try await Task.detached(priority: .userInitiated) { try HorizonModIndex.parse(data) }.value
            index = fetched
            isOffline = false
            indexError = nil
            lastFetch = Date()
            writeIndexCache(data)
        } catch {
            let failure = error as? HorizonModsError ?? .network(error.localizedDescription)
            modsLogger.error("Horizon mod index: \(failure.localizationKey, privacy: .public) \(failure.detail ?? "", privacy: .public)")
            if let kept = await readIndexCache() {
                index = kept
                isOffline = true
                indexError = nil
            } else if index == nil {
                indexError = failure
            } else {
                isOffline = true
            }
        }
        turnOffTakenDown()
    }

    private static func fetchIndex() async throws -> Data {
        guard let url = URL(string: HorizonModIndex.url) else { throw HorizonModsError.notHTTPS }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw HorizonModsError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw HorizonModsError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard response.url?.scheme == "https" else { throw HorizonModsError.notHTTPS }
        guard data.count <= HorizonModIndex.maxIndexBytes else { throw HorizonModsError.badIndex("index too large") }
        return data
    }

    private func readIndexCache() async -> HorizonModIndex? {
        guard let indexCache, FileManager.default.fileExists(atPath: indexCache.path(percentEncoded: false)) else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> HorizonModIndex? in
            do {
                return try HorizonModIndex.parse(Data(contentsOf: indexCache))
            } catch {
                modsLogger.error("The kept Horizon mod index can't be read: \(error.localizedDescription)")
                return nil
            }
        }.value
    }

    private func writeIndexCache(_ data: Data) {
        guard let indexCache else { return }
        do {
            try FileManager.default.createDirectory(at: indexCache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: indexCache, options: .atomic)
        } catch {
            modsLogger.error("Could not keep the Horizon mod index: \(error.localizedDescription)")
        }
    }

    /// Scans the game binary for its mod API level, once per installed release.
    private func refreshAPILevel() async {
        guard let horizon, let tag = horizon.installedVersion, let program = horizon.clientExecutable else {
            gameAPILevel = 0
            apiLevelTag = nil
            return
        }
        guard apiLevelTag != tag else { return }
        let level = await Task.detached(priority: .utility) { () -> Int in
            do {
                let data = try Data(contentsOf: program, options: .alwaysMapped)
                return HorizonModChecks.apiLevel(inProgram: data) ?? 0
            } catch {
                modsLogger.error("Could not read Horizon's mod API level: \(error.localizedDescription)")
                return 0
            }
        }.value
        gameAPILevel = level
        apiLevelTag = tag
        modsLogger.info("Horizon \(tag, privacy: .public) serves mod API level \(level)")
    }

    // MARK: Install, update, remove

    /// Installs or updates to the newest version the game can run. The file is checked outside the game folder first.
    func install(_ project: HorizonModIndex.Project) async {
        guard !working.contains(project.id) else { return }
        guard horizon?.isRunning != true else {
            record(.gameRunning, project: project.id)
            return
        }
        working.insert(project.id)
        defer { working.remove(project.id) }
        clearError()
        do {
            try await installChecked(project)
        } catch {
            record(error as? HorizonModsError ?? .fileSystem(error.localizedDescription), project: project.id)
        }
    }

    private func installChecked(_ project: HorizonModIndex.Project) async throws {
        guard index != nil, let root, let game, let downloads, let kind = project.offeredKind else {
            throw HorizonModsError.notReady
        }
        let version: HorizonModIndex.Version
        switch availability(of: project) {
        case .installable(let found): version = found
        case .takenDown(let reason): throw HorizonModsError.takenDown(reason)
        case .needsNewerHorizon: throw HorizonModsError.needsNewerHorizon
        case .noVersionForGame: throw HorizonModsError.noVersionForGame
        }
        try HorizonModChecks.validate(file: version.file, kind: kind, projectID: project.id, key: project.key)

        let existing = installedEntry(project.id)
        if existing?.version == version.version, existing?.sha256 == version.file.sha256 { return }
        let relative = kind.relativePath(id: project.id, fileName: version.file.name)
        if let other = installed.first(where: { $0.id != project.id && $0.file == relative }) {
            throw HorizonModsError.inTheWay("\(relative) belongs to \(other.name)")
        }
        let fm = FileManager.default
        let target = game.appendingPathComponent(relative)
        if fm.fileExists(atPath: target.path(percentEncoded: false)), existing?.file != relative {
            throw HorizonModsError.inTheWay(relative)
        }
        if kind == .mod, fm.fileExists(atPath: game.appendingPathComponent("\(kind.folder)/\(project.id)").path(percentEncoded: false)) {
            throw HorizonModsError.inTheWay("\(kind.folder)/\(project.id)/")
        }

        let downloaded = try await Self.download(version.file, into: downloads)
        do {
            let file = version.file
            let key = project.key
            try await Task.detached(priority: .userInitiated) {
                let data = try Data(contentsOf: downloaded, options: .alwaysMapped)
                try HorizonModChecks.check(data, file: file, key: key)
            }.value
        } catch {
            Self.removeQuietly(downloaded)
            if let modsError = error as? HorizonModsError { throw modsError }
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }

        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path(percentEncoded: false)) {
                _ = try fm.replaceItemAt(target, withItemAt: downloaded)
            } else {
                try fm.moveItem(at: downloaded, to: target)
            }
        } catch {
            Self.removeQuietly(downloaded)
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }
        if let existing, existing.file != relative, let old = Self.contained(existing.file, in: game) {
            Self.removeQuietly(old)
        }

        do {
            if kind == .mod {
                // A new mod starts on, an update keeps the player's choice
                let on = existing == nil ? true : enabledMods.contains(project.id)
                try writeModList(id: project.id, on: on)
            } else if kind == .resourcepack, existing == nil {
                // Turned on in options.txt, same as a pack from Modrinth
                try turnOnResourcePack(version.file.name, in: game)
            }
            installed.removeAll { $0.id == project.id }
            installed.append(HorizonInstalledMod(
                id: project.id, kind: kind.rawValue, name: project.name, version: version.version,
                file: relative, sha256: version.file.sha256
            ))
            try saveInstalled()
        } catch {
            // Without its record the file would only block the next install
            if existing == nil { Self.removeQuietly(target) }
            throw error
        }
        modsLogger.info("Installed \(project.id, privacy: .public) \(version.version, privacy: .public) from Horizon's registry into \(root.lastPathComponent, privacy: .public)")
    }

    /// Removes a file Onyx installed. A mod is also turned off.
    func remove(_ id: String) async {
        guard let entry = installedEntry(id), let game, !working.contains(id) else { return }
        guard horizon?.isRunning != true else {
            record(.gameRunning, project: id)
            return
        }
        working.insert(id)
        defer { working.remove(id) }
        clearError()
        do {
            let fm = FileManager.default
            if let target = Self.contained(entry.file, in: game), fm.fileExists(atPath: target.path(percentEncoded: false)) {
                try fm.removeItem(at: target)
            }
            if entry.kind == HorizonModKind.mod.rawValue {
                try writeModList(id: id, on: false)
            }
            installed.removeAll { $0.id == id }
            try saveInstalled()
        } catch {
            record(error as? HorizonModsError ?? .fileSystem(error.localizedDescription), project: id)
        }
    }

    /// Edits `horizon-mods.txt`. A mod that was taken down can't be turned on.
    func setEnabled(_ id: String, _ on: Bool) {
        clearError()
        guard horizon?.isRunning != true else {
            record(.gameRunning, project: id)
            return
        }
        if on, let reason = takenDown(id) {
            record(.takenDown(reason), project: id)
            return
        }
        do {
            try writeModList(id: id, on: on)
        } catch {
            record(error as? HorizonModsError ?? .fileSystem(error.localizedDescription), project: id)
        }
    }

    func dismissError() { clearError() }

    /// Turns off installed mods the registry took down. Their files stay, so the player can see why.
    private func turnOffTakenDown() {
        // The game owns horizon-mods.txt while it runs. The next refresh after that catches up.
        guard let index, horizon?.isRunning != true else { return }
        for entry in installed where entry.kind == HorizonModKind.mod.rawValue && enabledMods.contains(entry.id) {
            guard let revoked = index.revoked(id: entry.id, sha256: entry.sha256) else { continue }
            do {
                try writeModList(id: entry.id, on: false)
                modsLogger.info("Turned off \(entry.id, privacy: .public): taken down (\(revoked.reason, privacy: .public))")
            } catch {
                modsLogger.error("Could not turn off taken-down \(entry.id, privacy: .public): \(error.localizedDescription)")
            }
        }
    }

    // MARK: Files

    /// https only, also after redirects. The caller has to check the file.
    private static func download(_ file: HorizonModIndex.File, into folder: URL) async throws -> URL {
        guard let url = URL(string: file.url), url.scheme == "https" else { throw HorizonModsError.notHTTPS }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await URLSession.shared.download(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw HorizonModsError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            removeQuietly(temporary)
            throw HorizonModsError.network("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard response.url?.scheme == "https" else {
            removeQuietly(temporary)
            throw HorizonModsError.notHTTPS
        }
        // A unique name: two projects may publish the same file name and install at once
        let destination = folder.appendingPathComponent(".\(file.name).\(UUID().uuidString).part")
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destination.path(percentEncoded: false)) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: temporary, to: destination)
        } catch {
            removeQuietly(temporary)
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }
        return destination
    }

    /// `relative` inside `game`, or nil when it leads outside. onyx-mods.json is a plain file anyone can edit.
    private nonisolated static func contained(_ relative: String, in game: URL) -> URL? {
        let url = game.appendingPathComponent(relative).standardizedFileURL
        return ModCompatibility.isContained(url, in: game) ? url : nil
    }

    /// Does nothing while the game runs, because it rewrites options.txt when it quits.
    private func turnOnResourcePack(_ fileName: String, in game: URL) throws {
        guard horizon?.isRunning != true else { return }
        let options = game.appendingPathComponent("options.txt")
        do {
            let path = options.path(percentEncoded: false)
            let text = FileManager.default.fileExists(atPath: path) ? try String(contentsOf: options, encoding: .utf8) : ""
            try HorizonPackOptions.setting(text, fileName: fileName, on: true).write(to: options, atomically: true, encoding: .utf8)
        } catch {
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }
    }

    private nonisolated static func removeQuietly(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            modsLogger.error("Could not remove \(url.lastPathComponent, privacy: .public): \(error.localizedDescription)")
        }
    }

    private func loadInstalled() {
        guard let installedFile, FileManager.default.fileExists(atPath: installedFile.path(percentEncoded: false)) else {
            installed = []
            return
        }
        do {
            installed = try JSONDecoder().decode([HorizonInstalledMod].self, from: Data(contentsOf: installedFile))
        } catch {
            modsLogger.error("Could not read onyx-mods.json: \(error.localizedDescription)")
        }
    }

    private func saveInstalled() throws {
        guard let installedFile else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: installedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(installed).write(to: installedFile, options: .atomic)
        } catch {
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }
    }

    private func readModList() {
        guard let modList, FileManager.default.fileExists(atPath: modList.path(percentEncoded: false)) else {
            enabledMods = []
            return
        }
        do {
            enabledMods = HorizonModList.enabledIDs(try String(contentsOf: modList, encoding: .utf8))
        } catch {
            modsLogger.error("Could not read horizon-mods.txt: \(error.localizedDescription)")
        }
    }

    private func writeModList(id: String, on: Bool) throws {
        guard let modList else { throw HorizonModsError.notReady }
        let fm = FileManager.default
        do {
            let current = fm.fileExists(atPath: modList.path(percentEncoded: false))
                ? try String(contentsOf: modList, encoding: .utf8) : ""
            let updated = HorizonModList.setting(current, id: id, on: on)
            try fm.createDirectory(at: modList.deletingLastPathComponent(), withIntermediateDirectories: true)
            try updated.write(to: modList, atomically: true, encoding: .utf8)
            enabledMods = HorizonModList.enabledIDs(updated)
        } catch {
            throw HorizonModsError.fileSystem(error.localizedDescription)
        }
    }

    // MARK: Icons

    /// https only, at most 512 KB, cached in memory.
    func icon(for project: HorizonModIndex.Project) async -> NSImage? {
        guard let address = project.icon, HorizonModChecks.isHTTPS(address), let url = URL(string: address) else { return nil }
        if let cached = icons[address] { return cached }
        if let running = iconLoads[address] { return await running.value }
        let load = Task<NSImage?, Never> {
            var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard response.url?.scheme == "https", data.count <= Self.maxIconBytes else { return nil }
                return NSImage(data: data)
            } catch {
                modsLogger.error("Icon of \(project.id, privacy: .public) failed: \(error.localizedDescription)")
                return nil
            }
        }
        iconLoads[address] = load
        let image = await load.value
        iconLoads[address] = nil
        if let image { icons[address] = image }
        return image
    }

    // MARK: Errors

    private func clearError() {
        lastError = nil
        lastErrorProject = nil
    }

    private func record(_ error: HorizonModsError, project: String) {
        lastError = error
        lastErrorProject = project
        modsLogger.error("Horizon mod \(project, privacy: .public): \(error.localizationKey, privacy: .public) \(error.detail ?? "", privacy: .public)")
    }
}

// MARK: - minisign

/// minisign signatures, https://jedisct1.github.io/minisign/. Ed25519 over the file (`Ed`) or over its BLAKE2b-512
/// (`ED`, the default since minisign 0.10). A second, global signature covers the first one and the trusted comment.
enum Minisign {
    static func verify(publicKey: String, signature: String, data: Data) -> Bool {
        // "Ed" (2 bytes), key id (8), Ed25519 key (32)
        guard let keyBytes = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
              keyBytes.count == 42, keyBytes.prefix(2) == Data("Ed".utf8) else { return false }
        let keyID = keyBytes.subdata(in: 2..<10)
        let key: Curve25519.Signing.PublicKey
        do {
            key = try Curve25519.Signing.PublicKey(rawRepresentation: keyBytes.subdata(in: 10..<42))
        } catch {
            return false
        }

        // Lines: untrusted comment, signature, trusted comment, global signature
        let lines = signature.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let sigLine = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("untrusted comment:") && !$0.hasPrefix("trusted comment:") }),
              let sigBytes = Data(base64Encoded: sigLine), sigBytes.count == 74,
              let trustedLine = lines.first(where: { $0.hasPrefix("trusted comment: ") }),
              let trustedIndex = lines.firstIndex(of: trustedLine), trustedIndex + 1 < lines.count,
              let globalBytes = Data(base64Encoded: lines[trustedIndex + 1]), globalBytes.count == 64 else {
            return false
        }
        let algorithm = sigBytes.prefix(2)
        guard sigBytes.subdata(in: 2..<10) == keyID else { return false }
        let fileSignature = sigBytes.subdata(in: 10..<74)

        let message: Data
        if algorithm == Data("ED".utf8) {
            message = BLAKE2b.hash512(data)
        } else if algorithm == Data("Ed".utf8) {
            message = data
        } else {
            return false
        }
        guard key.isValidSignature(fileSignature, for: message) else { return false }

        let trustedComment = Data(trustedLine.dropFirst("trusted comment: ".count).utf8)
        return key.isValidSignature(globalBytes, for: fileSignature + trustedComment)
    }
}

/// Unkeyed BLAKE2b-512 (RFC 7693), what minisign's prehashed signatures sign. CryptoKit doesn't have it.
enum BLAKE2b {
    private static let iv: [UInt64] = [
        0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
        0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
    ]
    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
    ]

    static func hash512(_ data: Data) -> Data {
        var h = iv
        h[0] ^= 0x0101_0040  // digest length 64, no key, fanout 1, depth 1
        let bytes = [UInt8](data)
        var counter: UInt64 = 0
        var offset = 0
        // The last block is compressed as final, even when it is full or empty (zero-padded)
        while bytes.count - offset > 128 {
            counter &+= 128
            compress(&h, block(bytes, offset), counter: counter, last: false)
            offset += 128
        }
        counter &+= UInt64(bytes.count - offset)
        compress(&h, block(bytes, offset), counter: counter, last: true)
        var out = Data(capacity: 64)
        for word in h {
            withUnsafeBytes(of: word.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    private static func block(_ bytes: [UInt8], _ offset: Int) -> [UInt64] {
        var words = [UInt64](repeating: 0, count: 16)
        for i in 0..<128 where offset + i < bytes.count {
            words[i / 8] |= UInt64(bytes[offset + i]) << (8 * UInt64(i % 8))
        }
        return words
    }

    private static func compress(_ h: inout [UInt64], _ m: [UInt64], counter: UInt64, last: Bool) {
        var v = h + iv
        v[12] ^= counter
        if last { v[14] = ~v[14] }
        for round in 0..<12 {
            let s = sigma[round % 10]
            mix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            mix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            mix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            mix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            mix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            mix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            mix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            mix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }
        for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }

    private static func mix(_ v: inout [UInt64], _ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
        v[a] = v[a] &+ v[b] &+ x
        v[d] = rotr(v[d] ^ v[a], 32)
        v[c] = v[c] &+ v[d]
        v[b] = rotr(v[b] ^ v[c], 24)
        v[a] = v[a] &+ v[b] &+ y
        v[d] = rotr(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]
        v[b] = rotr(v[b] ^ v[c], 63)
    }

    private static func rotr(_ x: UInt64, _ n: UInt64) -> UInt64 {
        (x >> n) | (x << (64 - n))
    }
}
