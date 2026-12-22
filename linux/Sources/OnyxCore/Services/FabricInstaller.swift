import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

private let fabricLogger = Logger(subsystem: "com.onyx.launcher", category: "FabricInstaller")

/// A loader profile. Fabric's and Quilt's meta APIs send the same JSON.
struct FabricProfile: Codable {
    let id: String
    let inheritsFrom: String
    let mainClass: String
    let arguments: FabricArguments
    let libraries: [FabricLibrary]
}

struct FabricArguments: Codable {
    let jvm: [String]?
}

struct FabricLibrary: Codable {
    let name: String
    let url: String
}

enum FabricInstallerError: LocalizedError {
    case invalidURL(String)
    case badStatus(String, Int)
    case notAJar(String)
    case hashMismatch(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "Invalid loader URL: \(url)"
        case .badStatus(let url, let code): return "HTTP \(code) while downloading \(url)"
        case .notAJar(let url): return "Downloaded file is not a jar: \(url)"
        case .hashMismatch(let url): return "SHA-1 mismatch for \(url)"
        }
    }
}

@MainActor
final class FabricInstaller {
    private let appData: AppDataManager

    init(appData: AppDataManager) {
        self.appData = appData
    }

    /// Returns what the launch command needs. Libraries that are already on disk are not downloaded again.
    func prepareLoader(mcVersion: String, loaderVersion: String, isQuilt: Bool) async throws -> (mainClass: String, jvmArgs: [String], classpath: [String]) {
        let profile = try await loadProfile(mcVersion: mcVersion, loaderVersion: loaderVersion, isQuilt: isQuilt)

        var classpath: [String] = []
        var downloadTasks: [(URL, URL)] = []

        for lib in profile.libraries {
            let parts = lib.name.components(separatedBy: ":")
            guard parts.count >= 3 else { continue }
            let group = parts[0].replacingOccurrences(of: ".", with: "/")
            let artifact = parts[1]
            let version = parts[2]

            let path = "\(group)/\(artifact)/\(version)/\(artifact)-\(version).jar"
            let targetURL = appData.librariesDirectory.appendingPathComponent(path)

            classpath.append(targetURL.path(percentEncoded: false))

            if !FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                guard let downloadURL = URL(string: "\(lib.url)\(path)") else {
                    fabricLogger.error("Skipping library \(lib.name): invalid URL \(lib.url)\(path)")
                    continue
                }
                downloadTasks.append((downloadURL, targetURL))
            }
        }

        if !downloadTasks.isEmpty {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for task in downloadTasks {
                    group.addTask {
                        try await Self.downloadLibrary(from: task.0, to: task.1)
                    }
                }
                try await group.waitForAll()
            }
        }

        // Profiles for Minecraft 26.x can come without the intermediary mappings.
        // The loader looks for them on the classpath, so add them here.
        let hasIntermediary = profile.libraries.contains { $0.name.contains("intermediary") }
        if !hasIntermediary {
            let group = "net/fabricmc"
            let artifact = "intermediary"
            let intermediaryPath = "\(group)/\(artifact)/\(mcVersion)/\(artifact)-\(mcVersion).jar"
            let intermediaryTarget = appData.librariesDirectory.appendingPathComponent(intermediaryPath)

            classpath.append(intermediaryTarget.path(percentEncoded: false))

            if !FileManager.default.fileExists(atPath: intermediaryTarget.path(percentEncoded: false)) {
                if let intermediaryURL = URL(string: "https://maven.fabricmc.net/\(intermediaryPath)") {
                    do {
                        try await Self.downloadLibrary(from: intermediaryURL, to: intermediaryTarget)
                    } catch {
                        fabricLogger.warning("Could not download intermediary for \(mcVersion) - loader may crash: \(error.localizedDescription)")
                    }
                } else {
                    fabricLogger.error("Invalid intermediary URL for \(mcVersion)")
                }
            }
        }

        return (profile.mainClass, profile.arguments.jvm ?? [], classpath)
    }

    // MARK: - Loader profile

    private func profileCacheFile(mcVersion: String, loaderVersion: String, isQuilt: Bool) -> URL {
        let safe: (String) -> String = { $0.replacingOccurrences(of: "/", with: "_") }
        return appData.metaDirectory
            .appendingPathComponent("loader-profiles")
            .appendingPathComponent("\(isQuilt ? "quilt" : "fabric")-\(safe(mcVersion))-\(safe(loaderVersion)).json")
    }

    /// Falls back to the cached copy when the request fails, so an installed instance still starts offline.
    private func loadProfile(mcVersion: String, loaderVersion: String, isQuilt: Bool) async throws -> FabricProfile {
        let cacheFile = profileCacheFile(mcVersion: mcVersion, loaderVersion: loaderVersion, isQuilt: isQuilt)
        do {
            let data = try await fetchProfileData(mcVersion: mcVersion, loaderVersion: loaderVersion, isQuilt: isQuilt)
            let profile = try JSONDecoder().decode(FabricProfile.self, from: data)
            do {
                try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: cacheFile, options: .atomic)
            } catch {
                fabricLogger.error("Failed to cache loader profile: \(error.localizedDescription)")
            }
            return profile
        } catch {
            guard FileManager.default.fileExists(atPath: cacheFile.path(percentEncoded: false)) else {
                throw error
            }
            fabricLogger.warning("Loader profile fetch failed (\(error.localizedDescription)), using the cached copy")
            do {
                let cached = try Data(contentsOf: cacheFile)
                return try JSONDecoder().decode(FabricProfile.self, from: cached)
            } catch let cacheError {
                fabricLogger.error("Cached loader profile is unreadable: \(cacheError.localizedDescription)")
                throw error
            }
        }
    }

    private func fetchProfileData(mcVersion: String, loaderVersion: String, isQuilt: Bool) async throws -> Data {
        let metaUrlStr = isQuilt
            ? "https://meta.quiltmc.org/v3/versions/loader/\(mcVersion)/\(loaderVersion)/profile/json"
            : "https://meta.fabricmc.net/v2/versions/loader/\(mcVersion)/\(loaderVersion)/profile/json"

        guard let metaUrl = URL(string: metaUrlStr) else {
            throw FabricInstallerError.invalidURL(metaUrlStr)
        }

        var request = URLRequest(url: metaUrl)
        request.setValue("OnyxLauncher/1.0", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.onyxSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Library download

    /// All instances share the library folder, so a broken download must never land there.
    /// The SHA-1 is checked only when the maven publishes one next to the jar.
    nonisolated private static func downloadLibrary(from url: URL, to target: URL) async throws {
        let (data, response) = try await URLSession.onyxSession.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw FabricInstallerError.badStatus(url.absoluteString, status)
        }
        guard DownloadManager.hasZipMagic(data) else {
            throw FabricInstallerError.notAJar(url.absoluteString)
        }
        if let expected = await publishedSHA1(for: url) {
            let actual = DownloadManager.sha1Hash(data: data)
            guard actual == expected else {
                fabricLogger.error("SHA-1 mismatch for \(url.absoluteString): expected \(expected), got \(actual)")
                throw FabricInstallerError.hashMismatch(url.absoluteString)
            }
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
    }

    /// SHA-1 from `<url>.sha1`, or nil when the maven has none or it can't be fetched.
    nonisolated private static func publishedSHA1(for url: URL) async -> String? {
        guard let shaURL = URL(string: url.absoluteString + ".sha1") else { return nil }
        do {
            let (data, response) = try await URLSession.onyxSession.data(from: shaURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            let token = text.split(whereSeparator: { $0.isWhitespace }).first.map { String($0).lowercased() } ?? ""
            guard token.count == 40, token.allSatisfy({ $0.isHexDigit }) else { return nil }
            return token
        } catch {
            fabricLogger.debug("No SHA-1 available for \(url.absoluteString): \(error.localizedDescription)")
            return nil
        }
    }
}
