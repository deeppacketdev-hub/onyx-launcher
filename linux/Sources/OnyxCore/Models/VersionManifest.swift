import Foundation

// MARK: - version_manifest_v2.json

struct VersionManifest: Codable {
    let latest: LatestVersions
    let versions: [VersionEntry]
}

struct LatestVersions: Codable {
    let release: String
    let snapshot: String
}

struct VersionEntry: Codable, Identifiable {
    let id: String
    let type: VersionType
    let url: String
    let time: String
    let releaseTime: String
    let sha1: String
    let complianceLevel: Int?
}

enum VersionType: String, Codable {
    case release
    case snapshot
    case oldBeta = "old_beta"
    case oldAlpha = "old_alpha"
}

// MARK: - Version JSON, e.g. 1.20.4.json

struct VersionDetail: Codable {
    let id: String
    let inheritsFrom: String?
    let type: VersionType
    let mainClass: String
    let minecraftArguments: String?  // Before 1.13
    let arguments: GameArguments?    // 1.13 and newer
    let libraries: [Library]
    let downloads: VersionDownloads?
    let assetIndex: AssetIndexInfo?
    let assets: String?
    let javaVersion: JavaVersionInfo?
    let logging: LoggingConfig?
    /// Not in the JSON. `AppleSiliconLWJGL.apply` sets it when it swaps the LWJGL libraries
    var appleSiliconLWJGLOverride = false

    private enum CodingKeys: String, CodingKey {
        case id, inheritsFrom, type, mainClass, minecraftArguments, arguments, libraries, downloads, assetIndex, assets
        case javaVersion, logging
    }

    func replacingLibraries(_ libraries: [Library]) -> VersionDetail {
        var copy = VersionDetail(
            id: id, inheritsFrom: inheritsFrom, type: type, mainClass: mainClass,
            minecraftArguments: minecraftArguments, arguments: arguments, libraries: libraries, downloads: downloads,
            assetIndex: assetIndex, assets: assets, javaVersion: javaVersion, logging: logging
        )
        copy.appleSiliconLWJGLOverride = appleSiliconLWJGLOverride
        return copy
    }
}

struct GameArguments: Codable {
    let game: [ArgumentValue]?
    let jvm: [ArgumentValue]?
}

enum ArgumentValue: Codable {
    case string(String)
    case conditional(ConditionalArgument)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            let conditional = try container.decode(ConditionalArgument.self)
            self = .conditional(conditional)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .conditional(let value):
            try container.encode(value)
        }
    }
}

struct ConditionalArgument: Codable {
    let rules: [Rule]
    let value: ArgumentStringOrArray

    enum ArgumentStringOrArray: Codable {
        case single(String)
        case multiple([String])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let single = try? container.decode(String.self) {
                self = .single(single)
            } else {
                let array = try container.decode([String].self)
                self = .multiple(array)
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .single(let val): try container.encode(val)
            case .multiple(let arr): try container.encode(arr)
            }
        }

        var values: [String] {
            switch self {
            case .single(let s): return [s]
            case .multiple(let a): return a
            }
        }
    }
}

struct Library: Codable {
    let name: String
    let downloads: LibraryDownloads?
    let rules: [Rule]?
    let natives: [String: String]?
    let url: String?  // Maven repository, for mod loader libraries
}

struct LibraryDownloads: Codable {
    let artifact: LibraryArtifact?
    let classifiers: [String: LibraryArtifact]?
}

struct LibraryArtifact: Codable {
    let path: String
    let sha1: String
    let size: Int
    let url: String
}

struct Rule: Codable {
    let action: String  // "allow" or "disallow"
    let os: OSRule?
    let features: [String: Bool]?
}

struct OSRule: Codable {
    let name: String?
    let arch: String?
    let version: String?
}

struct VersionDownloads: Codable {
    let client: DownloadInfo
    let server: DownloadInfo?
    let clientMappings: DownloadInfo?
    let serverMappings: DownloadInfo?

    enum CodingKeys: String, CodingKey {
        case client
        case server
        case clientMappings = "client_mappings"
        case serverMappings = "server_mappings"
    }
}

struct DownloadInfo: Codable {
    let sha1: String
    let size: Int
    let url: String
}

struct AssetIndexInfo: Codable {
    let id: String
    let sha1: String
    let size: Int
    let totalSize: Int
    let url: String
}

struct AssetIndex: Codable {
    let objects: [String: AssetObject]
    let virtual: Bool?            // 1.6 to 1.7.2: the game reads assets/virtual/{id}/
    let mapToResources: Bool?     // Before 1.6: the game reads {gameDir}/resources/

    enum CodingKeys: String, CodingKey {
        case objects, virtual
        case mapToResources = "map_to_resources"
    }
}

struct AssetObject: Codable {
    let hash: String
    let size: Int

    /// Mojang's asset server and the local store both group files by the first two characters of the hash
    var hashPrefix: String {
        String(hash.prefix(2))
    }
}

struct JavaVersionInfo: Codable {
    let component: String
    let majorVersion: Int
}

struct LoggingConfig: Codable {
    let client: ClientLogging?
}

struct ClientLogging: Codable {
    let argument: String
    let file: LogFile
    let type: String
}

struct LogFile: Codable {
    let id: String
    let sha1: String
    let size: Int
    let url: String
}
