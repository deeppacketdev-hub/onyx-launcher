import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let javaLogger = Logger(subsystem: "com.onyx.launcher", category: "JavaManager")

/// Downloads the Java runtimes: Temurin from Adoptium, for x86_64 and aarch64.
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

    /// Only the CPU's own architecture. Unlike the Mac with Rosetta 2, Linux can't run a JDK built for another one, so
    /// `preferX64` changes nothing here. Old versions get aarch64 natives from `LWJGLArm64Override` instead.
    nonisolated static func architecturesToTry(hostArch: String) -> [String] {
        [hostArch]
    }

    nonisolated static func adoptiumDownloadURLString(majorVersion: Int, arch: String) -> String {
        "https://api.adoptium.net/v3/binary/latest/\(majorVersion)/ga/linux/\(arch)/jdk/hotspot/normal/eclipse"
    }

    /// On Linux this limits the whole transfer, not the time without data. A JDK is about 200 MB, so an hour is
    /// enough from 60 KB/s up.
    nonisolated static let downloadTimeout: TimeInterval = 60 * 60

    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = downloadTimeout
        config.timeoutIntervalForResource = 2 * downloadTimeout
        return URLSession(configuration: config)
    }()

    nonisolated static func archLabel(_ arch: String) -> String {
        arch == "aarch64" ? "aarch64" : "x86_64"
    }

    private var cpuArchitecture: String { PlatformInfo.adoptiumArch }

    init(javaDirectory: URL) {
        self.baseDir = javaDirectory
    }

    /// Rounds up to the next LTS. Minecraft 1.17 asks for Java 16, but Adoptium doesn't build such short-lived versions
    /// for every architecture.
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
    func javaExecutable(forMajorVersion version: Int, preferX64: Bool = false) async throws -> String {
        let effectiveVersion = normalizeJavaVersion(version)
        if effectiveVersion != version {
            javaLogger.info("Normalized Java \(version) → \(effectiveVersion) (nearest LTS)")
        }

        for arch in Self.architecturesToTry(hostArch: cpuArchitecture) {
            let versionDir = baseDir.appendingPathComponent("temurin-\(effectiveVersion)-\(arch)")

            if let existing = findJavaExecutable(in: versionDir) {
                return existing
            }

            do {
                let javaPath = try await install(majorVersion: effectiveVersion, arch: arch, to: versionDir)
                javaLogger.info("Java \(effectiveVersion) installed natively for \(arch)")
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
        return Self.architecturesToTry(hostArch: cpuArchitecture).contains { arch in
            let versionDir = baseDir.appendingPathComponent("temurin-\(effectiveVersion)-\(arch)")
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
            guard name.hasPrefix("temurin-") else { return nil }
            let parts = name.components(separatedBy: "-")
            guard parts.count >= 3 else { return nil }
            return Int(parts[1])
        }.sorted()
    }

    // MARK: - Private

    /// Extracts into a staging folder next to `destination` and moves it into place with one rename, so
    /// `destination` is never half-extracted. Returns the `java` path.
    /// Throws `JavaError.notAvailable` if there is no build for this version and arch.
    private func downloadJava(majorVersion: Int, to destination: URL, arch: String) async throws -> String {
        isDownloading = true
        downloadProgress = "Downloading Java \(majorVersion) for \(Self.archLabel(arch))..."
        error = nil

        defer { isDownloading = false }

        let fm = FileManager.default

        let urlString = Self.adoptiumDownloadURLString(majorVersion: majorVersion, arch: arch)
        guard let url = URL(string: urlString) else {
            throw JavaError.invalidURL
        }

        #if os(Linux)
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.downloadTimeout
        let (tempURL, response) = try await Self.downloadSession.download(for: request)
        #else
        let (tempURL, response) = try await URLSession.onyxSession.download(from: url)
        #endif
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
        #if os(Linux)
        // Some distributions keep tar outside /usr/bin
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.environment = sanitizedEnvironment()
        process.arguments = ["tar", "-xzf", archivePath.path(percentEncoded: false), "-C", staging.path(percentEncoded: false), "--strip-components=1"]
        #else
        process.executableURL = URL(filePath: "/usr/bin/tar")
        process.arguments = ["-xzf", archivePath.path(percentEncoded: false), "-C", staging.path(percentEncoded: false), "--strip-components=1"]
        #endif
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

        #if !os(Linux)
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
        #endif

        guard let stagedJava = javaBinary(in: staging) else {
            javaLogger.error("Java \(majorVersion) \(arch) extracted but bin/java was not found")
            throw JavaError.extractionFailed
        }
        try setExecutablePermission(stagedJava.path(percentEncoded: false))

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
        let java = directory.appendingPathComponent("bin/java")
        return FileManager.default.fileExists(atPath: java.path(percentEncoded: false)) ? java : nil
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
        var jliCandidates = [
            home.appendingPathComponent("lib/libjli.so"),           // Java 9+
            home.appendingPathComponent("lib/server/libjvm.so"),    // Java 9+
        ]
        for libArch in ["amd64", "aarch64"] {
            jliCandidates.append(home.appendingPathComponent("lib/\(libArch)/jli/libjli.so"))         // Java 8
            jliCandidates.append(home.appendingPathComponent("jre/lib/\(libArch)/server/libjvm.so"))  // Java 8
        }
        if jliCandidates.contains(where: { fm.fileExists(atPath: $0.path(percentEncoded: false)) }) {
            return java.path(percentEncoded: false)
        }

        javaLogger.warning("Ignoring incomplete JDK at \(directory.lastPathComponent) (no libjli)")
        return nil
    }

    private func setExecutablePermission(_ path: String) throws {
        let fm = FileManager.default
        let current = try fm.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        let mode = (current?.intValue ?? 0o644) | 0o755
        try fm.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: path)
    }
}

enum JavaError: LocalizedError {
    case javaNotFound(Int)
    case invalidURL
    case downloadFailed(Int)
    case extractionFailed
    /// The vendor has no build for this version and architecture
    case notAvailable(Int, String)

    var errorDescription: String? {
        switch self {
        case .javaNotFound(let v): return "Java \(v) executable not found after installation"
        case .invalidURL: return "Invalid Adoptium API URL"
        case .downloadFailed(let v): return "Failed to download Java \(v)"
        case .extractionFailed: return "Failed to extract Java archive"
        case .notAvailable(let v, let arch): return "Java \(v) is not available for \(arch)"
        }
    }
}

