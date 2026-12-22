import Foundation

struct InstalledModpackMeta: Codable, Identifiable, Equatable, Sendable {
    var id: String // Modrinth project id, or "cf-{modId}"
    var name: String
    var versionName: String?
    var iconUrl: String?
    var source: String // "Modrinth" | "CurseForge"
    var installedAt: Date
    var fileCount: Int?
    var summary: String?
    /// The files the pack installed, relative to `.minecraft`, like "mods/sodium.jar". Nil in files from older versions
    var files: [String]? = nil
}

/// One Minecraft installation: its version, loader and settings. Saved as `instance.json`.
struct Instance: Identifiable, Codable, Equatable {
    /// Unique per folder. A copied folder has the same instance.json, so `InstanceStore` gives it a new id
    var id: UUID
    var name: String
    var minecraftVersion: String
    var modLoader: ModLoaderType?
    var modLoaderVersion: String?
    var ramMB: Int
    var javaPath: String?
    var javaMajorVersion: Int?
    var jvmArguments: [String]
    var customIconPath: String?
    var createdAt: Date
    var lastPlayedAt: Date?
    var status: InstanceStatus
    var totalPlayTime: TimeInterval
    var lastSessionTime: TimeInterval
    var installedModrinthFiles: [String: String]?
    var installedCFMeta: [String: [String]]?  // key: "cf-{modId}", value: [fileName, title, iconUrl]
    var installedModpacks: [InstalledModpackMeta]?
    var gameWidth: Int?
    var gameHeight: Int?
    var fullscreen: Bool
    var autoJoinServer: String?
    var autoJoinPort: Int?
    var folderName: String?
    /// Run the original x86_64 LWJGL under Rosetta 2, not the arm64 one from `AppleSiliconLWJGL`. Only matters on
    /// Apple Silicon with Minecraft 1.14-1.18.2
    var forceRosetta = false
    /// The player has seen the `HeapAdvice` warning and does not want it again
    var skipsMemoryWarning = false

    init(
        id: UUID = UUID(),
        name: String,
        minecraftVersion: String,
        modLoader: ModLoaderType? = nil,
        modLoaderVersion: String? = nil,
        ramMB: Int = 4096,
        javaPath: String? = nil,
        javaMajorVersion: Int? = nil,
        jvmArguments: [String] = [],
        customIconPath: String? = nil,
        createdAt: Date = Date(),
        lastPlayedAt: Date? = nil,
        status: InstanceStatus = .ready,
        totalPlayTime: TimeInterval = 0,
        lastSessionTime: TimeInterval = 0,
        installedModrinthFiles: [String: String]? = nil,
        installedCFMeta: [String: [String]]? = nil,
        installedModpacks: [InstalledModpackMeta]? = nil,
        gameWidth: Int? = nil,
        gameHeight: Int? = nil,
        fullscreen: Bool = false,
        autoJoinServer: String? = nil,
        autoJoinPort: Int? = nil,
        folderName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.minecraftVersion = minecraftVersion
        self.modLoader = modLoader
        self.modLoaderVersion = modLoaderVersion
        self.ramMB = ramMB
        self.javaPath = javaPath
        self.javaMajorVersion = javaMajorVersion
        self.jvmArguments = jvmArguments
        self.customIconPath = customIconPath
        self.createdAt = createdAt
        self.lastPlayedAt = lastPlayedAt
        self.status = status
        self.totalPlayTime = totalPlayTime
        self.lastSessionTime = lastSessionTime
        self.installedModrinthFiles = installedModrinthFiles
        self.installedCFMeta = installedCFMeta
        self.installedModpacks = installedModpacks
        self.gameWidth = gameWidth
        self.gameHeight = gameHeight
        self.fullscreen = fullscreen
        self.autoJoinServer = autoJoinServer
        self.autoJoinPort = autoJoinPort
        self.folderName = folderName ?? Instance.generateSafeFolderName(from: name, id: id)
    }

    // Files from older versions lack the newer fields
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        minecraftVersion = try c.decode(String.self, forKey: .minecraftVersion)
        modLoader = try c.decodeIfPresent(ModLoaderType.self, forKey: .modLoader)
        modLoaderVersion = try c.decodeIfPresent(String.self, forKey: .modLoaderVersion)
        ramMB = try c.decodeIfPresent(Int.self, forKey: .ramMB) ?? 4096
        javaPath = try c.decodeIfPresent(String.self, forKey: .javaPath)
        javaMajorVersion = try c.decodeIfPresent(Int.self, forKey: .javaMajorVersion)
        jvmArguments = try c.decodeIfPresent([String].self, forKey: .jvmArguments) ?? []
        customIconPath = try c.decodeIfPresent(String.self, forKey: .customIconPath)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        status = try c.decodeIfPresent(InstanceStatus.self, forKey: .status) ?? .ready
        totalPlayTime = try c.decodeIfPresent(TimeInterval.self, forKey: .totalPlayTime) ?? 0
        lastSessionTime = try c.decodeIfPresent(TimeInterval.self, forKey: .lastSessionTime) ?? 0
        installedModrinthFiles = try c.decodeIfPresent([String: String].self, forKey: .installedModrinthFiles)
        installedCFMeta = try c.decodeIfPresent([String: [String]].self, forKey: .installedCFMeta)
        installedModpacks = try c.decodeIfPresent([InstalledModpackMeta].self, forKey: .installedModpacks)
        gameWidth = try c.decodeIfPresent(Int.self, forKey: .gameWidth)
        gameHeight = try c.decodeIfPresent(Int.self, forKey: .gameHeight)
        fullscreen = try c.decodeIfPresent(Bool.self, forKey: .fullscreen) ?? false
        autoJoinServer = try c.decodeIfPresent(String.self, forKey: .autoJoinServer)
        autoJoinPort = try c.decodeIfPresent(Int.self, forKey: .autoJoinPort)
        folderName = try c.decodeIfPresent(String.self, forKey: .folderName)
        forceRosetta = try c.decodeIfPresent(Bool.self, forKey: .forceRosetta) ?? false
        skipsMemoryWarning = try c.decodeIfPresent(Bool.self, forKey: .skipsMemoryWarning) ?? false
    }

    /// The folder that holds `.minecraft`
    var directoryName: String {
        if let stored = folderName, !stored.isEmpty {
            return stored
        }
        let dangerous = CharacterSet(charactersIn: "/\\:*?\"<>|~")
        let sanitized = name
            .components(separatedBy: dangerous)
            .joined(separator: "-")
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let safe = sanitized.hasPrefix(".") ? "_\(sanitized)" : sanitized
        return safe.isEmpty ? "Instance" : safe
    }

    /// ASCII only: Java fails to parse some paths with other characters.
    static func generateSafeFolderName(from name: String, id: UUID) -> String {
        var latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        latin = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        
        let allowedChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let filtered = String(latin.unicodeScalars.filter { allowedChars.contains($0) && $0.isASCII })
        
        var sanitized = filtered
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "--", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        
        if sanitized.hasPrefix(".") {
            sanitized = "_\(sanitized)"
        }
        
        if sanitized.isEmpty {
            return "Instance-\(id.uuidString.prefix(8))"
        } else {
            let shortHash = id.uuidString.prefix(8)
            return "\(sanitized.lowercased())-\(shortHash)"
        }
    }
}

extension Instance {
    func baseDirectory(in instancesRoot: URL) -> URL {
        instancesRoot.appendingPathComponent(directoryName)
    }
}

enum InstanceStatus: String, Codable {
    case ready = "Ready"
    case notDownloaded = "NotDownloaded"
    case preparing = "Preparing"
    case downloading = "Downloading"
    case running = "Running"
    case stopping = "Stopping"
    case stopped = "Stopped"
    case crashed = "Crashed"

    var displayName: String { rawValue }
}

enum ModLoaderType: String, Codable, CaseIterable, Identifiable {
    case fabric = "fabric"
    case quilt = "quilt"
    case forge = "forge"
    case neoforge = "neoforge"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fabric: return "Fabric"
        case .quilt: return "Quilt"
        case .forge: return "Forge"
        case .neoforge: return "NeoForge"
        }
    }
}
