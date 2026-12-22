import Foundation

// Horizon (https://github.com/horizon-rust/horizon) is Minecraft Java Edition rewritten in Rust.

/// Where Horizon lives on disk: `<base directory>/horizon`.
struct HorizonPaths: Sendable {
    let root: URL

    init(baseDirectory: URL) {
        root = baseDirectory.appendingPathComponent("horizon")
    }

    /// One folder per installed release tag: the unpacked `horizon-macos-arm64/` (`horizon-linux-x86_64/` on Linux).
    var releases: URL { root.appendingPathComponent("releases") }
    /// Archives are downloaded and unpacked here before they move to `releases`.
    var downloads: URL { root.appendingPathComponent("downloads") }
    /// `HORIZON_HOME`: saves, options, logs and the session files.
    var game: URL { root.appendingPathComponent("game") }
    var sessions: URL { game.appendingPathComponent("sessions") }

    func release(_ tag: String) -> URL {
        releases.appendingPathComponent(tag)
    }

    /// The vanilla server jar `horizon-prepare` reads, one per Minecraft version.
    func serverJar(minecraftVersion: String) -> URL {
        root.appendingPathComponent("server-\(minecraftVersion).jar")
    }

    /// `horizon-prepare` uses this version JSON when the one in `--minecraft-dir` is missing or was republished.
    func pinnedManifest(tag: String, minecraftVersion: String) -> URL {
        release(tag).appendingPathComponent(".local/minecraft").appendingPathComponent(minecraftVersion)
            .appendingPathComponent("manifest.json")
    }

    /// A release's prepared resources (`--resources`). They are complete once `horizon-resources.json` exists.
    func resources(tag: String, minecraftVersion: String) -> URL {
        release(tag).appendingPathComponent(".local/horizon-client").appendingPathComponent(minecraftVersion)
    }
}

/// A Horizon build on GitHub with an archive for this platform and signed checksums. `tag` is the version it
/// installs as (`nightly-<date>-<commit>`), not the moving GitHub tag. Releases older than the Nightly have `v*` tags.
struct HorizonRelease: Sendable, Equatable, Codable {
    let tag: String
    let title: String
    let publishedAt: Date?
    let archiveURL: URL
    let archiveName: String
    let archiveSize: Int
    let checksumsURL: URL
    let signatureURL: URL
}

/// A release's `research-lock.json`: the Minecraft version it is pinned to.
struct HorizonResearchLock: Decodable, Sendable {
    struct Minecraft: Decodable, Sendable {
        let version: String
        /// SHA-1 of the version JSON. Mojang sometimes republishes it with a new asset index, so theirs may differ.
        let manifestSHA1: String
        let clientSHA1: String
        let serverSHA1: String
        let javaMajor: Int

        enum CodingKeys: String, CodingKey {
            case version
            case manifestSHA1 = "manifest_sha1"
            case clientSHA1 = "client_sha1"
            case serverSHA1 = "server_sha1"
            case javaMajor = "java_major"
        }
    }

    let minecraft: Minecraft
}

/// What `HorizonService` is busy with.
enum HorizonActivity: Equatable, Sendable {
    case idle
    case checkingForUpdates
    case downloadingRelease(fraction: Double)
    case downloadingGameFiles
    case preparing
    case launching
    case running
}

/// One line of installer, preparation or game output.
struct HorizonLogLine: Identifiable, Sendable {
    let id = UUID()
    let text: String
    let isError: Bool
}

/// `localizationKey` names the message for the user, `detail` is for the log.
enum HorizonError: Error, Equatable, Sendable {
    case unsupportedMac
    case network(String)
    case noMacRelease
    case signatureInvalid
    case checksumMismatch
    case archiveLayout(String)
    case incompatibleClient
    case fileSystem(String)
    case gameFilesFailed(String)
    case javaUnavailable(String)
    case prepareFailed(String)
    case notInstalled
    case notPrepared
    case noMicrosoftAccount
    case signInExpired
    case alreadyRunning
    case busy
    case launchFailed(String)
    case otherGameRunning
    /// Linux only, with the name of the library: `libasound.so.2`, `libudev.so.1`.
    case missingSystemLibrary(String)

    var localizationKey: String {
        switch self {
        #if os(Linux)
        case .unsupportedMac: return "linux.horizon_error_unsupported_arch"
        case .noMacRelease: return "linux.horizon_error_no_linux_release"
        #else
        case .unsupportedMac: return "horizon_error_unsupported_mac"
        case .noMacRelease: return "horizon_error_no_mac_release"
        #endif
        case .network: return "horizon_error_network"
        case .signatureInvalid: return "horizon_error_signature"
        case .checksumMismatch: return "horizon_error_checksum"
        case .archiveLayout: return "horizon_error_archive"
        case .incompatibleClient: return "horizon_error_incompatible"
        case .fileSystem: return "horizon_error_files"
        case .gameFilesFailed: return "horizon_error_game_files"
        case .javaUnavailable: return "horizon_error_java"
        case .prepareFailed: return "horizon_error_prepare"
        case .notInstalled: return "horizon_error_not_installed"
        case .notPrepared: return "horizon_error_not_prepared"
        case .noMicrosoftAccount: return "horizon_error_no_microsoft_account"
        case .signInExpired: return "horizon_error_sign_in_expired"
        case .alreadyRunning: return "horizon_error_already_running"
        case .busy: return "horizon_error_busy"
        case .launchFailed: return "horizon_error_launch"
        case .otherGameRunning: return "horizon_error_java_running"
        case .missingSystemLibrary: return "linux.horizon_error_missing_library"
        }
    }

    var detail: String? {
        switch self {
        case .network(let d), .archiveLayout(let d), .fileSystem(let d), .gameFilesFailed(let d),
             .javaUnavailable(let d), .prepareFailed(let d), .launchFailed(let d),
             .missingSystemLibrary(let d):
            return d
        default:
            return nil
        }
    }
}

extension HorizonError {
    /// Reads what the system's loader prints when it can't start a program: a missing library or a glibc / libstdc++
    /// older than the build needs. Nil for any other output.
    static func fromLoaderOutput(_ text: String) -> HorizonError? {
        let marker = "error while loading shared libraries: "
        for line in text.split(whereSeparator: \.isNewline) {
            if let range = line.range(of: marker) {
                let library = line[range.upperBound...].prefix { $0 != ":" }.trimmingCharacters(in: .whitespaces)
                if !library.isEmpty { return .missingSystemLibrary(library) }
            }
            if line.contains("version `GLIBC") || line.contains("version 'GLIBC") || line.contains("version `GLIBCXX") {
                return .incompatibleClient
            }
        }
        return nil
    }
}
