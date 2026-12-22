import Foundation
import AppKit
import OSLog
import CryptoKit

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModJarMetadataExtractor")

/// Reads icons and mod ids straight from the files, without asking an online catalog.
final class ModJarMetadataExtractor: Sendable {
    static let shared = ModJarMetadataExtractor()

    private let cacheDirectory: URL

    init() {
        let fm = FileManager.default
        let baseCache = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        self.cacheDirectory = baseCache
            .appendingPathComponent(AppDataManager.defaultDirectoryName, isDirectory: true)
            .appendingPathComponent("mod_icons", isDirectory: true)
        
        try? fm.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    /// Takes a jar, a zip (resource pack, shader pack, data pack) or a folder (world, unpacked pack).
    /// Returns the path of an image file.
    func extractIcon(from fileURL: URL) async -> String? {
        let path = fileURL.path(percentEncoded: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return nil }

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            let candidates = ["icon.png", "pack.png", "logo.png", "icon.jpg", "pack.jpg"]
            for candidate in candidates {
                let candidateURL = fileURL.appendingPathComponent(candidate)
                if fm.fileExists(atPath: candidateURL.path(percentEncoded: false)) {
                    return candidateURL.path(percentEncoded: false)
                }
            }
            return nil
        }

        let ext = fileURL.pathExtension.lowercased()
        guard ext == "jar" || ext == "zip" || ext == "mrpack" || fileURL.lastPathComponent.lowercased().contains(".jar") || fileURL.lastPathComponent.lowercased().contains(".zip") else {
            return nil
        }

        // Cached by file name only, so files with the same name share one icon
        let hash = SHA256.hash(data: Data(fileURL.lastPathComponent.utf8))
        let hashString = hash.compactMap { String(format: "%02x", $0) }.joined()
        let cachedFileURL = cacheDirectory.appendingPathComponent("\(hashString).png")
        let cachedPath = cachedFileURL.path(percentEncoded: false)

        if fm.fileExists(atPath: cachedPath) {
            return cachedPath
        }

        return await Task.detached(priority: .utility) { [cacheDirectory = self.cacheDirectory] () -> String? in
            do {
                // -Z1 prints one entry name per line
                let listProcess = Process()
                listProcess.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                listProcess.arguments = ["-Z1", path]
                
                let pipe = Pipe()
                listProcess.standardOutput = pipe
                listProcess.standardError = Pipe()
                
                try listProcess.run()
                let listData = pipe.fileHandleForReading.readDataToEndOfFile()
                listProcess.waitUntilExit()
                
                guard listProcess.terminationStatus == 0,
                      let listString = String(data: listData, encoding: .utf8) else {
                    return nil
                }
                
                let entries = listString.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                
                var iconEntryPath: String?

                // Resource packs, shaders, data packs and worlds keep the image at the root
                if entries.contains("pack.png") {
                    iconEntryPath = "pack.png"
                } else if entries.contains("icon.png") {
                    iconEntryPath = "icon.png"
                } else if entries.contains("logo.png") {
                    iconEntryPath = "logo.png"
                }
                
                if iconEntryPath == nil && entries.contains("fabric.mod.json") {
                    if let fabricData = Self.readFileFromZip(jarPath: path, entry: "fabric.mod.json"),
                       let json = try? JSONSerialization.jsonObject(with: fabricData) as? [String: Any] {
                        if let icon = json["icon"] as? String {
                            iconEntryPath = icon
                        } else if let iconDict = json["icon"] as? [String: String], let first = iconDict.values.first {
                            iconEntryPath = first
                        }
                    }
                }
                
                // META-INF/mods.toml or META-INF/neoforge.mods.toml
                if iconEntryPath == nil, let tomlEntry = entries.first(where: { $0.hasSuffix("mods.toml") }) {
                    if let tomlData = Self.readFileFromZip(jarPath: path, entry: tomlEntry),
                       let tomlStr = String(data: tomlData, encoding: .utf8) {
                        let lines = tomlStr.components(separatedBy: .newlines)
                        for line in lines {
                            let trimmed = line.trimmingCharacters(in: .whitespaces)
                            if trimmed.starts(with: "logoFile") {
                                let parts = trimmed.components(separatedBy: "=")
                                if parts.count >= 2 {
                                    let logo = parts[1].trimmingCharacters(in: .whitespaces)
                                        .replacingOccurrences(of: "\"", with: "")
                                        .replacingOccurrences(of: "'", with: "")
                                    if !logo.isEmpty {
                                        iconEntryPath = logo
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
                
                // No icon declared, or the declared one is not in the archive: try the usual names
                if iconEntryPath.map({ !entries.contains($0) }) ?? true {
                    if let found = entries.first(where: {
                        let lower = $0.lowercased()
                        return (lower.hasPrefix("assets/") || lower.contains("/assets/")) && lower.hasSuffix("/icon.png")
                    }) {
                        iconEntryPath = found
                    } else if let found = entries.first(where: {
                        let lower = $0.lowercased()
                        return (lower.hasPrefix("assets/") || lower.contains("/assets/")) && lower.hasSuffix("/logo.png")
                    }) {
                        iconEntryPath = found
                    } else if let found = entries.first(where: {
                        let lower = $0.lowercased()
                        return lower.hasSuffix("pack.png") || lower.hasSuffix("icon.png")
                    }) {
                        iconEntryPath = found
                    }
                }
                
                guard let targetEntry = iconEntryPath,
                      let imageData = Self.readFileFromZip(jarPath: path, entry: targetEntry) else {
                    return nil
                }
                
                guard NSImage(data: imageData) != nil else { return nil }
                
                try imageData.write(to: cachedFileURL, options: .atomic)
                return cachedPath
            } catch {
                logger.debug("Icon extraction failed for \(fileURL.lastPathComponent): \(error.localizedDescription)")
                return nil
            }
        }.value
    }

    // MARK: - Mod ids

    /// Ids the jar declares or provides, normalized with `InstalledModIndex.normalizeId`.
    /// The first metadata file with any ids wins. Old Forge mods have `mcmod.info`.
    /// Runs `unzip` and blocks, so call it off the main actor.
    static func modIds(inJarAt url: URL) -> Set<String> {
        let path = url.path(percentEncoded: false)
        if let data = readFileFromZip(jarPath: path, entry: "fabric.mod.json") {
            let ids = parseFabricModIds(data)
            if !ids.isEmpty { return ids }
        }
        if let data = readFileFromZip(jarPath: path, entry: "quilt.mod.json") {
            let ids = parseQuiltModIds(data)
            if !ids.isEmpty { return ids }
        }
        for entry in ["META-INF/neoforge.mods.toml", "META-INF/mods.toml"] {
            if let data = readFileFromZip(jarPath: path, entry: entry), let text = String(data: data, encoding: .utf8) {
                let ids = parseModsTomlIds(text)
                if !ids.isEmpty { return ids }
            }
        }
        if let data = readFileFromZip(jarPath: path, entry: "mcmod.info") {
            return parseMcmodInfoIds(data)
        }
        return []
    }

    static func parseFabricModIds(_ data: Data) -> Set<String> {
        guard let json = jsonObject(data) as? [String: Any] else { return [] }
        var ids = Set<String>()
        if let id = json["id"] as? String { ids.insert(InstalledModIndex.normalizeId(id)) }
        if let provides = json["provides"] as? [String] {
            ids.formUnion(provides.map(InstalledModIndex.normalizeId))
        }
        return ids.filter { !$0.isEmpty }
    }

    static func parseQuiltModIds(_ data: Data) -> Set<String> {
        guard let json = jsonObject(data) as? [String: Any],
              let loader = json["quilt_loader"] as? [String: Any] else { return [] }
        var ids = Set<String>()
        if let id = loader["id"] as? String { ids.insert(InstalledModIndex.normalizeId(id)) }
        if let provides = loader["provides"] as? [Any] {
            for entry in provides {
                if let id = entry as? String {
                    ids.insert(InstalledModIndex.normalizeId(id))
                } else if let dict = entry as? [String: Any], let id = dict["id"] as? String {
                    ids.insert(InstalledModIndex.normalizeId(id))
                }
            }
        }
        return ids.filter { !$0.isEmpty }
    }

    /// Only `[[mods]]` tables count. Dependency tables have a `modId` too, for example "minecraft".
    static func parseModsTomlIds(_ text: String) -> Set<String> {
        var ids = Set<String>()
        var inModsTable = false
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inModsTable = line.replacingOccurrences(of: " ", with: "") == "[[mods]]"
                continue
            }
            guard inModsTable, line.hasPrefix("modId") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "modId" else { continue }
            let raw = parts[1].trimmingCharacters(in: .whitespaces)
            var value: String
            if let quote = raw.first, quote == "\"" || quote == "'" {
                let body = raw.dropFirst()
                value = String(body.prefix { $0 != quote })
            } else {
                value = String(raw.prefix { $0 != "#" }).trimmingCharacters(in: .whitespaces)
            }
            value = value.trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { ids.insert(InstalledModIndex.normalizeId(value)) }
        }
        return ids
    }

    static func parseMcmodInfoIds(_ data: Data) -> Set<String> {
        let object = jsonObject(data)
        let list: [[String: Any]]
        if let array = object as? [[String: Any]] {
            list = array
        } else if let dict = object as? [String: Any], let modList = dict["modList"] as? [[String: Any]] {
            list = modList
        } else {
            return []
        }
        return Set(list.compactMap { ($0["modid"] as? String).map(InstalledModIndex.normalizeId) }.filter { !$0.isEmpty })
    }

    private static func jsonObject(_ data: Data) -> Any? {
        do {
            return try JSONSerialization.jsonObject(with: data, options: [.json5Allowed, .fragmentsAllowed])
        } catch {
            logger.debug("Unreadable mod metadata JSON: \(error.localizedDescription)")
            return nil
        }
    }

    private static func readFileFromZip(jarPath: String, entry: String) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", jarPath, entry]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, !data.isEmpty else { return nil }
            return data
        } catch {
            return nil
        }
    }
}
