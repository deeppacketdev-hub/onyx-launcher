#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os
#endif
#if canImport(OSLog)
import OSLog
#endif

private let installerLogger = Logger(subsystem: "com.onyx.launcher", category: "HorizonReleaseInstaller")

/// Finds, downloads, verifies and installs Horizon releases from GitHub, off the main actor.
/// Throws `HorizonError`, or `CancellationError` when the task is cancelled.
struct HorizonReleaseInstaller: Sendable {
    let paths: HorizonPaths

    /// Horizon's public release keys (base64 Ed25519), from its `crates/horizon-release-sign/release-keys.txt`.
    /// The first is GitHub's, the second (added 2026-12-06) GitLab's. A release may be signed with only one of them.
    static let releasePublicKeys = [
        "MU4oiIQcCxkZvbwSjjXs7SySCuM6ywRQ3nGaJYZG0gw=",
        "m++JJAsVOqwwVfOArWR4yvwctB7mxJbeapvFs2ZcUfw=",
    ]
    /// Since 2026-10-28 Horizon ships only as the Nightly, a pre-release under the moving tag `nightly`. v0.2.97 was the
    /// last `v*` release. Ask for it by tag: the `launcher@*` and `sdk-*` releases crowd it out of the release list.
    static let nightlyURL = "https://api.github.com/repos/horizon-rust/horizon/releases/tags/nightly"
    static let nightlyTag = "nightly"
    // Linux has only an x86_64 build. The files inside are the same.
    #if os(Linux)
    static let archiveName = "horizon-linux-x86_64.tar.gz"
    #else
    static let archiveName = "horizon-macos-arm64.zip"
    #endif
    static let checksumsName = "SHA256SUMS"
    /// Signs the Nightly's own version (`horizon release nightly-<date>-<commit>`), so an older Nightly can't be
    /// served as a newer one. `SHA256SUMS.sig` names only the channel, not the version.
    static let signatureName = "SHA256SUMS.v2.sig"
    /// The only folder inside the archive.
    #if os(Linux)
    static let archiveFolder = "horizon-linux-x86_64"
    #else
    static let archiveFolder = "horizon-macos-arm64"
    #endif
    /// Marks a release folder as complete. A folder without it doesn't count as installed.
    static let completeMarkerName = ".onyx-complete"

    // MARK: - Latest release

    /// The current Nightly.
    func latestRelease() async throws -> HorizonRelease {
        guard let url = URL(string: Self.nightlyURL) else { throw HorizonError.network("Invalid Nightly URL") }
        let data = try await Self.fetch(url, accept: "application/vnd.github+json")
        return try Self.parseNightly(data)
    }

    private struct GitHubRelease: Decodable {
        let tagName: String?
        let name: String?
        let draft: Bool?
        let publishedAt: Date?
        let assets: [GitHubAsset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name, draft
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct GitHubAsset: Decodable {
        let name: String?
        let size: Int?
        let browserDownloadURL: String?

        enum CodingKeys: String, CodingKey {
            case name, size
            case browserDownloadURL = "browser_download_url"
        }
    }

    /// Reads GitHub's answer for the `nightly` tag. The title names the date and the commit: 2026-11-22 and f1bb66f
    /// install as `nightly-2026-11-22-f1bb66f`, and `SHA256SUMS.v2.sig` has to be signed for exactly that.
    /// Throws `.noMacRelease` when this platform's archive or the signed checksums are missing.
    static func parseNightly(_ data: Data) throws -> HorizonRelease {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entry: GitHubRelease
        do {
            entry = try decoder.decode(GitHubRelease.self, from: data)
        } catch {
            installerLogger.error("Unexpected GitHub release response: \(error.localizedDescription)")
            throw HorizonError.network("Unexpected GitHub release response")
        }
        guard entry.tagName == nightlyTag, entry.draft != true else {
            installerLogger.error("GitHub answered with release \(entry.tagName ?? "(none)") for the Nightly")
            throw HorizonError.network("Unexpected GitHub release response")
        }
        // The signature binds the checksums to this version, so a build that doesn't name it can't be checked
        guard let title = entry.name, let version = nightlyVersion(fromTitle: title) else {
            installerLogger.error("The Nightly's title \(entry.name ?? "(none)") doesn't name its date and commit")
            throw HorizonError.signatureInvalid
        }

        func asset(_ name: String) -> (url: URL, size: Int)? {
            guard let found = entry.assets?.first(where: { $0.name == name }),
                  let link = found.browserDownloadURL, let url = URL(string: link),
                  url.scheme == "https" else { return nil }
            return (url, found.size ?? 0)
        }
        guard let archive = asset(archiveName), let sums = asset(checksumsName),
              let signature = asset(signatureName) else {
            installerLogger.error("Horizon \(version) has no \(archiveName) with signed checksums")
            throw HorizonError.noMacRelease
        }
        return HorizonRelease(
            tag: version,
            title: title,
            publishedAt: entry.publishedAt,
            archiveURL: archive.url,
            archiveName: archiveName,
            archiveSize: archive.size,
            checksumsURL: sums.url,
            signatureURL: signature.url
        )
    }

    /// Turns `Nightly <yyyy-mm-dd> <middle dot> <commit>` into `nightly-<yyyy-mm-dd>-<commit>`. The commit is 7 to 40
    /// lowercase hex digits. As strict as Horizon's launcher (`build_title_version` in crates/horizon-release-sign).
    static func nightlyVersion(fromTitle title: String) -> String? {
        let prefix = "Nightly "
        guard title.hasPrefix(prefix) else { return nil }
        // Search after the prefix: in a title without a date the separator would start inside it
        let rest = title.dropFirst(prefix.count)
        guard let separator = rest.range(of: " · ") else { return nil }
        let date = rest[..<separator.lowerBound]
        let commit = rest[separator.upperBound...]
        let isDate = date.unicodeScalars.count == 10 && date.unicodeScalars.enumerated().allSatisfy { index, scalar in
            index == 4 || index == 7 ? scalar == "-" : ("0"..."9").contains(scalar)
        }
        let isCommit = (7...40).contains(commit.unicodeScalars.count) && commit.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }
        guard isDate, isCommit else { return nil }
        return "\(nightlyTag)-\(date)-\(commit)"
    }

    /// The tag becomes a folder name, so only letters, digits, `.`, `-` and `_` may follow `nightly-` or `v`, and no
    /// `..`. The `v` is for releases older than the Nightly.
    static func isSafeTag(_ tag: String) -> Bool {
        let prefix = tag.hasPrefix("\(nightlyTag)-") ? "\(nightlyTag)-" : "v"
        guard tag.hasPrefix(prefix), tag.count > prefix.count, tag.count <= 64, !tag.contains("..") else { return false }
        return tag.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
        }
    }

    // MARK: - Signature and checksums

    /// One valid line in `signatures` is enough: an Ed25519 signature by one of the release keys over
    /// `"horizon release <tag>\n"` followed by the bytes of SHA256SUMS.
    static func verifySignature(checksums: Data, signatures: Data, tag: String) -> Bool {
        var message = Data("horizon release \(tag)\n".utf8)
        message.append(checksums)

        let keys: [Curve25519.Signing.PublicKey] = releasePublicKeys.compactMap { encoded in
            guard let raw = Data(base64Encoded: encoded) else { return nil }
            do {
                return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
            } catch {
                installerLogger.error("Invalid built-in Horizon release key: \(error.localizedDescription)")
                return nil
            }
        }

        let lines = String(decoding: signatures, as: UTF8.self).split(whereSeparator: \.isNewline)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let signature = Data(base64Encoded: trimmed) else { continue }
            if keys.contains(where: { $0.isValidSignature(signature, for: message) }) {
                return true
            }
        }
        return false
    }

    /// Looks up `fileName` in a list in `sha256sum` format. Returns lowercase hex.
    static func expectedSHA256(in sums: Data, for fileName: String) -> String? {
        for line in String(decoding: sums, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            var name = parts[1].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }  // binary-mode marker
            let hex = parts[0].lowercased()
            if name == fileName, hex.count == 64, hex.allSatisfy(\.isHexDigit) {
                return hex
            }
        }
        return nil
    }

    /// Reads in chunks, so the whole archive doesn't end up in memory.
    static func sha256(ofFile url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            installerLogger.error("Cannot open \(url.lastPathComponent) to hash it: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot read \(url.lastPathComponent)")
        }
        defer {
            do { try handle.close() } catch {
                installerLogger.error("Failed to close \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            installerLogger.error("Failed to read \(url.lastPathComponent) while hashing: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot read \(url.lastPathComponent)")
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Install

    /// Returns the installed folder, `paths.release(tag)`. Nothing gets there before the signature over SHA256SUMS, the
    /// archive's SHA-256 and the client's options are checked. An installed release with the same tag is replaced.
    /// `progress` gets the archive's download fraction (0...1).
    func install(_ release: HorizonRelease, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard Self.isSafeTag(release.tag) else {
            throw HorizonError.archiveLayout("Unexpected release tag \(release.tag)")
        }
        let fm = FileManager.default
        let staging = paths.downloads.appendingPathComponent(release.tag)
        Self.removeIfPresent(staging)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            installerLogger.error("Cannot create \(staging.path(percentEncoded: false)): \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot create the download folder")
        }
        defer { Self.removeIfPresent(staging) }

        let sums = try await Self.fetch(release.checksumsURL, accept: nil)
        let signatures = try await Self.fetch(release.signatureURL, accept: nil)
        guard Self.verifySignature(checksums: sums, signatures: signatures, tag: release.tag) else {
            installerLogger.error("SHA256SUMS of Horizon \(release.tag) is not signed by a known key")
            throw HorizonError.signatureInvalid
        }
        guard let expected = Self.expectedSHA256(in: sums, for: release.archiveName) else {
            installerLogger.error("SHA256SUMS of Horizon \(release.tag) has no entry for \(release.archiveName)")
            throw HorizonError.checksumMismatch
        }

        let archive = staging.appendingPathComponent(Self.archiveName)
        progress(0)
        try await Self.download(release.archiveURL, to: archive, expectedSize: release.archiveSize, progress: progress)
        try Task.checkCancellation()
        let actual = try Self.sha256(ofFile: archive)
        guard actual == expected else {
            installerLogger.error("Horizon \(release.tag) archive SHA-256 \(actual) does not match the signed \(expected)")
            throw HorizonError.checksumMismatch
        }
        progress(1)

        let unpacked = staging.appendingPathComponent("unpacked")
        do {
            try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        } catch {
            installerLogger.error("Cannot create \(unpacked.path(percentEncoded: false)): \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot create the unpack folder")
        }
        #if os(Linux)
        let unpacker = "tar"
        let unpackExecutable = URL(filePath: "/usr/bin/env")
        let unpackArguments = ["tar", "-xzf", archive.path(percentEncoded: false), "-C", unpacked.path(percentEncoded: false)]
        #else
        let unpacker = "ditto"
        let unpackExecutable = URL(filePath: "/usr/bin/ditto")
        let unpackArguments = ["-x", "-k", archive.path(percentEncoded: false), unpacked.path(percentEncoded: false)]
        #endif
        let unpackStatus: Int32?
        do {
            unpackStatus = try await Self.run(
                unpackExecutable,
                arguments: unpackArguments,
                output: nil,
                timeout: .seconds(300)
            )
        } catch {
            installerLogger.error("Cannot start \(unpacker): \(error.localizedDescription)")
            throw HorizonError.archiveLayout("Cannot unpack the archive")
        }
        guard unpackStatus == 0 else {
            throw HorizonError.archiveLayout("\(unpacker) exited with \(unpackStatus.map { "\($0)" } ?? "timeout")")
        }
        try Task.checkCancellation()
        let folder = try Self.checkLayout(unpacked)

        #if !os(Linux)
        await Self.clearQuarantine(folder)
        #endif
        try await Self.checkClientOptions(folder, scratch: staging)

        do {
            try Data().write(to: folder.appendingPathComponent(Self.completeMarkerName), options: .atomic)
        } catch {
            installerLogger.error("Cannot write the install marker: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot finish the install")
        }

        let destination = paths.release(release.tag)
        do {
            try fm.createDirectory(at: paths.releases, withIntermediateDirectories: true)
        } catch {
            installerLogger.error("Cannot create \(paths.releases.path(percentEncoded: false)): \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot create the releases folder")
        }
        // The old install of this tag comes back if the new one can't be moved into place
        let previous = staging.appendingPathComponent("previous")
        let hadPrevious = fm.fileExists(atPath: destination.path(percentEncoded: false))
        if hadPrevious {
            do {
                try fm.moveItem(at: destination, to: previous)
            } catch {
                installerLogger.error("Cannot move the old \(release.tag) aside: \(error.localizedDescription)")
                throw HorizonError.fileSystem("Cannot replace the installed release")
            }
        }
        do {
            try fm.moveItem(at: folder, to: destination)
        } catch {
            installerLogger.error("Cannot move Horizon \(release.tag) into place: \(error.localizedDescription)")
            if hadPrevious {
                do {
                    try fm.moveItem(at: previous, to: destination)
                } catch {
                    installerLogger.error("Cannot restore the old \(release.tag): \(error.localizedDescription)")
                }
            }
            throw HorizonError.fileSystem("Cannot move the release into place")
        }
        installerLogger.info("Installed Horizon \(release.tag)")
        return destination
    }

    /// The archive must hold only `archiveFolder`, with the client, the preparer and `research-lock.json` in it.
    /// Returns that folder.
    private static func checkLayout(_ unpacked: URL) throws -> URL {
        let fm = FileManager.default
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: unpacked.path(percentEncoded: false))
                .filter { $0 != ".DS_Store" && $0 != "__MACOSX" }
        } catch {
            installerLogger.error("Cannot list the unpacked archive: \(error.localizedDescription)")
            throw HorizonError.archiveLayout("Cannot list the unpacked archive")
        }
        guard entries == [archiveFolder] else {
            throw HorizonError.archiveLayout("Expected only \(archiveFolder)/ in the archive, found \(entries.sorted().joined(separator: ", "))")
        }
        let folder = unpacked.appendingPathComponent(archiveFolder)
        for tool in ["horizon-client", "horizon-prepare"] {
            let path = folder.appendingPathComponent(tool).path(percentEncoded: false)
            guard fm.isExecutableFile(atPath: path) else {
                throw HorizonError.archiveLayout("\(tool) is missing or not executable")
            }
        }
        guard fm.fileExists(atPath: folder.appendingPathComponent("research-lock.json").path(percentEncoded: false)) else {
            throw HorizonError.archiveLayout("research-lock.json is missing")
        }
        return folder
    }

    #if !os(Linux)
    /// The binaries are only ad-hoc signed, so Gatekeeper would block them with a quarantine flag. Usually there is no
    /// flag, so a failure is just logged.
    private static func clearQuarantine(_ folder: URL) async {
        do {
            let status = try await run(
                URL(filePath: "/usr/bin/xattr"),
                arguments: ["-dr", "com.apple.quarantine", folder.path(percentEncoded: false)],
                output: nil,
                timeout: .seconds(60)
            )
            if status != 0 {
                installerLogger.info("xattr exited with \(status.map { "\($0)" } ?? "timeout") clearing quarantine (usually: no flag set)")
            }
        } catch {
            installerLogger.error("Failed to clear quarantine on Horizon: \(error.localizedDescription)")
        }
    }
    #endif

    /// Onyx passes the account with `--session-file`, so a client that doesn't know it is refused.
    private static func checkClientOptions(_ folder: URL, scratch: URL) async throws {
        let outputURL = scratch.appendingPathComponent("client-help.txt")
        guard FileManager.default.createFile(atPath: outputURL.path(percentEncoded: false), contents: nil) else {
            throw HorizonError.fileSystem("Cannot create \(outputURL.lastPathComponent)")
        }
        let output: FileHandle
        do {
            output = try FileHandle(forWritingTo: outputURL)
        } catch {
            installerLogger.error("Cannot open \(outputURL.lastPathComponent): \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot open \(outputURL.lastPathComponent)")
        }

        let status: Int32?
        do {
            status = try await run(
                folder.appendingPathComponent("horizon-client"),
                arguments: ["--help"],
                output: output,
                timeout: .seconds(15)
            )
        } catch {
            installerLogger.error("Cannot start horizon-client --help: \(error.localizedDescription)")
            closeQuietly(output)
            throw HorizonError.incompatibleClient
        }
        closeQuietly(output)

        let help: Data
        do {
            help = try Data(contentsOf: outputURL)
        } catch {
            installerLogger.error("Cannot read the client's help: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot read the client's help")
        }
        // On an older system the client may not start at all, then its output names the missing library or glibc version
        if status != 0, let loaderError = HorizonError.fromLoaderOutput(String(decoding: help, as: UTF8.self)) {
            installerLogger.error("horizon-client --help cannot start: \(String(decoding: help, as: UTF8.self))")
            throw loaderError
        }
        guard status == 0, String(decoding: help, as: UTF8.self).contains("--session-file") else {
            installerLogger.error("horizon-client --help (exit \(status.map { "\($0)" } ?? "timeout")) does not list --session-file")
            throw HorizonError.incompatibleClient
        }
    }

    // MARK: - Installed releases

    /// Tags of the completely installed releases.
    func installedTags() throws -> [String] {
        let fm = FileManager.default
        let releasesPath = paths.releases.path(percentEncoded: false)
        guard fm.fileExists(atPath: releasesPath) else { return [] }
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: releasesPath)
        } catch {
            installerLogger.error("Cannot list Horizon releases: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot list the installed releases")
        }
        return entries
            .filter { Self.isSafeTag($0) }
            .filter { fm.fileExists(atPath: paths.release($0).appendingPathComponent(Self.completeMarkerName).path(percentEncoded: false)) }
            .sorted()
    }

    /// Removes everything in the releases folder except `keep`, incomplete installs too.
    func prune(keeping keep: Set<String>) throws {
        let fm = FileManager.default
        let releasesPath = paths.releases.path(percentEncoded: false)
        guard fm.fileExists(atPath: releasesPath) else { return }
        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: releasesPath)
        } catch {
            installerLogger.error("Cannot list Horizon releases: \(error.localizedDescription)")
            throw HorizonError.fileSystem("Cannot list the installed releases")
        }
        var failed: [String] = []
        for entry in entries where !keep.contains(entry) {
            do {
                try fm.removeItem(at: paths.releases.appendingPathComponent(entry))
            } catch {
                installerLogger.error("Cannot remove Horizon release \(entry): \(error.localizedDescription)")
                failed.append(entry)
            }
        }
        if !failed.isEmpty {
            throw HorizonError.fileSystem("Cannot remove \(failed.joined(separator: ", "))")
        }
    }

    // MARK: - Network

    private static let userAgent = "OnyxLauncher"

    /// For small files: the release info, checksums and signature.
    private static func fetch(_ url: URL, accept: String?) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            installerLogger.error("GET \(url.lastPathComponent) failed: \(error.localizedDescription)")
            throw HorizonError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw HorizonError.network("No HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            installerLogger.error("GET \(url.lastPathComponent) returned HTTP \(http.statusCode)")
            throw HorizonError.network("HTTP \(http.statusCode)")
        }
        return data
    }

    /// Cancelling the calling task cancels the download.
    private static func download(
        _ url: URL,
        to destination: URL,
        expectedSize: Int,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let delegate = ArchiveDownloadDelegate(destination: destination, expectedSize: expectedSize, progress: progress)
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 1800
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request)
        try Task.checkCancellation()

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    delegate.begin(continuation)
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if let horizonError = error as? HorizonError { throw horizonError }
            installerLogger.error("Downloading \(url.lastPathComponent) failed: \(error.localizedDescription)")
            throw HorizonError.network(error.localizedDescription)
        }
    }

    // MARK: - Processes

    /// Returns the exit status, or nil when the tool was still running after `timeout` and got terminated.
    /// `output` is a file, because a pipe could fill up and block the tool.
    private static func run(_ executable: URL, arguments: [String], output: FileHandle?, timeout: Duration) async throws -> Int32? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        // Inside an AppImage LD_LIBRARY_PATH and similar variables point at our own libraries
        process.environment = sanitizedEnvironment()
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = output ?? FileHandle.nullDevice

        let running = RunningProcess(process)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let watchdog = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return  // finished in time
            }
            timedOut.withLock { $0 = true }
            running.terminate()
        }
        defer { watchdog.cancel() }

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { finished in
                continuation.resume(returning: finished.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                // terminationHandler never fires if the process didn't start, so resume here
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        return timedOut.withLock { $0 } ? nil : status
    }

    private static func closeQuietly(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            installerLogger.error("Failed to close a file: \(error.localizedDescription)")
        }
    }

    private static func removeIfPresent(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            installerLogger.error("Failed to remove \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }
}

/// Lets the watchdog terminate a `Process` from another task.
private final class RunningProcess: @unchecked Sendable {
    // Process.terminate() is safe to call from any thread once the process runs
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }
}

/// Reports progress and moves the finished file into place before URLSession deletes it.
/// Callbacks arrive one at a time on the session's delegate queue.
private final class ArchiveDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Error>?
        var failure: HorizonError?
        /// How the task ended. It can end before `begin`, for example when cancelled right away.
        var completion: Result<Void, HorizonError>?
    }

    private let destination: URL
    private let expectedSize: Int
    private let progress: @Sendable (Double) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(destination: URL, expectedSize: Int, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.expectedSize = expectedSize
        self.progress = progress
    }

    func begin(_ continuation: CheckedContinuation<Void, Error>) {
        let finished = state.withLock { current -> Result<Void, HorizonError>? in
            if let completion = current.completion { return completion }
            current.continuation = continuation
            return nil
        }
        if let finished { continuation.resume(with: finished) }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : Int64(expectedSize)
        guard total > 0 else { return }
        progress(min(1, Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            installerLogger.error("Archive download returned HTTP \(http.statusCode)")
            state.withLock { $0.failure = .network("HTTP \(http.statusCode)") }
            return
        }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
        } catch {
            installerLogger.error("Cannot keep the downloaded archive: \(error.localizedDescription)")
            state.withLock { $0.failure = .fileSystem("Cannot keep the downloaded archive") }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // A cancelled download also ends up here, the caller tells it apart
        let failedWith = error.map { HorizonError.network($0.localizedDescription) }
        let (continuation, result) = state.withLock { current -> (CheckedContinuation<Void, Error>?, Result<Void, HorizonError>) in
            let result: Result<Void, HorizonError>
            if let failedWith {
                result = .failure(failedWith)
            } else if let failure = current.failure {
                result = .failure(failure)
            } else {
                result = .success(())
            }
            let continuation = current.continuation
            current.continuation = nil
            current.completion = result
            return (continuation, result)
        }
        continuation?.resume(with: result)
    }
}
