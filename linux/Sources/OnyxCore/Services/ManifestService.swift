import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ManifestService")

/// Mojang's version manifest and version JSONs, with a disk cache and fallback mirrors.
@MainActor
@Observable
final class ManifestService {
    var manifest: VersionManifest?
    var isLoading = false
    var error: String?

    /// Tried in this order
    private let manifestMirrors: [String] = [
        "https://piston-meta.mojang.com/mc/game/version_manifest_v2.json",
        "https://launchermeta.mojang.com/mc/game/version_manifest_v2.json",
        "https://bmclapi2.bangbang93.com/mc/game/version_manifest_v2.json"
    ]

    /// Version JSONs have the same path on all of these hosts
    private let versionDetailMirrorHosts: [String] = [
        "piston-meta.mojang.com",
        "launchermeta.mojang.com",
        "bmclapi2.bangbang93.com"
    ]

    private let cacheFileName = "mojang_manifest.json"

    /// Short timeouts, so a dead mirror does not hold up the next one
    private static let mirrorSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    /// Uses the cached manifest right away and refreshes it if it is older than 24 hours.
    func loadManifest(cacheDir: URL) async {
        isLoading = true
        error = nil

        let cacheFile = cacheDir.appendingPathComponent(cacheFileName)

        if let cached = loadFromCache(cacheFile) {
            manifest = cached
            if shouldRefreshCache(cacheFile) {
                await fetchFromNetwork(saveTo: cacheFile)
            }
            isLoading = false
            return
        }

        await fetchFromNetwork(saveTo: cacheFile)
        isLoading = false
    }

    func refresh(cacheDir: URL) async {
        isLoading = true
        error = nil
        let cacheFile = cacheDir.appendingPathComponent(cacheFileName)
        await fetchFromNetwork(saveTo: cacheFile)
        isLoading = false
    }

    func versions(ofType type: VersionType) -> [VersionEntry] {
        manifest?.versions.filter { $0.type == type } ?? []
    }

    func filteredVersions(filter: VersionFilter) -> [VersionEntry] {
        switch filter {
        case .release: return versions(ofType: .release)
        case .snapshot: return versions(ofType: .snapshot)
        case .oldBeta: return versions(ofType: .oldBeta)
        case .oldAlpha: return versions(ofType: .oldAlpha)
        }
    }

    /// The full JSON of one version, from the cache if its sha1 still matches the manifest.
    func fetchVersionDetail(versionId: String, cacheDir: URL) async throws -> VersionDetail {
        let versionsDir = cacheDir
            .deletingLastPathComponent()
            .appendingPathComponent("cache/versions/\(versionId)")

        let detailFile = versionsDir.appendingPathComponent("\(versionId).json")

        let entry = manifest?.versions.first(where: { $0.id == versionId })
        let expectedSHA1 = entry.map { $0.sha1.lowercased() }.flatMap { $0.isEmpty ? nil : $0 }

        // A cached file that does not decode is deleted. One with the wrong sha1 is only outdated, so keep it in case
        // every mirror fails
        var staleCachedDetail: VersionDetail?
        if FileManager.default.fileExists(atPath: detailFile.path(percentEncoded: false)) {
            do {
                let data = try Data(contentsOf: detailFile)
                let detail = try JSONDecoder().decode(VersionDetail.self, from: data)
                if let expectedSHA1, DownloadManager.sha1Hash(data: data) != expectedSHA1 {
                    logger.warning("Cached version JSON for \(versionId) does not match the manifest sha1, refetching")
                    staleCachedDetail = detail
                } else {
                    return detail
                }
            } catch {
                logger.error("Cached version JSON for \(versionId) is unreadable, refetching: \(error.localizedDescription)")
                do {
                    try FileManager.default.removeItem(at: detailFile)
                } catch {
                    logger.error("Failed to delete broken version JSON for \(versionId): \(error.localizedDescription)")
                }
            }
        }

        guard let entry else {
            if let staleCachedDetail { return staleCachedDetail }
            throw ManifestError.versionNotFound(versionId)
        }

        guard let primaryURL = URL(string: entry.url) else {
            throw ManifestError.invalidURL(entry.url)
        }

        var candidateURLs: [URL] = [primaryURL]
        if var components = URLComponents(url: primaryURL, resolvingAgainstBaseURL: false) {
            for mirrorHost in versionDetailMirrorHosts {
                if mirrorHost != components.host {
                    components.host = mirrorHost
                    if let mirrorURL = components.url {
                        candidateURLs.append(mirrorURL)
                    }
                }
            }
        }

        let prioritizedURLs = HostHealthTracker.shared.prioritizeURLs(candidateURLs)

        var lastError: Error?
        for url in prioritizedURLs {
            let host = url.host ?? ""
            do {
                let (data, response) = try await Self.mirrorSession.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    HostHealthTracker.shared.markUnhealthy(host)
                    continue
                }

                // Check before caching: a captive portal or a cut-off answer must not end up in the cache
                if let expectedSHA1 {
                    let actual = DownloadManager.sha1Hash(data: data)
                    guard actual == expectedSHA1 else {
                        logger.warning("Mirror \(host) served version JSON for \(versionId) with sha1 \(actual), expected \(expectedSHA1)")
                        HostHealthTracker.shared.markUnhealthy(host)
                        lastError = ManifestError.networkError("Version JSON for \(versionId) failed the sha1 check")
                        continue
                    }
                }
                let detail = try JSONDecoder().decode(VersionDetail.self, from: data)
                HostHealthTracker.shared.markHealthy(host)

                // A failed write must not fail the launch
                do {
                    try FileManager.default.createDirectory(at: versionsDir, withIntermediateDirectories: true)
                    try data.write(to: detailFile, options: .atomic)
                } catch {
                    logger.error("Failed to cache version JSON for \(versionId): \(error.localizedDescription)")
                }

                return detail
            } catch {
                logger.warning("Mirror \(url.host ?? "unknown") failed for \(versionId): \(error.localizedDescription)")
                HostHealthTracker.shared.markUnhealthy(host)
                lastError = error
            }
        }

        if let staleCachedDetail {
            logger.warning("All mirrors failed for \(versionId), using the cached version JSON")
            return staleCachedDetail
        }
        throw lastError ?? ManifestError.networkError("Failed to download version detail for \(versionId)")
    }

    // MARK: - Private

    private func loadFromCache(_ file: URL) -> VersionManifest? {
        guard FileManager.default.fileExists(atPath: file.path(percentEncoded: false)),
              let data = try? Data(contentsOf: file),
              let manifest = try? JSONDecoder().decode(VersionManifest.self, from: data) else {
            return nil
        }
        return manifest
    }

    private func shouldRefreshCache(_ file: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)),
              let modDate = attributes[.modificationDate] as? Date else {
            return true
        }
        return Date().timeIntervalSince(modDate) > 24 * 60 * 60
    }

    /// If every mirror fails, a cached manifest stays in use and no error is set.
    private func fetchFromNetwork(saveTo cacheFile: URL) async {
        for mirrorURLStr in manifestMirrors {
            guard let url = URL(string: mirrorURLStr) else { continue }

            do {
                let (data, response) = try await Self.mirrorSession.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                    logger.warning("Mirror \(url.host ?? "unknown") returned bad status")
                    continue
                }

                let decoded = try JSONDecoder().decode(VersionManifest.self, from: data)
                manifest = decoded
                self.error = nil

                try FileManager.default.createDirectory(
                    at: cacheFile.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: cacheFile, options: .atomic)

                logger.info("Manifest loaded from \(url.host ?? "unknown") (\(decoded.versions.count) versions)")
                return
            } catch {
                logger.warning("Mirror \(url.host ?? "unknown") failed: \(error.localizedDescription)")
                continue
            }
        }

        if manifest == nil {
            self.error = "Failed to fetch manifest: all mirrors timed out"
            logger.error("All manifest mirrors failed and no cache available")
        } else {
            logger.info("All manifest mirrors failed, using cached data (\(self.manifest?.versions.count ?? 0) versions)")
        }
    }
}

enum ManifestError: LocalizedError {
    case versionNotFound(String)
    case invalidURL(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .versionNotFound(let id): return "Version '\(id)' not found in manifest"
        case .invalidURL(let url): return "Invalid URL: \(url)"
        case .networkError(let msg): return msg
        }
    }
}
