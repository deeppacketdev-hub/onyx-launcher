import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModLoaderService")

struct LoaderVersion: Identifiable, Codable, Sendable {
    var id: String { version }
    let version: String
    let stable: Bool
}

struct LoaderAvailability: Sendable {
    let loaderType: ModLoaderType
    let available: Bool
    let versions: [LoaderVersion]
    var isLoading: Bool = false
}

// MARK: - API responses

struct FabricLoaderEntry: Codable, Sendable {
    let loader: FabricLoaderInfo
}

struct FabricLoaderInfo: Codable, Sendable {
    let version: String
    let stable: Bool?
}

struct ForgePromotions: Codable, Sendable {
    let promos: [String: String]
}

struct NeoForgeMavenResponse: Codable, Sendable {
    let versions: [String]
}

// MARK: - Service

@MainActor
@Observable
final class ModLoaderService {
    var availability: [ModLoaderType: LoaderAvailability] = [:]
    var isChecking = false
    var selectedLoaderVersions: [ModLoaderType: String] = [:]

    // Both lists cover every Minecraft version, so one request is enough
    private var forgePromotions: ForgePromotions?
    private var neoforgeVersions: [String] = []

    /// The Minecraft version that `availability` and `selectedLoaderVersions` belong to.
    private(set) var checkedGameVersion: String?
    private var checkGeneration = 0

    /// Only the latest call publishes its results. A slow check of an earlier pick would otherwise
    /// overwrite the loader versions of the current one.
    func checkAvailability(for gameVersion: String) async {
        checkGeneration += 1
        let generation = checkGeneration
        isChecking = true
        selectedLoaderVersions = [:]
        checkedGameVersion = gameVersion

        for loader in ModLoaderType.allCases {
            availability[loader] = LoaderAvailability(
                loaderType: loader,
                available: false,
                versions: [],
                isLoading: true
            )
        }

        async let fabricResult = checkFabric(gameVersion: gameVersion)
        async let quiltResult = checkQuilt(gameVersion: gameVersion)
        async let forgeResult = checkForge(gameVersion: gameVersion)
        async let neoforgeResult = checkNeoForge(gameVersion: gameVersion)

        let results = await [
            ModLoaderType.fabric: fabricResult,
            ModLoaderType.quilt: quiltResult,
            ModLoaderType.forge: forgeResult,
            ModLoaderType.neoforge: neoforgeResult
        ]

        guard generation == checkGeneration else { return }

        for (loader, result) in results {
            availability[loader] = result
            if result.available, let stable = result.versions.first(where: { $0.stable }) ?? result.versions.first {
                selectedLoaderVersions[loader] = stable.version
            }
        }

        isChecking = false
    }

    /// Nil while a check is running, or if the last one was for another Minecraft version.
    func selectedLoaderVersion(_ loader: ModLoaderType, for gameVersion: String) -> String? {
        guard !isChecking, checkedGameVersion == gameVersion else { return nil }
        return selectedLoaderVersions[loader]
    }

    func fabricProfileURL(gameVersion: String, loaderVersion: String) -> URL? {
        URL(string: "https://meta.fabricmc.net/v2/versions/loader/\(gameVersion)/\(loaderVersion)/profile/json")
    }

    func quiltProfileURL(gameVersion: String, loaderVersion: String) -> URL? {
        URL(string: "https://meta.quiltmc.org/v3/versions/loader/\(gameVersion)/\(loaderVersion)/profile/json")
    }

    func downloadLoaderProfile(loader: ModLoaderType, gameVersion: String, loaderVersion: String) async throws -> Data {
        let url: URL?
        switch loader {
        case .fabric:
            url = fabricProfileURL(gameVersion: gameVersion, loaderVersion: loaderVersion)
        case .quilt:
            url = quiltProfileURL(gameVersion: gameVersion, loaderVersion: loaderVersion)
        case .forge, .neoforge:
            // These come as installer jars, see ForgeInstaller
            throw ModLoaderError.notImplemented(loader.displayName)
        }

        guard let profileURL = url else {
            throw ModLoaderError.invalidURL
        }

        let (data, response) = try await URLSession.onyxSession.data(from: profileURL)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw ModLoaderError.profileDownloadFailed(loader.displayName)
        }

        return data
    }

    /// NeoForge builds for exactly this Minecraft version, newest first.
    /// Minecraft 1.20.4 -> "20.4.x", 1.21 -> "21.0.x", 26.1 -> "26.1.0.x", 26.1.2 -> "26.1.2.x".
    /// A "+" marks a build for a snapshot or pre-release, like "26.1.0.0-alpha.1+snapshot-1". Those are left out.
    nonisolated static func neoForgeVersions(for gameVersion: String, from allVersions: [String]) -> [String] {
        let parts = gameVersion.split(separator: ".").map(String.init)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return [] }
        let prefix: String
        if parts[0] == "1" {
            prefix = "\(parts[1]).\(parts.count > 2 ? parts[2] : "0")."
        } else {
            prefix = "\(parts[0]).\(parts[1]).\(parts.count > 2 ? parts[2] : "0")."
        }
        let matching = allVersions.filter { version in
            guard version.hasPrefix(prefix), !version.contains("+") else { return false }
            // A build number has to follow the prefix, as in "26.1.0.5-beta"
            let rest = version.dropFirst(prefix.count)
            return rest.first?.isNumber == true
        }
        return matching.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    // MARK: - Checks

    private func checkFabric(gameVersion: String) async -> LoaderAvailability {
        do {
            let url = URL(string: "https://meta.fabricmc.net/v2/versions/loader/\(gameVersion)")!
            let (data, response) = try await URLSession.onyxSession.data(from: url)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return LoaderAvailability(loaderType: .fabric, available: false, versions: [])
            }

            let entries = try JSONDecoder().decode([FabricLoaderEntry].self, from: data)
            if entries.isEmpty {
                return LoaderAvailability(loaderType: .fabric, available: false, versions: [])
            }

            let versions = entries.map { LoaderVersion(version: $0.loader.version, stable: $0.loader.stable ?? true) }
            let sortedVersions = versions.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
            return LoaderAvailability(loaderType: .fabric, available: true, versions: sortedVersions)
        } catch {
            logger.error("Fabric check failed: \(error.localizedDescription)")
            return LoaderAvailability(loaderType: .fabric, available: false, versions: [])
        }
    }

    private func checkQuilt(gameVersion: String) async -> LoaderAvailability {
        do {
            let url = URL(string: "https://meta.quiltmc.org/v3/versions/loader/\(gameVersion)")!
            let (data, response) = try await URLSession.onyxSession.data(from: url)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                return LoaderAvailability(loaderType: .quilt, available: false, versions: [])
            }

            let entries = try JSONDecoder().decode([FabricLoaderEntry].self, from: data)
            if entries.isEmpty {
                return LoaderAvailability(loaderType: .quilt, available: false, versions: [])
            }

            let versions = entries.map {
                LoaderVersion(
                    version: $0.loader.version,
                    stable: $0.loader.stable ?? (!$0.loader.version.contains("-beta") && !$0.loader.version.contains("-alpha"))
                )
            }
            let sortedVersions = versions.sorted { $0.version.compare($1.version, options: .numeric) == .orderedDescending }
            return LoaderAvailability(loaderType: .quilt, available: true, versions: sortedVersions)
        } catch {
            logger.error("Quilt check failed: \(error.localizedDescription)")
            return LoaderAvailability(loaderType: .quilt, available: false, versions: [])
        }
    }

    private func checkForge(gameVersion: String) async -> LoaderAvailability {
        do {
            if forgePromotions == nil {
                let url = URL(string: "https://files.minecraftforge.net/net/minecraftforge/forge/promotions_slim.json")!
                let (data, response) = try await URLSession.onyxSession.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    return LoaderAvailability(loaderType: .forge, available: false, versions: [])
                }
                forgePromotions = try JSONDecoder().decode(ForgePromotions.self, from: data)
            }

            guard let promos = forgePromotions else {
                return LoaderAvailability(loaderType: .forge, available: false, versions: [])
            }

            let recommendedKey = "\(gameVersion)-recommended"
            let latestKey = "\(gameVersion)-latest"

            var versions: [LoaderVersion] = []

            if let recommended = promos.promos[recommendedKey] {
                versions.append(LoaderVersion(version: "\(gameVersion)-\(recommended)", stable: true))
            }
            if let latest = promos.promos[latestKey] {
                let latestFull = "\(gameVersion)-\(latest)"
                if !versions.contains(where: { $0.version == latestFull }) {
                    versions.append(LoaderVersion(version: latestFull, stable: false))
                }
            }

            return LoaderAvailability(
                loaderType: .forge,
                available: !versions.isEmpty,
                versions: versions
            )
        } catch {
            logger.error("Forge check failed: \(error.localizedDescription)")
            return LoaderAvailability(loaderType: .forge, available: false, versions: [])
        }
    }

    private func checkNeoForge(gameVersion: String) async -> LoaderAvailability {
        do {
            if neoforgeVersions.isEmpty {
                let url = URL(string: "https://maven.neoforged.net/api/maven/versions/releases/net/neoforged/neoforge")!
                let (data, response) = try await URLSession.onyxSession.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    return LoaderAvailability(loaderType: .neoforge, available: false, versions: [])
                }
                let mavenResponse = try JSONDecoder().decode(NeoForgeMavenResponse.self, from: data)
                neoforgeVersions = mavenResponse.versions
            }

            let matching = Self.neoForgeVersions(for: gameVersion, from: neoforgeVersions)
                .map { LoaderVersion(version: $0, stable: !$0.contains("-beta") && !$0.contains("-alpha")) }

            return LoaderAvailability(
                loaderType: .neoforge,
                available: !matching.isEmpty,
                versions: matching
            )
        } catch {
            logger.error("NeoForge check failed: \(error.localizedDescription)")
            return LoaderAvailability(loaderType: .neoforge, available: false, versions: [])
        }
    }
}

enum ModLoaderError: LocalizedError {
    case notImplemented(String)
    case invalidURL
    case profileDownloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .notImplemented(let name): return "\(name) installation is not yet implemented"
        case .invalidURL: return "Invalid loader profile URL"
        case .profileDownloadFailed(let name): return "Failed to download \(name) profile"
        }
    }
}
