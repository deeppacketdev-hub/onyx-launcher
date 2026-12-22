import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

enum AuthlibInjectorError: LocalizedError {
    case downloadFailed(String)
    case integrityCheckFailed
    case fileSystemError(String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let reason):
            return "Failed to download authlib-injector: \(reason)"
        case .integrityCheckFailed:
            return "Integrity check failed for authlib-injector.jar."
        case .fileSystemError(let reason):
            return "File system error: \(reason)"
        }
    }
}

@MainActor
@Observable
final class AuthlibInjectorManager {
    var isDownloading: Bool = false
    var downloadProgress: Double = 0.0
    var installedVersion: String? = nil
    var lastError: String? = nil

    private let appData: AppDataManager
    private let logger = Logger(subsystem: "com.onyx.launcher", category: "AuthlibInjector")
    /// Pinned, because the jar runs inside the game next to the session token. With "latest", a release from a hijacked
    /// GitHub account would reach every player at the next start.
    /// Change the version, the URL and the hash (`shasum -a 256` of the release jar) together. Players with another
    /// version get the new one before their next Ely.by launch.
    static let pinnedVersion = "v1.2.8"
    static let pinnedSHA256 = "9c7f4343e6c82034958ffb48c14a2cb0c85928be7283103ce17da00c6d5a7b10"
    private static let pinnedURL = URL(
        string: "https://github.com/yushijinhun/authlib-injector/releases/download/v1.2.8/authlib-injector-1.2.8.jar"
    )
    private let versionFile: URL
    @ObservationIgnored private var downloadTask: Task<Void, Error>?

    var injectorPath: URL {
        appData.authlibInjectorDirectory.appendingPathComponent("authlib-injector.jar")
    }

    /// A quick look: the file is big enough and starts like a ZIP. `isPinnedBuildInstalled` checks the contents.
    var isInstalled: Bool {
        let path = injectorPath.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return false }
        do {
            let fileData = try Data(contentsOf: injectorPath, options: .alwaysMapped)
            guard fileData.count > 50_000 else { return false }
            return fileData.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04])
        } catch {
            return false
        }
    }

    init(appData: AppDataManager) {
        self.appData = appData
        self.versionFile = appData.authlibInjectorDirectory.appendingPathComponent("version.txt")
        loadInstalledVersion()
    }

    private func loadInstalledVersion() {
        let path = versionFile.path(percentEncoded: false)
        if FileManager.default.fileExists(atPath: path) {
            do {
                let saved = try String(contentsOf: versionFile, encoding: .utf8)
                self.installedVersion = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                logger.warning("Could not read authlib-injector version file: \(error.localizedDescription)")
            }
        }
    }

    /// Call it before an Ely.by launch. Downloads the pinned build when the jar is missing, damaged or another version.
    func ensureAvailable() async throws {
        if isPinnedBuildInstalled {
            let path = injectorPath.path(percentEncoded: false)
            logger.info("authlib-injector \(Self.pinnedVersion) is already installed at \(path)")
            return
        }
        logger.info("authlib-injector \(Self.pinnedVersion) is missing, damaged or replaced. Starting download...")
        try await download()
    }

    /// Both version.txt and the SHA-256 of the jar have to match.
    var isPinnedBuildInstalled: Bool {
        guard isInstalled, installedVersion == Self.pinnedVersion else { return false }
        do {
            let data = try Data(contentsOf: injectorPath, options: .alwaysMapped)
            return Self.sha256Hex(of: data) == Self.pinnedSHA256
        } catch {
            logger.warning("Could not read authlib-injector.jar: \(error.localizedDescription)")
            return false
        }
    }

    /// Callers that come while a download runs wait for it and get the same result or error.
    func download() async throws {
        if let inFlight = downloadTask {
            try await inFlight.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.downloadTask = nil }
            try await self.performDownload()
        }
        downloadTask = task
        try await task.value
    }

    nonisolated static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func performDownload() async throws {
        guard let downloadUrl = Self.pinnedURL else {
            throw AuthlibInjectorError.downloadFailed("Invalid authlib-injector URL")
        }

        isDownloading = true
        downloadProgress = 0.0
        lastError = nil

        defer {
            isDownloading = false
        }

        do {
            logger.info("Downloading authlib-injector \(Self.pinnedVersion) from \(downloadUrl.absoluteString)...")
            var request = URLRequest(url: downloadUrl)
            request.setValue("OnyxLauncher/1.0", forHTTPHeaderField: "User-Agent")
            let (jarData, jarResp) = try await URLSession.onyxSession.data(for: request)
            guard let httpCode = (jarResp as? HTTPURLResponse)?.statusCode, httpCode == 200 else {
                let code = (jarResp as? HTTPURLResponse)?.statusCode ?? 0
                throw AuthlibInjectorError.downloadFailed("HTTP status \(code)")
            }

            let sha256Hex = Self.sha256Hex(of: jarData)
            guard sha256Hex == Self.pinnedSHA256 else {
                logger.error("Integrity check failed: SHA-256 \(sha256Hex) is not the pinned \(Self.pinnedSHA256)")
                throw AuthlibInjectorError.integrityCheckFailed
            }
            logger.info("authlib-injector \(Self.pinnedVersion) verified (SHA-256: \(sha256Hex), size: \(jarData.count) bytes)")

            try FileManager.default.createDirectory(
                at: appData.authlibInjectorDirectory,
                withIntermediateDirectories: true
            )

            try jarData.write(to: injectorPath, options: .atomic)

            try Self.pinnedVersion.write(to: versionFile, atomically: true, encoding: .utf8)
            self.installedVersion = Self.pinnedVersion
            self.downloadProgress = 1.0

            let finalPath = self.injectorPath.path(percentEncoded: false)
            logger.info("authlib-injector \(Self.pinnedVersion) successfully installed to \(finalPath)")

        } catch {
            let msg = error.localizedDescription
            self.lastError = msg
            logger.error("Failed to download authlib-injector: \(msg)")
            throw error
        }
    }

    /// Fetches the pinned build ahead of time, so the first Ely.by launch does not wait for it.
    func checkForUpdatesInBackground() {
        guard !isPinnedBuildInstalled else { return }
        Task {
            do {
                try await self.download()
            } catch {
                logger.debug("Background download of authlib-injector skipped: \(error.localizedDescription)")
            }
        }
    }
}
