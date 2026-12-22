import Foundation
import ZIPFoundation
#if canImport(OSLog)
import OSLog
#endif

public enum ZipCompatError: Error, Equatable {
    /// The entry would land outside the destination (zip-slip), or its path is empty, absolute or has a NUL in it.
    case unsafeEntryPath(String)
    case checksumMismatch(String)
}

/// ZIP access without the `zip` and `unzip` tools, which not every Linux system has.
/// Everything here blocks, so call it from a detached task.
public enum ZipCompat {
    private static let logger = Logger(subsystem: "com.onyx.launcher", category: "ZipCompat")

    /// Overwrites files that are already there.
    public static func unzip(_ zip: URL, to directory: URL) throws {
        _ = try extract(from: zip, to: directory, flatten: false, matching: nil)
    }

    /// Paths in archive order. Those of directories end with `/`.
    public static func listEntries(in zip: URL) throws -> [String] {
        let archive = try Archive(url: zip, accessMode: .read)
        return archive.map { $0.type == .directory && !$0.path.hasSuffix("/") ? $0.path + "/" : $0.path }
    }

    /// Nil if the archive has no such file.
    public static func readEntry(_ name: String, in zip: URL) throws -> Data? {
        let archive = try Archive(url: zip, accessMode: .read)
        guard let entry = archive.first(where: { $0.path == name && $0.type == .file }) else { return nil }
        var data = Data()
        // The size comes from the archive header. In a broken or crafted jar it can be huge and crash the allocation
        data.reserveCapacity(min(Int(clamping: entry.uncompressedSize), 16 * 1024 * 1024))
        let checksum = try archive.extract(entry) { data.append($0) }
        guard checksum == entry.checksum else { throw ZipCompatError.checksumMismatch(name) }
        return data
    }

    /// Extracts the files whose full path matches one of the shell `patterns`, where `*` also matches `/`.
    /// `flatten` drops the folders. Returns the number of files written, no match is not an error.
    @discardableResult
    public static func extractEntries(
        from zip: URL,
        matching patterns: [String],
        to directory: URL,
        flatten: Bool
    ) throws -> Int {
        try extract(from: zip, to: directory, flatten: flatten, matching: patterns)
    }

    /// The archive has the contents of `directory` without a top folder. An existing file is replaced.
    /// Symlinks are stored as links and not followed, because ZIPFoundation reads entries with `lstat`.
    public static func zipDirectory(_ directory: URL, to zip: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: zip.path) {
            try fm.removeItem(at: zip)
        }
        try fm.zipItem(at: directory, to: zip, shouldKeepParent: false, compressionMethod: .deflate)
    }

    // MARK: Helpers

    private static func extract(
        from zip: URL,
        to directory: URL,
        flatten: Bool,
        matching patterns: [String]?
    ) throws -> Int {
        let fm = FileManager.default
        let archive = try Archive(url: zip, accessMode: .read)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var written = 0
        for entry in archive {
            let path = entry.path
            if let patterns, !patterns.contains(where: { fnmatch($0, path, 0) == 0 }) { continue }

            switch entry.type {
            case .directory:
                if flatten { continue }
                try fm.createDirectory(
                    at: try destination(for: path, in: directory),
                    withIntermediateDirectories: true
                )
            case .symlink:
                // A link can lead later entries outside the destination, and nothing the launcher reads needs one
                logger.warning("Skipping symlink entry \(path, privacy: .public) in \(zip.lastPathComponent, privacy: .public)")
            case .file:
                let relative = flatten ? (path as NSString).lastPathComponent : path
                let target = try destination(for: relative, in: directory)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
                let checksum = try archive.extract(entry, to: target)
                guard checksum == entry.checksum else {
                    try fm.removeItem(at: target)
                    throw ZipCompatError.checksumMismatch(path)
                }
                written += 1
            }
        }
        return written
    }

    /// Throws for a path that could leave `root`.
    static func destination(for entryPath: String, in root: URL) throws -> URL {
        let components = entryPath.split(separator: "/", omittingEmptySubsequences: true)
        guard !entryPath.hasPrefix("/"),
              !entryPath.contains("\0"),
              !components.isEmpty,
              !components.contains("..")
        else { throw ZipCompatError.unsafeEntryPath(entryPath) }

        let base = root.standardizedFileURL
        let target = base.appendingPathComponent(components.joined(separator: "/")).standardizedFileURL
        guard target.path.hasPrefix(base.path.hasSuffix("/") ? base.path : base.path + "/") else {
            throw ZipCompatError.unsafeEntryPath(entryPath)
        }
        return target
    }
}
