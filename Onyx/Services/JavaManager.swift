import Foundation
import Observation
import OSLog
import CryptoKit

private let javaLogger = Logger(subsystem: "com.onyx.launcher", category: "JavaManager")

/// Downloads the Java runtimes: Temurin from Adoptium, and Azul Zulu for Java 8 on Apple Silicon.
@MainActor
@Observable
final class JavaManager {
    var isDownloading = false
    var downloadProgress: String = ""
    var error: String?

    private let baseDir: URL

    /// Keyed by "version-arch", e.g. "17-aarch64"
    @ObservationIgnored private var inFlightInstalls: [String: Task<String, Error>] = [:]

    /// An empty file that marks a completely extracted JDK
    private static let completeMarkerName = ".onyx-complete"

    /// "aarch64" or "x64", the names Adoptium and Azul use
    private var cpuArchitecture: String {
        var sysInfo = utsname()
        uname(&sysInfo)
        let machine = withUnsafeBytes(of: &sysInfo.machine) { bytes in
            bytes.bindMemory(to: CChar.self).baseAddress.flatMap { String(cString: $0) } ?? ""
        }
        return machine.contains("arm") ? "aarch64" : "x64"
    }

    init(javaDirectory: URL) {
        self.baseDir = javaDirectory
    }

    /// Rounds up to the next LTS. Short-lived versions are not built for every Mac: Minecraft 1.17 asks for Java 16,
    /// and Adoptium has no Java 16 for Apple Silicon.
    private func normalizeJavaVersion(_ version: Int) -> Int {
        switch version {
        case 9, 10: return 11
        case 12, 13, 14, 15, 16: return 17
        case 18, 19, 20: return 21
        case 22, 23, 24: return 25
        default: return version
        }
    }

    /// Path of the `java` binary. Downloads the JDK first if it is missing.
    /// `requireNative` is for arm64-only natives (`AppleSiliconLWJGL`). An x64 Java could never load them, so there
    /// is no fallback to it.
    func javaExecutable(forMajorVersion version: Int, preferX64: Bool = false, requireNative: Bool = false) async throws -> String {
        let effectiveVersion = normalizeJavaVersion(version)
        if effectiveVersion != version {
            javaLogger.info("Normalized Java \(version) → \(effectiveVersion) (nearest LTS)")
        }

        let archesToTry = try Self.architecturesToTry(cpu: cpuArchitecture, preferX64: preferX64,
                                                      requireNative: requireNative, rosettaInstalled: Self.isRosettaInstalled)

        for arch in archesToTry {
            let versionDir = baseDir.appendingPathComponent(Self.runtimeDirectoryName(majorVersion: effectiveVersion, arch: arch))

            if let existing = findJavaExecutable(in: versionDir) {
                return existing
            }

            do {
                let javaPath = try await install(majorVersion: effectiveVersion, arch: arch, to: versionDir)
                if arch == "x64" && cpuArchitecture == "aarch64" {
                    javaLogger.info("Java \(effectiveVersion) installed as x64 (runs via Rosetta 2)")
                } else {
                    javaLogger.info("Java \(effectiveVersion) installed natively for \(arch)")
                }
                return javaPath
            } catch JavaError.notAvailable(let v, let notAvailableArch) {
                // Only try the next architecture if this build does not exist. A network or extraction error is a
                // real failure
                javaLogger.info("Java \(v) is not available for \(notAvailableArch), trying next architecture...")
                continue
            }
        }

        throw JavaError.javaNotFound(version)
    }

    /// Callers that want the same version and arch at the same time share one download. Two downloads would
    /// overwrite or delete each other's files.
    private func install(majorVersion: Int, arch: String, to versionDir: URL) async throws -> String {
        let key = "\(majorVersion)-\(arch)"
        if let inFlight = inFlightInstalls[key] {
            return try await inFlight.value
        }
        let task = Task { [weak self] () throws -> String in
            guard let self else { throw CancellationError() }
            defer { self.inFlightInstalls[key] = nil }
            return try await self.downloadJava(majorVersion: majorVersion, to: versionDir, arch: arch)
        }
        inFlightInstalls[key] = task
        return try await task.value
    }

    func isJavaAvailable(majorVersion: Int, preferX64: Bool = false) -> Bool {
        let effectiveVersion = normalizeJavaVersion(majorVersion)
        let archesToCheck: [String]
        if preferX64 && cpuArchitecture == "aarch64" {
            archesToCheck = ["x64"]
        } else if cpuArchitecture == "aarch64" {
            archesToCheck = ["aarch64", "x64"]
        } else {
            archesToCheck = ["x64"]
        }

        return archesToCheck.contains { arch in
            let versionDir = baseDir.appendingPathComponent(Self.runtimeDirectoryName(majorVersion: effectiveVersion, arch: arch))
            return findJavaExecutable(in: versionDir) != nil
        }
    }

    func installedVersions() -> [Int] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return contents.compactMap { dir in
            let name = dir.lastPathComponent
            // "temurin-17-aarch64" or "zulu-8-aarch64"
            guard name.hasPrefix("temurin-") || name.hasPrefix("zulu-") else { return nil }
            let parts = name.components(separatedBy: "-")
            guard parts.count >= 3 else { return nil }
            return Int(parts[1])
        }.sorted()
    }

    /// The JDK architectures to try, in order. On Apple Silicon:
    /// - Only x64 natives (<= 1.12.2, 1.13.x, an instance set to Rosetta): x64 under Rosetta 2. Without Rosetta
    ///   the JDK would download and then fail with "Bad CPU type in executable", so throw right away.
    /// - Everything else: native first, then x64 under Rosetta 2, unless the natives are arm64 only.
    nonisolated static func architecturesToTry(cpu: String, preferX64: Bool, requireNative: Bool,
                                               rosettaInstalled: Bool) throws -> [String] {
        guard cpu == "aarch64" else { return ["x64"] }
        if preferX64 {
            guard rosettaInstalled else { throw JavaError.rosettaRequired }
            return ["x64"]
        }
        return rosettaInstalled && !requireNative ? ["aarch64", "x64"] : ["aarch64"]
    }

    /// Folder of an installed runtime. Adoptium has no Java 8 for Apple Silicon, so that one is Azul Zulu.
    nonisolated static func runtimeDirectoryName(majorVersion: Int, arch: String) -> String {
        usesZulu(majorVersion: majorVersion, arch: arch) ? "zulu-\(majorVersion)-\(arch)" : "temurin-\(majorVersion)-\(arch)"
    }

    nonisolated static func usesZulu(majorVersion: Int, arch: String) -> Bool {
        majorVersion == 8 && arch == "aarch64"
    }

    // MARK: - Private

    /// Extracts into a staging folder next to `destination` and moves it into place with one rename, so
    /// `destination` is never half-extracted. Returns the `java` path.
    /// Throws `JavaError.notAvailable` if there is no build for this version and arch.
    private func downloadJava(majorVersion: Int, to destination: URL, arch: String) async throws -> String {
        isDownloading = true
        downloadProgress = "Downloading Java \(majorVersion) for \(arch == "aarch64" ? "Apple Silicon" : "Intel")..."
        error = nil

        defer { isDownloading = false }

        let fm = FileManager.default

        let url: URL
        var expectedSHA256: String?
        if Self.usesZulu(majorVersion: majorVersion, arch: arch) {
            let package = try await ZuluPackages.latestJRE(majorVersion: majorVersion, arch: arch)
            url = package.url
            expectedSHA256 = package.sha256
        } else {
            let urlString = "https://api.adoptium.net/v3/binary/latest/\(majorVersion)/ga/mac/\(arch)/jdk/hotspot/normal/eclipse"
            guard let adoptium = URL(string: urlString) else {
                throw JavaError.invalidURL
            }
            url = adoptium
        }

        let label = downloadProgress
        let progressDelegate = DownloadProgressDelegate { [weak self] percent in
            Task { @MainActor [weak self] in
                guard let self, self.isDownloading else { return }
                self.downloadProgress = "\(label) \(percent)%"
            }
        }
        let (tempURL, response) = try await URLSession.onyxSession.download(from: url, delegate: progressDelegate)
        defer { removeIfPresent(tempURL) }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw JavaError.downloadFailed(majorVersion)
        }

        // Adoptium answers 404 if it has no such build. The caller then tries the next architecture
        if httpResponse.statusCode == 404 {
            throw JavaError.notAvailable(majorVersion, arch)
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            javaLogger.error("Adoptium returned HTTP \(httpResponse.statusCode) for Java \(majorVersion) \(arch)")
            throw JavaError.downloadFailed(majorVersion)
        }

        if let expectedSHA256 {
            let actual = try await Self.sha256Hex(of: tempURL)
            guard actual == expectedSHA256.lowercased() else {
                javaLogger.error("Java \(majorVersion) \(arch): SHA-256 \(actual, privacy: .public) is not the published \(expectedSHA256, privacy: .public)")
                throw JavaError.checksumMismatch(majorVersion)
            }
        }

        // Same volume as the target, so the final move is an atomic rename
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let stagingPrefix = ".staging-\(destination.lastPathComponent)-"
        removeStaleStagingDirectories(prefix: stagingPrefix)
        let staging = baseDir.appendingPathComponent(stagingPrefix + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { removeIfPresent(staging) }

        let archivePath = baseDir.appendingPathComponent(staging.lastPathComponent + ".tar.gz")
        try fm.moveItem(at: tempURL, to: archivePath)
        defer { removeIfPresent(archivePath) }

        downloadProgress = "Extracting Java \(majorVersion)..."

        // waitUntilExit would block the main actor
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = ["-xzf", archivePath.path(percentEncoded: false), "-C", staging.path(percentEncoded: false), "--strip-components=1"]
        process.currentDirectoryURL = staging

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: JavaError.extractionFailed)
                }
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }

        // Gatekeeper blocks a quarantined java
        let xattrProcess = Process()
        xattrProcess.executableURL = URL(filePath: "/usr/bin/xattr")
        xattrProcess.arguments = ["-cr", staging.path(percentEncoded: false)]
        xattrProcess.standardOutput = FileHandle.nullDevice
        xattrProcess.standardError = FileHandle.nullDevice
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                xattrProcess.terminationHandler = { _ in continuation.resume() }
                do {
                    try xattrProcess.run()
                } catch {
                    // terminationHandler never fires if the process did not start
                    xattrProcess.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            javaLogger.error("Failed to clear quarantine on Java \(majorVersion): \(error.localizedDescription)")
        }

        guard let stagedJava = javaBinary(in: staging) else {
            javaLogger.error("Java \(majorVersion) \(arch) extracted but bin/java was not found")
            throw JavaError.extractionFailed
        }
        try await setExecutablePermission(stagedJava.path(percentEncoded: false))

        let marker = staging.appendingPathComponent(Self.completeMarkerName)
        try Data().write(to: marker, options: .atomic)

        // Whatever is there is incomplete, otherwise it would have been used
        if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: staging, to: destination)

        guard let javaPath = findJavaExecutable(in: destination) else {
            throw JavaError.javaNotFound(majorVersion)
        }

        downloadProgress = "Java \(majorVersion) installed successfully"
        return javaPath
    }

    /// Reads the file in 1 MB chunks, off the main actor.
    nonisolated static func sha256Hex(of file: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let handle = try FileHandle(forReadingFrom: file)
            defer {
                do { try handle.close() } catch { javaLogger.error("Could not close \(file.lastPathComponent): \(error.localizedDescription)") }
            }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    private func removeIfPresent(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            javaLogger.error("Failed to remove \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Leftovers of an install that a quit or a crash interrupted. Only one install per version and arch runs at a
    /// time, so none of these folders is in use.
    private func removeStaleStagingDirectories(prefix: String) {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil)
        } catch {
            javaLogger.error("Failed to list Java directory: \(error.localizedDescription)")
            return
        }
        for item in contents where item.lastPathComponent.hasPrefix(prefix) {
            removeIfPresent(item)
        }
    }

    /// Does not check that the JDK is complete, see `findJavaExecutable`.
    private func javaBinary(in directory: URL) -> URL? {
        let candidates = [
            directory.appendingPathComponent("Contents/Home/bin/java"),
            directory.appendingPathComponent("bin/java"),
            directory.appendingPathComponent("Home/bin/java"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    /// Nil if the JDK is not complete. Older installs have no marker file. They count as complete if they have the
    /// JLI library, which `java` needs and a half-extracted folder usually lacks.
    private func findJavaExecutable(in directory: URL) -> String? {
        let fm = FileManager.default
        guard let java = javaBinary(in: directory) else { return nil }

        let markerPath = directory.appendingPathComponent(Self.completeMarkerName).path(percentEncoded: false)
        if fm.fileExists(atPath: markerPath) {
            return java.path(percentEncoded: false)
        }

        let home = java.deletingLastPathComponent().deletingLastPathComponent()
        let jliCandidates = [
            home.appendingPathComponent("lib/libjli.dylib"),        // Java 9+
            home.appendingPathComponent("lib/jli/libjli.dylib"),    // Java 8
            directory.appendingPathComponent("Contents/MacOS/libjli.dylib"),
        ]
        if jliCandidates.contains(where: { fm.fileExists(atPath: $0.path(percentEncoded: false)) }) {
            return java.path(percentEncoded: false)
        }

        javaLogger.warning("Ignoring incomplete JDK at \(directory.lastPathComponent) (no libjli.dylib)")
        return nil
    }

    private func setExecutablePermission(_ path: String) async throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/chmod")
        process.arguments = ["+x", path]

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { proc in
                if proc.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: "chmod", code: Int(proc.terminationStatus)))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// Reports whole percents. A JDK is about 200 MB, so without progress the first launch looks frozen.
private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onPercent: @Sendable (Int) -> Void
    private var observation: NSKeyValueObservation?
    private var lastPercent = -1
    private let lock = NSLock()

    init(onPercent: @escaping @Sendable (Int) -> Void) {
        self.onPercent = onPercent
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            guard let self else { return }
            let percent = Int(progress.fractionCompleted * 100)
            self.lock.lock()
            let changed = percent != self.lastPercent
            self.lastPercent = percent
            self.lock.unlock()
            if changed { self.onPercent(percent) }
        }
        lock.lock()
        self.observation = observation
        lock.unlock()
    }
}

extension JavaManager {
    /// Rosetta 2 is optional on Apple Silicon. This path only exists once it is installed.
    nonisolated static var isRosettaInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Library/Apple/usr/libexec/oah/libRosettaRuntime")
    }
}

enum JavaError: LocalizedError {
    case rosettaRequired
    case javaNotFound(Int)
    case invalidURL
    case downloadFailed(Int)
    case extractionFailed
    /// The vendor has no build for this version and architecture
    case notAvailable(Int, String)
    /// The archive is not the one the vendor published
    case checksumMismatch(Int)

    /// Key of a translated message, for the errors the user can fix. The others only have an `errorDescription`.
    var localizationKey: String? {
        switch self {
        case .rosettaRequired: return "java_rosetta_required"
        case .checksumMismatch: return "java_checksum_mismatch"
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .javaNotFound(let v): return "Java \(v) executable not found after installation"
        case .rosettaRequired:
            return "This Minecraft version needs Rosetta 2. Install it in Terminal with: softwareupdate --install-rosetta"
        case .invalidURL: return "Invalid Adoptium API URL"
        case .downloadFailed(let v): return "Failed to download Java \(v)"
        case .extractionFailed: return "Failed to extract Java archive"
        case .notAvailable(let v, let arch): return "Java \(v) is not available for \(arch)"
        case .checksumMismatch(let v): return "The Java \(v) download does not match its published checksum"
        }
    }
}

/// The newest Zulu JRE for macOS, from Azul's metadata API: https://api.azul.com/metadata/v1/docs
enum ZuluPackages {
    struct Package: Equatable, Sendable {
        let url: URL
        let sha256: String
    }

    private struct ListEntry: Decodable {
        let package_uuid: String
        let distro_version: [Int]
    }

    private struct Detail: Decodable {
        let download_url: String
        let sha256_hash: String
    }

    static func listURL(majorVersion: Int, arch: String) -> URL? {
        var components = URLComponents(string: "https://api.azul.com/metadata/v1/zulu/packages/")
        components?.queryItems = [
            URLQueryItem(name: "java_version", value: String(majorVersion)),
            URLQueryItem(name: "os", value: "macos"),
            URLQueryItem(name: "arch", value: arch),
            URLQueryItem(name: "archive_type", value: "tar.gz"),
            URLQueryItem(name: "java_package_type", value: "jre"),
            URLQueryItem(name: "javafx_bundled", value: "false"),
            URLQueryItem(name: "latest", value: "true"),
            URLQueryItem(name: "release_status", value: "ga"),
            URLQueryItem(name: "availability_types", value: "CA"),
            URLQueryItem(name: "page_size", value: "10"),
        ]
        return components?.url
    }

    /// Azul's `latest=true` can still list several packages, so take the highest Zulu version.
    static func newestPackageId(inList data: Data) throws -> String? {
        let entries = try JSONDecoder().decode([ListEntry].self, from: data)
        return entries.max { $0.distro_version.lexicographicallyPrecedes($1.distro_version) }?.package_uuid
    }

    /// Nil unless it is an https download from Azul's CDN with a valid SHA-256.
    static func package(fromDetail data: Data) throws -> Package? {
        let detail = try JSONDecoder().decode(Detail.self, from: data)
        guard let url = URL(string: detail.download_url), url.scheme == "https", url.host() == "cdn.azul.com",
              detail.sha256_hash.count == 64, detail.sha256_hash.allSatisfy(\.isHexDigit) else { return nil }
        return Package(url: url, sha256: detail.sha256_hash.lowercased())
    }

    static func latestJRE(majorVersion: Int, arch: String) async throws -> Package {
        guard let listURL = listURL(majorVersion: majorVersion, arch: arch) else { throw JavaError.invalidURL }
        let (listData, listResponse) = try await URLSession.onyxSession.data(from: listURL)
        guard (listResponse as? HTTPURLResponse)?.statusCode == 200 else { throw JavaError.downloadFailed(majorVersion) }
        guard let id = try newestPackageId(inList: listData),
              let detailURL = URL(string: "https://api.azul.com/metadata/v1/zulu/packages/\(id)") else {
            throw JavaError.notAvailable(majorVersion, arch)
        }
        let (detailData, detailResponse) = try await URLSession.onyxSession.data(from: detailURL)
        guard (detailResponse as? HTTPURLResponse)?.statusCode == 200,
              let package = try package(fromDetail: detailData) else { throw JavaError.downloadFailed(majorVersion) }
        return package
    }
}
