import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// Foundation on Linux has no `trashItem`. This follows the FreeDesktop trash specification 1.0, so file managers list
/// the item and can restore it. Everything goes to the home trash, never to a `.Trash-$uid` folder of another volume.
public enum TrashCompat {
    private static let logger = Logger(subsystem: "com.onyx.launcher", category: "TrashCompat")

    public enum TrashError: Error, LocalizedError {
        case cannotCreateInfo(String, errno: Int32)
        case noFreeName(String)

        public var errorDescription: String? {
            switch self {
            case .cannotCreateInfo(let path, let code):
                return "Could not create the trash record \(path): \(String(cString: strerror(code)))"
            case .noFreeName(let name):
                return "No free name for \(name) in the trash"
            }
        }
    }

    public static func homeTrash(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        LinuxPaths.dataHome(environment: environment).appendingPathComponent("Trash", isDirectory: true)
    }

    /// Returns the new location. The `.trashinfo` record comes first, creating it with O_EXCL reserves the name.
    /// If the move fails, the record is removed and the item stays where it was.
    @discardableResult
    public static func trashItem(at url: URL, trashRoot: URL? = nil, now: Date = Date()) throws -> URL {
        let root = trashRoot ?? homeTrash()
        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        let infoDir = root.appendingPathComponent("info", isDirectory: true)
        let fm = FileManager.default
        for dir in [filesDir, infoDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        let source = url.standardizedFileURL
        let record = infoContents(originalPath: source.path(percentEncoded: false), deletedAt: now)

        for attempt in 1...1000 {
            let name = trashName(for: source.lastPathComponent, attempt: attempt)
            let target = filesDir.appendingPathComponent(name)
            let infoURL = infoDir.appendingPathComponent(name + ".trashinfo")
            let infoPath = infoURL.path(percentEncoded: false)

            let fd = open(infoPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd < 0 {
                let code = errno
                if code == EEXIST { continue }
                throw TrashError.cannotCreateInfo(infoPath, errno: code)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: Data(record.utf8))
                try handle.close()
            } catch {
                discard(infoURL)
                throw error
            }

            // Something left over from an interrupted move can hold the name without a record
            if fm.fileExists(atPath: target.path(percentEncoded: false)) {
                discard(infoURL)
                continue
            }

            do {
                try move(source, to: target)
            } catch {
                discard(infoURL)
                throw error
            }
            return target
        }
        throw TrashError.noFreeName(source.lastPathComponent)
    }

    /// `a.zip`, then `a.2.zip`, `a.3.zip`. Dot files and names without an extension get the number at the end.
    static func trashName(for name: String, attempt: Int) -> String {
        guard attempt > 1 else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        if ext.isEmpty || stem.isEmpty {
            return "\(name).\(attempt)"
        }
        return "\(stem).\(attempt).\(ext)"
    }

    /// The specification wants the path URL-escaped and the time in local time.
    static func infoContents(originalPath: String, deletedAt date: Date) -> String {
        let escaped = originalPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? originalPath
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZoneCompat.forFormatters // `.current` traps on NixOS
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return "[Trash Info]\nPath=\(escaped)\nDeletionDate=\(formatter.string(from: date))\n"
    }

    /// rename(2) fails with EXDEV across file systems, so then the item is copied and the original removed.
    private static func move(_ source: URL, to target: URL) throws {
        let from = source.path(percentEncoded: false)
        let to = target.path(percentEncoded: false)
        if rename(from, to) == 0 { return }
        let code = errno
        guard code == EXDEV else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSFilePathErrorKey: from,
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
            ])
        }
        let fm = FileManager.default
        try fm.copyItem(at: source, to: target)
        do {
            try fm.removeItem(at: source)
        } catch {
            // Keep the original: a half-removed source is worse than a duplicate in the trash.
            discard(target)
            throw error
        }
    }

    private static func discard(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.error("[TrashCompat] Could not remove \(url.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }
}
