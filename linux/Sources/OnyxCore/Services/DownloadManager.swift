import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(OSLog)
import OSLog
#endif

private let downloadLogger = Logger(subsystem: "com.onyx.launcher", category: "DownloadManager")

struct DownloadItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let destination: URL
    let expectedSHA1: String?
    let expectedSize: Int?
    let label: String  // Shown in the progress and in errors
    /// Check the SHA1 of an existing file even if its size matches. The client jar and the asset index are named after
    /// a version id, and Mojang sometimes republishes them under the same name with the same size.
    var verifyExistingSHA1: Bool = false
}

struct DownloadProgress: Sendable {
    var totalFiles: Int = 0
    var completedFiles: Int = 0
    var skippedFiles: Int = 0
    var failedFiles: Int = 0
    var currentFile: String = ""
    var totalBytes: Int64 = 0
    var downloadedBytes: Int64 = 0

    var fraction: Double {
        guard totalFiles > 0 else { return 0 }
        return Double(completedFiles + skippedFiles) / Double(totalFiles)
    }

    var isComplete: Bool {
        (completedFiles + skippedFiles + failedFiles) >= totalFiles
    }
}

/// Downloads many files at once, checks their SHA1 and falls back to a mirror.
@MainActor
@Observable
final class DownloadManager {
    var progress = DownloadProgress()
    var isDownloading = false
    var errors: [String] = []
    var isCancelled = false

    @ObservationIgnored private var progressBacking = DownloadProgress()
    @ObservationIgnored private var lastUpdateTime: Double = 0

    private let maxConcurrent = 32
    private var downloadTask: Task<Void, Never>?

    /// Shorter request timeout than `onyxSession`, to get to the mirror faster
    private static let downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        // On Linux this limits the whole transfer, so every request gets a timeout that fits the size of its file, see
        // `requestTimeout`. Elsewhere it is the time without data, and a slow connection needs some
        config.timeoutIntervalForRequest = 15
        #if canImport(Darwin)
        config.timeoutIntervalForResource = 300
        #else
        config.timeoutIntervalForResource = 6 * 60 * 60
        #endif
        return URLSession(configuration: config)
    }()

    /// The first item for each destination, in the original order.
    nonisolated static func uniqueByDestination(_ items: [DownloadItem]) -> [DownloadItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.destination.standardizedFileURL.path(percentEncoded: false)).inserted }
    }

    /// Only used on Linux. 20 seconds to connect and get the first byte, because 32 transfers run side by side, and then
    /// enough for 64 KB/s.
    nonisolated static func requestTimeout(forExpectedSize size: Int?) -> TimeInterval {
        guard let size, size > 0 else { return 30 }
        return 20 + Double(size) / 65_536
    }

    /// The URL itself and, for Mojang's hosts, the same file on the BMCLAPI mirror.
    nonisolated static func mirrorCandidates(for url: URL) -> [URL] {
        var candidates: [URL] = [url]
        guard let host = url.host?.lowercased() else { return candidates }

        if host == "launchermeta.mojang.com" || host == "piston-meta.mojang.com" || host == "launcher.mojang.com" || host == "piston-data.mojang.com" {
            if var comp = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                comp.host = "bmclapi2.bangbang93.com"
                if let mirrorURL = comp.url {
                    candidates.append(mirrorURL)
                }
            }
        } else if host == "libraries.minecraft.net" {
            let path = url.path(percentEncoded: false)
            let mirrorStr = "https://bmclapi2.bangbang93.com/maven\(path.hasPrefix("/") ? "" : "/")\(path)"
            if let mirrorURL = URL(string: mirrorStr) {
                candidates.append(mirrorURL)
            }
        } else if host == "resources.download.minecraft.net" {
            let path = url.path(percentEncoded: false)
            let mirrorStr = "https://bmclapi2.bangbang93.com/assets\(path.hasPrefix("/") ? "" : "/")\(path)"
            if let mirrorURL = URL(string: mirrorStr) {
                candidates.append(mirrorURL)
            }
        }

        return HostHealthTracker.shared.prioritizeURLs(candidates)
    }

    /// Does not throw. Files that failed are counted in `progress` and listed in `errors`.
    func download(items requested: [DownloadItem]) async {
        // Some versions list a library twice, 1.16.5 has text2speech two times. Both downloads would write the same file
        // and the second one would fail
        let items = Self.uniqueByDestination(requested)
        guard !items.isEmpty else { return }

        isCancelled = false
        isDownloading = true
        errors = []
        progressBacking = DownloadProgress(totalFiles: items.count)
        progress = progressBacking
        lastUpdateTime = Date().timeIntervalSince1970

        let session = Self.downloadSession

        let task = Task {
            await withTaskGroup(of: (Bool, Int, String?).self) { group in
                var submitted = 0

                for item in items {
                    if Task.isCancelled || self.isCancelled { break }

                    if submitted >= maxConcurrent {
                        if let result = await group.next() {
                            applyResult(result)
                        }
                    }

                    let expectedSHA1 = item.expectedSHA1
                    let destination = item.destination
                    let url = item.url
                    let label = item.label

                    group.addTask {
                        if Self.existingFileIsValid(item) {
                            return (true, 0, nil)  // 0 bytes: counted as skipped
                        }

                        let parentDir = destination.deletingLastPathComponent()
                        do {
                            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                        } catch {
                            return (false, 0, "[\(label)] Failed to create directory: \(error)")
                        }

                        let candidateURLs = Self.mirrorCandidates(for: url)
                        var downloadedFile: URL? = nil
                        var lastErrorMsg = "Failed to download from all mirrors"

                        // One dropped connection among thousands of files must not fail the whole install, so every
                        // file gets three rounds over its mirrors
                        for attempt in 0..<3 {
                        if attempt > 0 {
                            try? await Task.sleep(for: .milliseconds(400 * attempt))
                        }
                        if Task.isCancelled { break }
                        for candidateURL in candidateURLs {
                            let candidateHost = candidateURL.host ?? ""
                            do {
                                var request = URLRequest(url: candidateURL)
                                request.setValue("OnyxLauncher/1.0", forHTTPHeaderField: "User-Agent")
                                #if !canImport(Darwin)
                                request.timeoutInterval = Self.requestTimeout(forExpectedSize: item.expectedSize)
                                #endif

                                let (tempFile, response) = try await session.download(for: request)

                                guard let httpResponse = response as? HTTPURLResponse,
                                      (200...399).contains(httpResponse.statusCode) else {
                                    Self.discard(tempFile)
                                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                                    lastErrorMsg = "[\(label)] HTTP \(status)"
                                    if HostHealthTracker.isHostFailure(httpStatus: status) {
                                        HostHealthTracker.shared.markUnhealthy(candidateHost)
                                    }
                                    continue
                                }

                                if let sha1 = expectedSHA1 {
                                    guard Self.verifySHA1(file: tempFile, expected: sha1) else {
                                        Self.discard(tempFile)
                                        lastErrorMsg = "[\(label)] SHA1 mismatch"
                                        continue
                                    }
                                }

                                downloadedFile = tempFile
                                HostHealthTracker.shared.markHealthy(candidateHost)
                                break
                            } catch {
                                lastErrorMsg = "[\(label)] \(error.localizedDescription)"
                                if HostHealthTracker.isHostFailure(error) {
                                    HostHealthTracker.shared.markUnhealthy(candidateHost)
                                }
                                continue
                            }
                        }
                        if downloadedFile != nil { break }
                        }

                        guard let tempFile = downloadedFile else {
                            downloadLogger.error("Download failed for \(label): \(lastErrorMsg)")
                            return (false, 0, lastErrorMsg)
                        }

                        do {
                            let size = try Self.fileSize(of: tempFile)
                            try Self.moveIntoPlace(tempFile, to: destination)
                            return (true, size, nil)
                        } catch {
                            Self.discard(tempFile)
                            return (false, 0, "[\(label)] Write failed: \(error.localizedDescription)")
                        }
                    }
                    submitted += 1

                    progressBacking.currentFile = label
                }

                for await result in group {
                    applyResult(result)
                }
            }
        }
        downloadTask = task
        // The work has its own Task so that cancel() can stop it. Such a task does not notice when the caller is
        // cancelled, so pass that on
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if task.isCancelled {
            isCancelled = true
        }

        isDownloading = false
    }

    func cancel() {
        isCancelled = true
        downloadTask?.cancel()
        isDownloading = false
        progress.currentFile = ""
    }

    // MARK: - Private

    private func applyResult(_ result: (Bool, Int, String?)) {
        let (success, bytes, errorMsg) = result
        if let errorMsg {
            progressBacking.failedFiles += 1
            errors.append(errorMsg)
        } else if success && bytes == 0 {
            progressBacking.skippedFiles += 1
        } else {
            progressBacking.completedFiles += 1
            progressBacking.downloadedBytes += Int64(bytes)
        }

        let now = Date().timeIntervalSince1970
        if now - lastUpdateTime > 0.1 || progressBacking.isComplete {
            progress = progressBacking
            lastUpdateTime = now
        }
    }

    private nonisolated static func fileSize(of file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        return (attributes[.size] as? NSNumber)?.intValue ?? 0
    }

    private nonisolated static func discard(_ file: URL) {
        do {
            try FileManager.default.removeItem(at: file)
        } catch CocoaError.fileNoSuchFile {
            // already gone
        } catch {
            downloadLogger.error("Could not remove temporary download \(file.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// The temporary folder is often on another disk, so the file is first moved next to its destination and then
    /// renamed. `moveItem` does not replace files, so the old one goes just before that.
    private nonisolated static func moveIntoPlace(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).part")
        do {
            try fm.moveItem(at: source, to: staging)
        } catch {
            downloadLogger.info("Move to \(staging.lastPathComponent) failed (\(error.localizedDescription)), copying instead")
            try fm.copyItem(at: source, to: staging)
            discard(source)
        }
        do {
            if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: staging, to: destination)
        } catch {
            discard(staging)
            throw error
        }
    }

    /// Lowercase hex.
    nonisolated static func sha1Hash(data: Data) -> String {
        let digest = Insecure.SHA1.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Jars are zips and start with `PK\x03\x04`. An error page saved as a jar does not.
    nonisolated static func hasZipMagic(_ data: Data) -> Bool {
        data.count >= 4 && data.prefix(4).elementsEqual([0x50, 0x4B, 0x03, 0x04])
    }

    /// Also false for a missing or empty file.
    nonisolated static func isZipFile(at url: URL) -> Bool {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            return false
        }
        defer {
            do { try handle.close() } catch { downloadLogger.error("Failed to close \(url.lastPathComponent): \(error.localizedDescription)") }
        }
        do {
            guard let head = try handle.read(upToCount: 4) else { return false }
            return hasZipMagic(head)
        } catch {
            downloadLogger.error("Failed to read \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    /// Whether the file on disk can be kept. A matching size is enough, because assets and libraries have their hash
    /// or version in the path. `verifyExistingSHA1` checks the hash too. Without an expected size the SHA1 decides.
    nonisolated static func existingFileIsValid(_ item: DownloadItem) -> Bool {
        let filePath = item.destination.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: filePath) else { return false }

        guard let expectedSize = item.expectedSize else {
            guard let sha1 = item.expectedSHA1 else { return false }
            return verifySHA1(file: item.destination, expected: sha1)
        }

        let fileSize: Int64
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: filePath)
            // The value is a UInt64 on Linux, so a cast to Int64 fails there
            guard let size = (attributes[.size] as? NSNumber)?.int64Value else { return false }
            fileSize = size
        } catch {
            downloadLogger.error("[\(item.label)] Could not read the existing file's size: \(error.localizedDescription)")
            return false
        }
        guard fileSize == Int64(expectedSize) else { return false }

        guard item.verifyExistingSHA1, let sha1 = item.expectedSHA1 else { return true }
        if verifySHA1(file: item.destination, expected: sha1) { return true }
        downloadLogger.warning("[\(item.label)] Existing file has the right size but not the expected SHA1, downloading it again")
        return false
    }

    nonisolated static func verifySHA1(file: URL, expected: String) -> Bool {
        let filePath = file.path(percentEncoded: false)
        guard let attr = try? FileManager.default.attributesOfItem(atPath: filePath),
              let fileSize = (attr[.size] as? NSNumber)?.int64Value else { return false }

        // Reading a small file in one go is much faster than streaming it
        if fileSize < 10 * 1024 * 1024 {
            guard let data = try? Data(contentsOf: file) else { return false }
            return sha1Hash(data: data) == expected
        }

        guard let stream = InputStream(url: file) else { return false }
        stream.open()
        defer { stream.close() }

        var hasher = Insecure.SHA1()
        let bufferSize = 65536
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            hasher.update(data: buffer[..<read])
        }

        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return hex == expected
    }
}

enum DownloadError: LocalizedError {
    case badResponse(String)
    case sha1Mismatch(file: String, expected: String, actual: String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .badResponse(let url):
            return "Bad response from \(url)"
        case .sha1Mismatch(let file, let expected, let actual):
            return "SHA1 mismatch for \(file): expected \(expected), got \(actual)"
        case .downloadFailed(let msg):
            return msg
        }
    }
}

