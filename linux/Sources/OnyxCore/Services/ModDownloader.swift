import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "ModDownloader")

/// `errorDescription` is a localization key for the caller to translate, except for `notAvailable`.
enum ModInstallError: LocalizedError, Equatable {
    case invalidFileName(String)
    case badStatus(Int)
    case hashMismatch(String)
    case notAvailable
    case duplicate(String)
    case wrongModpackTarget

    var errorDescription: String? {
        switch self {
        case .invalidFileName, .badStatus, .hashMismatch: return "mod_error_download"
        case .notAvailable: return "No compatible version found"
        case .duplicate: return "mod_error_duplicate"
        case .wrongModpackTarget: return "modpack_error_version"
        }
    }
}

/// Requests to Modrinth and CurseForge. 429 and gateway errors are retried.
enum ModHTTP {
    /// Modrinth asks for a User-Agent that identifies the app.
    static let userAgent = ServiceKeys.userAgent
    static let maxAttempts = 3

    static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            let (data, response) = try await URLSession.onyxSession.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if attempt < maxAttempts,
               let delay = ModCompatibility.retryDelay(statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), attempt: attempt) {
                logger.info("HTTP \(http.statusCode) for \(request.url?.host() ?? "?"), retrying in \(delay)s")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            return (data, http)
        }
    }

    /// Throws on anything but a 200.
    static func json<T: Decodable>(_ type: T.Type, for request: URLRequest) async throws -> T {
        let (data, http) = try await data(for: request)
        guard http.statusCode == 200 else { throw ModInstallError.badStatus(http.statusCode) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func download(for request: URLRequest) async throws -> URL {
        var attempt = 0
        while true {
            attempt += 1
            let (tempURL, response) = try await URLSession.onyxSession.download(for: request)
            guard let http = response as? HTTPURLResponse else {
                removeQuietly(tempURL)
                throw URLError(.badServerResponse)
            }
            if (200...299).contains(http.statusCode) {
                return tempURL
            }
            removeQuietly(tempURL)
            if attempt < maxAttempts,
               let delay = ModCompatibility.retryDelay(statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"), attempt: attempt) {
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            throw ModInstallError.badStatus(http.statusCode)
        }
    }

    static func removeQuietly(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            logger.error("Could not remove \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

/// A download goes into a hidden `.part` file next to the destination and replaces it only after the size
/// and hash check. A failed one leaves nothing behind and never touches the existing file.
enum ModFileInstaller {
    struct Expected: Sendable {
        var sha1: String?
        var sha512: String?
        var size: Int?

        static let none = Expected(sha1: nil, sha512: nil, size: nil)

        var hasHash: Bool { !(sha1 ?? "").isEmpty || !(sha512 ?? "").isEmpty }
    }

    /// Skips the download when the file is already there with the expected hash.
    static func install(
        from url: URL,
        fileName rawName: String,
        into directory: URL,
        expected: Expected,
        headers: [String: String] = [:]
    ) async throws -> URL {
        guard let fileName = ModCompatibility.safeFileName(rawName) else {
            throw ModInstallError.invalidFileName(rawName)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(fileName)
        guard ModCompatibility.isContained(destination, in: directory) else {
            throw ModInstallError.invalidFileName(rawName)
        }

        if expected.hasHash, fm.fileExists(atPath: destination.path(percentEncoded: false)) {
            do {
                if try ModCompatibility.verify(fileAt: destination, sha1: expected.sha1, sha512: expected.sha512, size: expected.size) {
                    return destination
                }
            } catch {
                logger.error("Could not verify existing \(fileName): \(error.localizedDescription)")
            }
        }

        var request = URLRequest(url: url)
        request.setValue(ModHTTP.userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }

        let tempURL = try await ModHTTP.download(for: request)
        let partURL = directory.appendingPathComponent(".\(fileName).\(UUID().uuidString).part")
        do {
            try fm.moveItem(at: tempURL, to: partURL)
        } catch {
            ModHTTP.removeQuietly(tempURL)
            throw error
        }

        do {
            guard try ModCompatibility.verify(fileAt: partURL, sha1: expected.sha1, sha512: expected.sha512, size: expected.size) else {
                throw ModInstallError.hashMismatch(fileName)
            }
            if fm.fileExists(atPath: destination.path(percentEncoded: false)) {
                _ = try fm.replaceItemAt(destination, withItemAt: partURL)
            } else {
                try fm.moveItem(at: partURL, to: destination)
            }
        } catch {
            ModHTTP.removeQuietly(partURL)
            logger.error("Install of \(fileName) failed: \(error.localizedDescription)")
            throw error
        }
        return destination
    }
}
