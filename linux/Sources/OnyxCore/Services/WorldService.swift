import Foundation
import Observation
#if canImport(OSLog)
import OSLog
#endif
#if canImport(zlib)
import zlib
#elseif canImport(COnyxZlib)
import COnyxZlib
#endif

private let worldLogger = Logger(subsystem: "com.onyx.launcher", category: "WorldService")

struct WorldItem: Identifiable, Hashable, Sendable {
    let id: UUID
    let folderURL: URL
    let name: String
    let instanceId: UUID
    let instanceName: String
    let lastPlayed: Date
    var sizeBytes: Int64? // nil until it is counted

    func hash(into hasher: inout Hasher) {
        hasher.combine(folderURL)
    }

    static func ==(lhs: WorldItem, rhs: WorldItem) -> Bool {
        lhs.folderURL == rhs.folderURL
    }
}

@MainActor
@Observable
final class WorldService {
    var worlds: [WorldItem] = []
    var isLoading = false
    
    // By world folder, so a reload can cancel the old count
    private var sizeTasks: [URL: Task<Void, Never>] = [:]

    init() {}

    /// Also imports world zips that were dropped into saves/.
    func loadWorlds(instances: [Instance], instancesRoot: URL) async {
        isLoading = true
        
        let instanceData = instances.map { (id: $0.id, name: $0.name, directoryName: $0.directoryName) }
        
        let items = await Task.detached(priority: .userInitiated) { () -> [WorldItem] in
            var foundItems: [WorldItem] = []
            let fm = FileManager.default

            for data in instanceData {
                let savesDir = instancesRoot
                    .appendingPathComponent(data.directoryName)
                    .appendingPathComponent(".minecraft")
                    .appendingPathComponent("saves")

                guard fm.fileExists(atPath: savesDir.path(percentEncoded: false)) else {
                    continue
                }

                do {
                    let initialEntries = try fm.contentsOfDirectory(
                        at: savesDir,
                        includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    )

                    for entry in initialEntries {
                        var isDir: ObjCBool = false
                        if fm.fileExists(atPath: entry.path(percentEncoded: false), isDirectory: &isDir), !isDir.boolValue {
                            if entry.pathExtension.lowercased() == "zip" {
                                // Only a clean extraction counts. The zip then goes to the Trash,
                                // and if anything fails it stays where it is.
                                do {
                                    try await Self.installWorld(from: entry, to: savesDir, allowUnzipWarnings: false)
                                } catch {
                                    worldLogger.error("Auto-import of \(entry.lastPathComponent) failed, leaving the archive in place: \(error.localizedDescription)")
                                    continue
                                }
                                do {
                                    #if os(Linux)
                                    try TrashCompat.trashItem(at: entry)
                                    #else
                                    try fm.trashItem(at: entry, resultingItemURL: nil)
                                    #endif
                                } catch {
                                    worldLogger.error("Imported \(entry.lastPathComponent) but could not move it to the Trash: \(error.localizedDescription)")
                                }
                            }
                        }
                    }

                    let folders = try fm.contentsOfDirectory(
                        at: savesDir,
                        includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                        options: [.skipsHiddenFiles]
                    )

                    for folder in folders {
                        var isDir: ObjCBool = false
                        guard fm.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue else {
                            continue
                        }

                        // level.dat has the real world name, and its date is closer to the last session than the folder's
                        let levelDatURL = folder.appendingPathComponent("level.dat")
                        var displayName = folder.lastPathComponent
                        var lastPlayedDate = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()

                        if fm.fileExists(atPath: levelDatURL.path(percentEncoded: false)) {
                            if let levelDatAttrs = try? fm.attributesOfItem(atPath: levelDatURL.path(percentEncoded: false)),
                               let modDate = levelDatAttrs[.modificationDate] as? Date {
                                lastPlayedDate = modDate
                            }

                            if let levelDatData = try? Data(contentsOf: levelDatURL),
                               let decompressed = decompressGzip(levelDatData),
                               let levelName = extractLevelName(from: decompressed) {
                                displayName = levelName
                            }
                        }

                        let item = WorldItem(
                            id: UUID(),
                            folderURL: folder,
                            name: displayName,
                            instanceId: data.id,
                            instanceName: data.name,
                            lastPlayed: lastPlayedDate,
                            sizeBytes: nil
                        )
                        foundItems.append(item)
                    }
                } catch {
                    worldLogger.error("Failed to read worlds for \(data.name, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }

            return foundItems.sorted { $0.lastPlayed > $1.lastPlayed }
        }.value

        self.worlds = items
        self.isLoading = false
        
        calculateSizes()
    }

    private func calculateSizes() {
        for idx in 0..<worlds.count {
            let world = worlds[idx]
            guard world.sizeBytes == nil else { continue }
            
            sizeTasks[world.folderURL]?.cancel()
            
            sizeTasks[world.folderURL] = Task {
                let size = await Task.detached(priority: .background) { () -> Int64 in
                    calculateFolderSize(url: world.folderURL)
                }.value
                
                if !Task.isCancelled {
                    if let index = self.worlds.firstIndex(where: { $0.folderURL == world.folderURL }) {
                        self.worlds[index].sizeBytes = size
                    }
                }
            }
        }
    }

    func deleteWorld(_ item: WorldItem) async throws {
        sizeTasks[item.folderURL]?.cancel()
        sizeTasks.removeValue(forKey: item.folderURL)
        
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.removeItem(at: item.folderURL)
        }.value
        
        worlds.removeAll { $0.folderURL == item.folderURL }
    }

    /// `copySuffix` is the localized word for "Copy" in the name shown in the game. The folder always gets "Copy".
    func duplicateWorld(_ item: WorldItem, copySuffix: String) async throws {
        let parentDir = item.folderURL.deletingLastPathComponent()
        let originalName = item.folderURL.lastPathComponent
        let fm = FileManager.default
        
        var suffixNumber = 1
        var destURL = parentDir.appendingPathComponent("\(originalName) Copy")
        
        while fm.fileExists(atPath: destURL.path(percentEncoded: false)) {
            suffixNumber += 1
            destURL = parentDir.appendingPathComponent("\(originalName) Copy \(suffixNumber)")
        }
        
        let destination = destURL
        let copyNumber = suffixNumber
        
        try await Task.detached(priority: .userInitiated) {
            try fm.copyItem(at: item.folderURL, to: destination)
            
            let dupLevelDatURL = destination.appendingPathComponent("level.dat")
            guard fm.fileExists(atPath: dupLevelDatURL.path(percentEncoded: false)) else { return }
            
            guard let result = readLevelDatNBT(at: dupLevelDatURL) else { return }
            
            guard case .compound(var root) = result.tag,
                  case .compound(var dataTag) = root["Data"] else { return }
            
            if case .string(let oldLevelName) = dataTag["LevelName"] {
                let suffix = copyNumber > 1 ? " (\(copySuffix) \(copyNumber))" : " (\(copySuffix))"
                let newLevelName = oldLevelName + suffix
                
                dataTag["LevelName"] = .string(newLevelName)
                root["Data"] = .compound(dataTag)
                
                try writeLevelDatNBT(name: result.name, tag: .compound(root), to: dupLevelDatURL)
            }
        }.value
    }

    /// Zips the world into `.minecraft/backups/`.
    func backupWorld(_ item: WorldItem) async throws -> URL {
        let minecraftDir = item.folderURL.deletingLastPathComponent().deletingLastPathComponent()
        let backupsDir = minecraftDir.appendingPathComponent("backups")
        let fm = FileManager.default
        
        if !fm.fileExists(atPath: backupsDir.path(percentEncoded: false)) {
            try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        }
        
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.timeZone = TimeZoneCompat.forFormatters
        let dateString = formatter.string(from: Date())
        
        let cleanName = item.name.components(separatedBy: CharacterSet.alphanumerics.inverted).joined(separator: "_")
        let backupZipURL = backupsDir.appendingPathComponent("\(cleanName)-Backup-\(dateString).zip")
        
        let sourceURL = item.folderURL
        let backupURL = backupZipURL
        try await Task.detached(priority: .userInitiated) {
            do {
                try ZipCompat.zipDirectory(sourceURL, to: backupURL)
            } catch {
                throw NSError(
                    domain: "WorldService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "World backup failed: \(error.localizedDescription)"]
                )
            }
        }.value

        return backupZipURL
    }

    /// Moves the folder that holds `level.dat` into `saves/`, wherever it sits in the zip. A taken name gets a number.
    /// `allowUnzipWarnings` has no effect on Linux, where any problem in the archive is an error.
    @discardableResult
    static func installWorld(from zipURL: URL, to savesDirectory: URL, suggestedName: String? = nil, allowUnzipWarnings: Bool = true) async throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: savesDirectory.path(percentEncoded: false)) {
            try fm.createDirectory(at: savesDirectory, withIntermediateDirectories: true)
        }

        let tempDir = fm.temporaryDirectory.appendingPathComponent("onyx-world-extract-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: tempDir)
        }

        #if os(Linux)
        let extractionDir = tempDir
        do {
            try await Task.detached { try ZipCompat.unzip(zipURL, to: extractionDir) }.value
        } catch {
            throw NSError(
                domain: "WorldService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to unzip world archive: \(error.localizedDescription)"]
            )
        }
        #else
        let unzipProcess = Process()
        unzipProcess.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzipProcess.arguments = ["-o", "-q", zipURL.path(percentEncoded: false), "-d", tempDir.path(percentEncoded: false)]

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            unzipProcess.terminationHandler = { proc in
                if proc.terminationStatus == 0 || (allowUnzipWarnings && proc.terminationStatus == 1) {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(
                        domain: "WorldService",
                        code: Int(proc.terminationStatus),
                        userInfo: [NSLocalizedDescriptionKey: "Failed to unzip world archive (exit code \(proc.terminationStatus))"]
                    ))
                }
            }
            do {
                try unzipProcess.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        #endif

        var worldSourceDir: URL? = nil

        if fm.fileExists(atPath: tempDir.appendingPathComponent("level.dat").path(percentEncoded: false)) {
            worldSourceDir = tempDir
        } else if let enumerator = fm.enumerator(at: tempDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            while let itemURL = enumerator.nextObject() as? URL {
                if itemURL.lastPathComponent == "level.dat" {
                    worldSourceDir = itemURL.deletingLastPathComponent()
                    break
                }
            }
        }

        // No level.dat: take the folder if it is the only thing in the archive
        if worldSourceDir == nil {
            let contents = (try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
            let visible = contents.filter { !$0.lastPathComponent.hasPrefix(".") && !$0.lastPathComponent.hasPrefix("__MACOSX") }
            if visible.count == 1 {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: visible[0].path(percentEncoded: false), isDirectory: &isDir), isDir.boolValue {
                    worldSourceDir = visible[0]
                }
            }
        }

        guard let sourceDir = worldSourceDir else {
            throw NSError(domain: "WorldService", code: 404, userInfo: [NSLocalizedDescriptionKey: "No world contents found in archive."])
        }

        let fallbackName = zipURL.deletingPathExtension().lastPathComponent
        var targetFolderName = suggestedName ?? (sourceDir == tempDir ? fallbackName : sourceDir.lastPathComponent)
        if targetFolderName.isEmpty {
            targetFolderName = fallbackName
        }

        let invalidChars = CharacterSet(charactersIn: ":/\\?%*|\"<>")
        targetFolderName = targetFolderName.components(separatedBy: invalidChars).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        if targetFolderName.isEmpty {
            targetFolderName = "World"
        }

        var finalDest = savesDirectory.appendingPathComponent(targetFolderName)
        var counter = 2
        while fm.fileExists(atPath: finalDest.path(percentEncoded: false)) {
            finalDest = savesDirectory.appendingPathComponent("\(targetFolderName) (\(counter))")
            counter += 1
        }

        if sourceDir == tempDir {
            try fm.createDirectory(at: finalDest, withIntermediateDirectories: true)
            let contents = try fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            for item in contents {
                if item.lastPathComponent.hasPrefix("__MACOSX") || item.lastPathComponent.hasPrefix(".") { continue }
                let destItem = finalDest.appendingPathComponent(item.lastPathComponent)
                try fm.moveItem(at: item, to: destItem)
            }
        } else {
            try fm.moveItem(at: sourceDir, to: finalDest)
        }

        return finalDest
    }
    
    func readWorldSettings(_ item: WorldItem) async throws -> WorldSettings {
        let levelDatURL = item.folderURL.appendingPathComponent("level.dat")
        
        return try await Task.detached(priority: .userInitiated) {
            guard FileManager.default.fileExists(atPath: levelDatURL.path(percentEncoded: false)) else {
                throw NSError(domain: "WorldService", code: 100, userInfo: [
                    NSLocalizedDescriptionKey: "level.dat not found"
                ])
            }
            
            guard let result = readLevelDatNBT(at: levelDatURL) else {
                throw NSError(domain: "WorldService", code: 101, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to parse level.dat NBT data"
                ])
            }
            
            return WorldSettings(rootName: result.name, tag: result.tag)
        }.value
    }
    
    func saveWorldSettings(_ item: WorldItem, settings: WorldSettings) async throws {
        let levelDatURL = item.folderURL.appendingPathComponent("level.dat")
        
        let modifiedNBT = settings.applyToNBT()
        let rootName = settings.rootName
        
        try await Task.detached(priority: .userInitiated) {
            try writeLevelDatNBT(name: rootName, tag: modifiedNBT, to: levelDatURL)
            
            // Every player file in playerdata/ has its own game mode, so change them all
            let playerDataDir = item.folderURL.appendingPathComponent("playerdata")
            let fm = FileManager.default
            if fm.fileExists(atPath: playerDataDir.path(percentEncoded: false)) {
                if let files = try? fm.contentsOfDirectory(at: playerDataDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for fileURL in files {
                        guard fileURL.pathExtension.lowercased() == "dat" else { continue }
                        
                        if let result = readLevelDatNBT(at: fileURL) {
                            if case .compound(var playerRoot) = result.tag {
                                playerRoot["playerGameType"] = .int(settings.gameMode.rawValue)
                                
                                do {
                                    try writeLevelDatNBT(name: result.name, tag: .compound(playerRoot), to: fileURL)
                                } catch {
                                    worldLogger.error("Failed to write player NBT data at \(fileURL.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
                                }
                            }
                        }
                    }
                }
            }
        }.value
    }
}

// MARK: - Helpers

private func calculateFolderSize(url: URL) -> Int64 {
    var size: Int64 = 0
    let fm = FileManager.default
    if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: []) {
        for case let fileURL as URL in enumerator {
            do {
                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey])
                if let fileSize = resourceValues.fileSize {
                    size += Int64(fileSize)
                }
            } catch {
                // Leave unreadable files out of the total
            }
        }
    }
    return size
}

func decompressGzip(_ data: Data) -> Data? {
    guard data.count > 18 else { return nil }
    
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Data? in
        guard let baseAddress = bytes.baseAddress else { return nil }
        
        var stream = z_stream()
        stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(data.count)
        
        let status = inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        
        var decompressed = Data()
        let bufferSize = 65536
        let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        
        while true {
            stream.next_out = buffer
            stream.avail_out = uInt(bufferSize)
            
            let inflateStatus = inflate(&stream, Z_NO_FLUSH)
            if inflateStatus == Z_STREAM_END {
                let count = bufferSize - Int(stream.avail_out)
                decompressed.append(buffer, count: count)
                break
            } else if inflateStatus == Z_OK {
                let count = bufferSize - Int(stream.avail_out)
                decompressed.append(buffer, count: count)
                // A level.dat is a few hundred KB. Stop a gzip bomb before it eats all the memory.
                if decompressed.count > 256 * 1024 * 1024 { return nil }
            } else {
                return nil
            }
        }
        return decompressed
    }
}

func compressGzip(_ data: Data) -> Data? {
    guard !data.isEmpty else { return nil }
    
    return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Data? in
        guard let baseAddress = bytes.baseAddress else { return nil }
        
        var stream = z_stream()
        stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(data.count)
        
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            15 + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        
        var compressed = Data()
        let bufferSize = 65536
        let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        
        while true {
            stream.next_out = buffer
            stream.avail_out = uInt(bufferSize)
            
            let deflateStatus = deflate(&stream, Z_FINISH)
            let count = bufferSize - Int(stream.avail_out)
            if count > 0 {
                compressed.append(buffer, count: count)
            }
            
            if deflateStatus == Z_STREAM_END {
                break
            } else if deflateStatus == Z_OK {
                // More output to come
            } else {
                return nil
            }
        }
        return compressed
    }
}

/// Looks for the raw bytes instead of parsing the whole file: 0x08 (string tag), 0x00 0x09 (name length), "LevelName".
private func extractLevelName(from data: Data) -> String? {
    let pattern: [UInt8] = [0x08, 0x00, 0x09, 0x4C, 0x65, 0x76, 0x65, 0x6C, 0x4E, 0x61, 0x6D, 0x65]
    
    guard data.count > pattern.count else { return nil }
    
    var foundIndex: Int? = nil
    data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
        guard let baseAddress = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        
        for i in 0...(data.count - pattern.count) {
            var match = true
            for j in 0..<pattern.count {
                if baseAddress[i + j] != pattern[j] {
                    match = false
                    break
                }
            }
            if match {
                foundIndex = i
                break
            }
        }
    }
    
    guard let idx = foundIndex else { return nil }
    let valueLengthIdx = idx + pattern.count
    guard valueLengthIdx + 2 <= data.count else { return nil }
    
    let lengthHigh = Int(data[valueLengthIdx])
    let lengthLow = Int(data[valueLengthIdx + 1])
    let stringLength = (lengthHigh << 8) | lengthLow
    
    let stringStartIdx = valueLengthIdx + 2
    guard stringStartIdx + stringLength <= data.count else { return nil }
    
    let stringData = data.subdata(in: stringStartIdx..<(stringStartIdx + stringLength))
    return String(data: stringData, encoding: .utf8)
}
