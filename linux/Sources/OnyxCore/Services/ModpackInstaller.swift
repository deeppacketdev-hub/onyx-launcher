import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModpackInstaller")

struct ModrinthIndex: Codable {
    struct Dependency: Codable {
        let minecraft: String?
        let fabricLoader: String?
        let quiltLoader: String?
        let forge: String?
        let neoforge: String?

        enum CodingKeys: String, CodingKey {
            case minecraft
            case fabricLoader = "fabric-loader"
            case quiltLoader = "quilt-loader"
            case forge
            case neoforge
        }

        var loaders: Set<ModLoaderType> {
            var result = Set<ModLoaderType>()
            if fabricLoader != nil { result.insert(.fabric) }
            if quiltLoader != nil { result.insert(.quilt) }
            if forge != nil { result.insert(.forge) }
            if neoforge != nil { result.insert(.neoforge) }
            return result
        }
    }

    struct File: Codable {
        let path: String
        let hashes: [String: String]
        struct Env: Codable {
            let client: String?
            let server: String?
        }
        let env: Env?
        let downloads: [String]
        let fileSize: Int
    }

    let formatVersion: Int
    let game: String
    let versionId: String
    let name: String
    let files: [File]
    let dependencies: Dependency
}

struct CurseForgeManifest: Codable {
    struct FileInfo: Codable {
        let projectID: Int
        let fileID: Int
        let required: Bool
    }
    struct Minecraft: Codable {
        struct ModLoader: Codable {
            let id: String
        }
        let version: String
        let modLoaders: [ModLoader]?
    }
    let minecraft: Minecraft?
    let files: [FileInfo]
    let overrides: String?
}

struct ModpackInstallResult: Sendable {
    /// Content files of the pack, relative to `.minecraft`. They go into `InstalledModpackMeta.files`.
    var files: [String]
    /// Index paths for a .mrpack, "projectID/fileID" for a CurseForge pack.
    var failed: [String]
}

/// Installs Modrinth (.mrpack) and CurseForge (.zip) modpacks into `.minecraft`.
/// Paths inside a pack are not trusted: "../" and absolute ones are rejected.
/// A file that fails its download or hash check ends up in `failed` and does not stop the rest.
final class ModpackInstaller {

    /// `name` is "projectID/fileID".
    struct ModpackFileFailure: Error {
        let name: String
    }

    /// Only checks what the pack declares. No version or no loader counts as a match.
    static func packMatches(target: ModTarget, packVersion: String?, packLoaders: Set<ModLoaderType>) -> Bool {
        if let packVersion, !packVersion.isEmpty,
           ModCompatibility.normalizedGameVersion(packVersion) != ModCompatibility.normalizedGameVersion(target.gameVersion) {
            return false
        }
        guard !packLoaders.isEmpty else { return true }
        guard let loader = target.loader else { return false }
        let accepted = Set(ModCompatibility.acceptedLoaderNames(for: loader).compactMap { ModCompatibility.cfLoaderNames[$0] })
        return !packLoaders.isDisjoint(with: accepted)
    }

    /// Manifest ids look like "forge-47.2.0", "neoforge-21.1.1" or "fabric-0.15.0".
    static func loader(fromManifestId id: String) -> ModLoaderType? {
        let name = id.lowercased().split(separator: "-").first.map(String.init) ?? ""
        return ModCompatibility.cfLoaderNames[name]
    }

    /// Files in these folders are removed together with the pack. Configs and options stay.
    static let contentFolders = ["mods", "resourcepacks", "shaderpacks", "datapacks"]

    /// Throws when the archive is unusable or the pack is for another Minecraft version or loader than `target`.
    @discardableResult
    static func installModpack(at mrpackURL: URL, to minecraftDirectory: URL, target: ModTarget? = nil) async throws -> ModpackInstallResult {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { ModHTTP.removeQuietly(tempDir) }

        try await unzip(mrpackURL, to: tempDir)
        grantReadPermissions(to: tempDir)

        let indexPath = tempDir.appendingPathComponent("modrinth.index.json")
        guard FileManager.default.fileExists(atPath: indexPath.path(percentEncoded: false)) else {
            throw NSError(domain: "ModpackInstaller", code: 404, userInfo: [NSLocalizedDescriptionKey: "modrinth.index.json not found in the modpack"])
        }
        let index = try JSONDecoder().decode(ModrinthIndex.self, from: try Data(contentsOf: indexPath))

        if let target, !packMatches(target: target, packVersion: index.dependencies.minecraft, packLoaders: index.dependencies.loaders) {
            throw ModInstallError.wrongModpackTarget
        }

        var failed: [String] = []
        let downloads: [(ModrinthIndex.File, URL)] = index.files.compactMap { file in
            if let env = file.env, env.client == "unsupported" { return nil }
            guard let destination = ModCompatibility.resolve(relativePath: file.path, in: minecraftDirectory) else {
                logger.error("Rejected unsafe modpack path: \(file.path)")
                failed.append(file.path)
                return nil
            }
            return (file, destination)
        }

        let results = await withTaskGroup(of: (path: String, ok: Bool).self) { group in
            var outcomes: [(path: String, ok: Bool)] = []
            var running = 0
            for (file, destination) in downloads {
                if running >= 6, let next = await group.next() {
                    outcomes.append(next)
                    running -= 1
                }
                running += 1
                group.addTask {
                    (file.path, await installIndexFile(file, destination: destination))
                }
            }
            for await next in group {
                outcomes.append(next)
            }
            return outcomes
        }
        failed += results.filter { !$0.ok }.map(\.path)
        var files = contentFiles(results.filter(\.ok).map(\.path))

        // client-overrides goes last so that it wins
        for overridesName in ["overrides", "client-overrides"] {
            let overridesDir = tempDir.appendingPathComponent(overridesName)
            if FileManager.default.fileExists(atPath: overridesDir.path(percentEncoded: false)) {
                files += contentFiles(try copyDirectoryContents(from: overridesDir, to: minecraftDirectory))
            }
        }

        await sanitizeModsFolder(minecraftDirectory: minecraftDirectory)
        if !failed.isEmpty {
            logger.error("Modpack \(index.name) installed with \(failed.count) failed files")
        }
        return ModpackInstallResult(files: Array(Set(files)).sorted(), failed: failed)
    }

    /// `downloads` lists mirrors of the same file. The first one that passes the hash check wins.
    private static func installIndexFile(_ file: ModrinthIndex.File, destination: URL) async -> Bool {
        let expected = ModFileInstaller.Expected(
            sha1: file.hashes["sha1"],
            sha512: file.hashes["sha512"],
            size: file.fileSize > 0 ? file.fileSize : nil
        )
        guard expected.hasHash else {
            logger.error("Modpack file without hashes rejected: \(file.path)")
            return false
        }
        for urlString in file.downloads {
            // The .mrpack format limits the hosts. The hash comes from the same index, so it proves nothing
            // about the source.
            guard let url = URL(string: urlString), url.scheme == "https",
                  let host = url.host()?.lowercased(), Self.isAllowedPackHost(host) else {
                logger.error("Modpack download from a host the format does not allow: \(urlString)")
                continue
            }
            do {
                _ = try await ModFileInstaller.install(
                    from: url,
                    fileName: destination.lastPathComponent,
                    into: destination.deletingLastPathComponent(),
                    expected: expected
                )
                return true
            } catch {
                logger.error("Modpack file \(file.path) from \(url.host() ?? "?") failed: \(error.localizedDescription)")
            }
        }
        return false
    }

    @discardableResult
    static func installCurseForgeModpack(at zipURL: URL, to minecraftDirectory: URL, target: ModTarget? = nil) async throws -> ModpackInstallResult {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { ModHTTP.removeQuietly(tempDir) }

        try await unzip(zipURL, to: tempDir)
        grantReadPermissions(to: tempDir)

        let manifestPath = tempDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestPath.path(percentEncoded: false)) else {
            throw NSError(domain: "ModpackInstaller", code: 404, userInfo: [NSLocalizedDescriptionKey: "manifest.json not found in the CurseForge modpack"])
        }
        let manifest = try JSONDecoder().decode(CurseForgeManifest.self, from: try Data(contentsOf: manifestPath))

        if let target, let minecraft = manifest.minecraft {
            let loaders = Set((minecraft.modLoaders ?? []).compactMap { loader(fromManifestId: $0.id) })
            if !packMatches(target: target, packVersion: minecraft.version, packLoaders: loaders) {
                throw ModInstallError.wrongModpackTarget
            }
        }

        // The manifest does not say what a file is. The class id of its project decides the folder.
        let projectIds = Array(Set(manifest.files.map(\.projectID)))
        let curseForge = await MainActor.run { CurseForgeService() }
        var projectClassMap: [Int: Int] = [:]
        do {
            for mod in try await curseForge.fetchMods(modIds: projectIds) {
                if let classId = mod.classId { projectClassMap[mod.id] = classId }
            }
        } catch {
            logger.error("Failed to batch fetch mod classIds: \(error.localizedDescription)")
        }

        let classMap = projectClassMap
        // Files missing from the bulk answer are asked for one by one below
        var bulkFiles: [Int: CFFile] = [:]
        do {
            bulkFiles = try await curseForge.fetchFiles(fileIds: manifest.files.filter(\.required).map(\.fileID))
        } catch {
            logger.warning("CurseForge bulk file lookup failed, asking per file: \(error.localizedDescription)")
        }
        let knownFiles = bulkFiles
        // Success holds a path like "mods/x.jar"
        let results = await withTaskGroup(of: Result<String, ModpackFileFailure>.self) { group in
            var outcomes: [Result<String, ModpackFileFailure>] = []
            var running = 0
            for fileInfo in manifest.files where fileInfo.required {
                if running >= 6, let next = await group.next() {
                    outcomes.append(next)
                    running -= 1
                }
                running += 1
                group.addTask {
                    do {
                        let cfFile: CFFile
                        if let known = knownFiles[fileInfo.fileID] {
                            cfFile = known
                        } else {
                            cfFile = try await curseForge.fetchFile(modId: fileInfo.projectID, fileId: fileInfo.fileID)
                        }
                        let subfolder: String
                        switch classMap[fileInfo.projectID] {
                        case 12: subfolder = "resourcepacks"
                        case 6552: subfolder = "shaderpacks"
                        case 17: subfolder = "saves"
                        case 6945: subfolder = "datapacks"
                        default: subfolder = "mods"
                        }
                        let installed = try await curseForge.downloadFile(file: cfFile, to: minecraftDirectory.appendingPathComponent(subfolder))
                        return .success("\(subfolder)/\(installed.lastPathComponent)")
                    } catch {
                        logger.error("CurseForge modpack file \(fileInfo.projectID)/\(fileInfo.fileID) failed: \(error.localizedDescription)")
                        return .failure(ModpackFileFailure(name: "\(fileInfo.projectID)/\(fileInfo.fileID)"))
                    }
                }
            }
            for await next in group {
                outcomes.append(next)
            }
            return outcomes
        }
        var files: [String] = []
        var failed: [String] = []
        for result in results {
            switch result {
            case .success(let path): files.append(path)
            case .failure(let failure): failed.append(failure.name)
            }
        }

        let overridesName = manifest.overrides ?? "overrides"
        if let overridesDir = ModCompatibility.resolve(relativePath: overridesName, in: tempDir) {
            if FileManager.default.fileExists(atPath: overridesDir.path(percentEncoded: false)) {
                files += contentFiles(try copyDirectoryContents(from: overridesDir, to: minecraftDirectory))
            }
        } else {
            logger.error("Rejected unsafe overrides folder: \(overridesName)")
        }

        await sanitizeModsFolder(minecraftDirectory: minecraftDirectory)
        return ModpackInstallResult(files: Array(Set(files)).sorted(), failed: failed)
    }

    // MARK: - Installed packs

    /// The file may have been disabled or moved since the install: `sanitizeModsFolder` puts misplaced zips
    /// into another content folder. Nil when it is gone.
    static func currentURL(of relativePath: String, in minecraftDirectory: URL) -> URL? {
        guard let recorded = ModCompatibility.resolve(relativePath: relativePath, in: minecraftDirectory) else { return nil }
        let name = recorded.lastPathComponent
        let folders = [recorded.deletingLastPathComponent()] + contentFolders.map { minecraftDirectory.appendingPathComponent($0) }
        for folder in folders {
            for candidate in [name, name + ".disabled"] {
                let url = folder.appendingPathComponent(candidate)
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
            }
        }
        return nil
    }

    /// True when no file of the pack is left, e.g. all deleted by hand. A pack saved without a file list
    /// never counts as gone.
    static func isGone(_ pack: InstalledModpackMeta, in minecraftDirectory: URL) -> Bool {
        guard let files = pack.files, !files.isEmpty else { return false }
        return files.allSatisfy { currentURL(of: $0, in: minecraftDirectory) == nil }
    }

    /// Names for `removeFiles` to keep, lowercased and without ".disabled": files of the other packs and of
    /// projects installed on their own.
    static func filesInUse(by instance: Instance, except packId: String) -> Set<String> {
        var names = Set<String>()
        for other in instance.installedModpacks ?? [] where other.id != packId {
            for path in other.files ?? [] {
                names.insert(ModCompatibility.enabledFileName(URL(fileURLWithPath: path).lastPathComponent).lowercased())
            }
        }
        names.formUnion((instance.installedModrinthFiles ?? [:]).values.map { ModCompatibility.enabledFileName($0).lowercased() })
        names.formUnion((instance.installedCFMeta ?? [:]).values.compactMap { $0.first.map { ModCompatibility.enabledFileName($0).lowercased() } })
        return names
    }

    /// `keeping` holds lowercased names without ".disabled", see `filesInUse`. Returns how many files were deleted.
    @discardableResult
    static func removeFiles(of pack: InstalledModpackMeta, keeping: Set<String>, in minecraftDirectory: URL) -> Int {
        var removed = 0
        for path in pack.files ?? [] {
            guard let url = currentURL(of: path, in: minecraftDirectory) else { continue }
            let name = ModCompatibility.enabledFileName(url.lastPathComponent).lowercased()
            guard !keeping.contains(name) else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                removed += 1
            } catch {
                logger.error("Could not remove \(url.lastPathComponent) of modpack \(pack.name): \(error.localizedDescription)")
            }
        }
        return removed
    }

    private static func contentFiles(_ copied: [String]) -> [String] {
        copied.filter { path in
            guard let folder = path.split(separator: "/").first else { return false }
            return contentFolders.contains(String(folder))
        }
    }

    // MARK: - Helpers

    private static func unzip(_ archive: URL, to directory: URL) async throws {
        #if os(Linux)
        // Refuses the whole pack if a path has "../", unzip only drops that part
        do {
            try await Task.detached { try ZipCompat.unzip(archive, to: directory) }.value
        } catch {
            throw NSError(domain: "ModpackInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to unzip modpack: \(error.localizedDescription)"])
        }
        #else
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/unzip")
            process.arguments = ["-q", archive.path(percentEncoded: false), "-d", directory.path(percentEncoded: false)]
            process.terminationHandler = { proc in
                // 1 means warnings only, e.g. unzip dropped "../" or a leading "/" from a path
                if proc.terminationStatus == 0 || proc.terminationStatus == 1 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: "ModpackInstaller", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Failed to unzip modpack. Exit code \(proc.terminationStatus)"]))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #endif
    }

    static let overridesBackupFolder = "onyx-replaced-by-modpack"
    /// Download hosts the .mrpack format allows.
    static let allowedPackHosts: Set<String> = ["cdn.modrinth.com", "github.com", "raw.githubusercontent.com", "gitlab.com"]

    static func isAllowedPackHost(_ host: String) -> Bool {
        if allowedPackHosts.contains(host) { return true }
        #if DEBUG
        // Lets a debug build install a pack from a server on this machine
        return host == "127.0.0.1" || host == "localhost"
        #else
        return false
        #endif
    }

    /// Skips symlinks and anything that would land outside `destination`. Returns the relative paths of the pack's
    /// files, including identical ones that were already there.
    @discardableResult
    static func copyDirectoryContents(from source: URL, to destination: URL) throws -> [String] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: source.path(percentEncoded: false)) else {
            return []
        }
        var copied: [String] = []
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        // Files the pack replaces are kept here, in a folder named after the current time
        let backupRoot = destination
            .appendingPathComponent(overridesBackupFolder)
            .appendingPathComponent(String(Int(Date().timeIntervalSince1970)))

        while let relativePath = enumerator.nextObject() as? String {
            let fileURL = source.appendingPathComponent(relativePath)
            guard let destFileURL = ModCompatibility.resolve(relativePath: relativePath, in: destination) else {
                logger.error("Skipped unsafe override path: \(relativePath)")
                continue
            }
            let attributes = try fm.attributesOfItem(atPath: fileURL.path(percentEncoded: false))
            let type = attributes[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                logger.error("Skipped symlink in overrides: \(relativePath)")
                enumerator.skipDescendants()
                continue
            }
            if type == .typeDirectory {
                try fm.createDirectory(at: destFileURL, withIntermediateDirectories: true)
            } else if type == .typeRegular {
                try fm.createDirectory(at: destFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let destPath = destFileURL.path(percentEncoded: false)
                if fm.fileExists(atPath: destPath) {
                    // An identical file can stay. Anything else may be the player's own options, config or world,
                    // so move it aside instead of deleting it.
                    if fm.contentsEqual(atPath: fileURL.path(percentEncoded: false), andPath: destPath) {
                        copied.append(relativePath)
                        continue
                    }
                    if let backupURL = ModCompatibility.resolve(relativePath: relativePath, in: backupRoot) {
                        try fm.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try fm.moveItem(at: destFileURL, to: backupURL)
                    } else {
                        try fm.removeItem(at: destFileURL)
                    }
                }
                try fm.copyItem(at: fileURL, to: destFileURL)
                copied.append(relativePath)
            }
        }
        return copied
    }

    /// Shaders, resource packs and datapacks sometimes land in mods/ as zips. Moves those to their own folders.
    static func sanitizeModsFolder(minecraftDirectory: URL) async {
        let fm = FileManager.default
        let modsDir = minecraftDirectory.appendingPathComponent("mods")
        guard fm.fileExists(atPath: modsDir.path(percentEncoded: false)) else { return }

        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(at: modsDir, includingPropertiesForKeys: nil)
        } catch {
            logger.error("Could not list mods folder: \(error.localizedDescription)")
            return
        }

        for fileURL in files {
            let fileName = fileURL.lastPathComponent
            let ext = fileURL.pathExtension.lowercased()
            guard ext == "zip" || fileName.hasSuffix(".zip.disabled") else { continue }

            let entries = getZipEntries(path: fileURL.path(percentEncoded: false))
            guard !entries.isEmpty else { continue }

            let hasModIndicators = entries.contains(where: {
                $0 == "fabric.mod.json" ||
                $0.hasSuffix("mods.toml") ||
                $0 == "mcmod.info" ||
                $0.hasSuffix(".class")
            })
            if hasModIndicators {
                // A real mod that happens to be a .zip
                continue
            }

            let hasShaders = entries.contains(where: {
                $0.hasPrefix("shaders/") || $0 == "shaders" || $0.contains("/shaders/")
            })
            let hasPackMcmeta = entries.contains("pack.mcmeta")
            let hasAssets = entries.contains(where: { $0.hasPrefix("assets/") || $0 == "assets" })
            let hasData = entries.contains(where: { $0.hasPrefix("data/") || $0 == "data" })

            let targetFolder: String
            if hasShaders {
                targetFolder = "shaderpacks"
            } else if hasPackMcmeta && hasAssets {
                targetFolder = "resourcepacks"
            } else if hasPackMcmeta && hasData {
                targetFolder = "datapacks"
            } else {
                continue
            }

            let targetDir = minecraftDirectory.appendingPathComponent(targetFolder)
            let dest = targetDir.appendingPathComponent(fileName)
            do {
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path(percentEncoded: false)) {
                    try fm.removeItem(at: dest)
                }
                try fm.moveItem(at: fileURL, to: dest)
                logger.info("Moved misplaced \(fileName) from mods/ to \(targetFolder)/")
            } catch {
                logger.error("Failed to move \(fileName) to \(targetFolder)/: \(error.localizedDescription)")
            }
        }
    }

    /// Empty when the archive cannot be read.
    private static func getZipEntries(path: String) -> [String] {
        do {
            return try ZipCompat.listEntries(in: URL(fileURLWithPath: path))
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        } catch {
            logger.error("Could not list \(path): \(error.localizedDescription)")
            return []
        }
    }

    private static func grantReadPermissions(to directory: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
            return
        }
        setPermissions(0o755, at: directory)
        while let fileURL = enumerator.nextObject() as? URL {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: fileURL.path(percentEncoded: false), isDirectory: &isDir) {
                setPermissions(isDir.boolValue ? 0o755 : 0o644, at: fileURL)
            }
        }
    }

    private static func setPermissions(_ permissions: Int, at url: URL) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path(percentEncoded: false))
        } catch {
            logger.error("Could not set permissions on \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
