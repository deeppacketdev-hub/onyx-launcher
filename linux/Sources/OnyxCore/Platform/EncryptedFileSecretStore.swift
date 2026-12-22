import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Where `LinuxKeyring` keeps secrets. All calls are synchronous and may block (D-Bus, disk).
protocol SecretStore: Sendable {
    func set(_ data: Data, service: String, account: String) throws
    func get(service: String, account: String) throws -> Data?
    func delete(service: String, account: String) throws
}

/// The store cannot work at all, for example because there is no Secret Service on the bus. `LinuxKeyring` then
/// switches to `EncryptedFileSecretStore`.
struct SecretStoreUnavailable: Error, Equatable {
    let reason: String
}

public enum KeyringError: Error, Equatable {
    /// The Secret Service did not answer in time (a locked keyring waiting for its unlock prompt).
    case timedOut
    /// The Secret Service refused the operation (locked, prompt dismissed, ...).
    case backend(String)
    /// `secrets.bin` / `secrets.key` cannot be read back. Never overwritten silently.
    case corruptStore(String)
    case io(String)
}

/// Lets logins survive a restart on systems without a keyring. All secrets are in one AES-256-GCM file, `secrets.bin`.
/// Its random key, `secrets.key`, lies next to it, so this only protects against a casual look.
final class EncryptedFileSecretStore: SecretStore, @unchecked Sendable {
    static let dataFileName = "secrets.bin"
    static let keyFileName = "secrets.key"

    /// File header, also bound into the GCM tag as associated data.
    private static let magic = Data("ONYXSEC1".utf8)
    private static let keyLength = 32

    private struct Entry: Codable {
        var service: String
        var account: String
        var value: Data
    }

    private let directory: URL
    // `set` and `delete` read the whole file, change it and write it back
    private let lock = NSLock()

    var dataURL: URL { directory.appendingPathComponent(Self.dataFileName) }
    var keyURL: URL { directory.appendingPathComponent(Self.keyFileName) }

    init(directory: URL) {
        self.directory = directory
    }

    func set(_ data: Data, service: String, account: String) throws {
        try lock.withLock {
            var entries = try loadEntries(createKey: true)
            entries.removeAll { $0.service == service && $0.account == account }
            entries.append(Entry(service: service, account: account, value: data))
            try save(entries)
        }
    }

    func get(service: String, account: String) throws -> Data? {
        try lock.withLock {
            try loadEntries(createKey: false)
                .first { $0.service == service && $0.account == account }?.value
        }
    }

    func delete(service: String, account: String) throws {
        try lock.withLock {
            var entries = try loadEntries(createKey: false)
            let before = entries.count
            entries.removeAll { $0.service == service && $0.account == account }
            if entries.count != before {
                try save(entries)
            }
        }
    }

    // MARK: - Storage

    private func loadEntries(createKey: Bool) throws -> [Entry] {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: dataURL.path) else { return [] }

        let blob: Data
        do {
            blob = try Data(contentsOf: dataURL)
        } catch {
            throw KeyringError.io("cannot read \(Self.dataFileName): \(error.localizedDescription)")
        }
        guard blob.count > Self.magic.count, blob.prefix(Self.magic.count) == Self.magic else {
            throw KeyringError.corruptStore("\(Self.dataFileName) has no valid header")
        }
        let key = try readKey(create: false)
        do {
            let box = try AES.GCM.SealedBox(combined: blob.dropFirst(Self.magic.count))
            let plain = try AES.GCM.open(box, using: key, authenticating: Self.magic)
            return try JSONDecoder().decode([Entry].self, from: plain)
        } catch {
            throw KeyringError.corruptStore(
                "\(Self.dataFileName) cannot be decrypted with \(Self.keyFileName); delete both files to reset the stored logins"
            )
        }
    }

    private func save(_ entries: [Entry]) throws {
        let key = try readKey(create: true)
        let plain: Data
        let sealed: Data
        do {
            plain = try JSONEncoder().encode(entries)
            guard let combined = try AES.GCM.seal(plain, using: key, authenticating: Self.magic).combined else {
                throw KeyringError.io("AES-GCM produced no combined representation")
            }
            sealed = combined
        } catch let error as KeyringError {
            throw error
        } catch {
            throw KeyringError.io("cannot encrypt secrets: \(error.localizedDescription)")
        }
        try writeAtomically(Self.magic + sealed, to: dataURL)
    }

    private func readKey(create: Bool) throws -> SymmetricKey {
        if FileManager.default.fileExists(atPath: keyURL.path) {
            let raw: Data
            do {
                raw = try Data(contentsOf: keyURL)
            } catch {
                throw KeyringError.io("cannot read \(Self.keyFileName): \(error.localizedDescription)")
            }
            guard raw.count == Self.keyLength else {
                throw KeyringError.corruptStore("\(Self.keyFileName) has \(raw.count) bytes, expected \(Self.keyLength)")
            }
            return SymmetricKey(data: raw)
        }
        guard create else {
            throw KeyringError.corruptStore("\(Self.keyFileName) is missing")
        }
        let raw = Data(secureRandomBytes(count: Self.keyLength))
        try writeAtomically(raw, to: keyURL)
        return SymmetricKey(data: raw)
    }

    /// The temp file has mode 0600 from the start, so nobody else can read it, not even briefly.
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: directory.path) {
            do {
                try fileManager.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw KeyringError.io("cannot create \(directory.path): \(error.localizedDescription)")
            }
        }

        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw KeyringError.io("cannot create \(temp.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        var failure: String?
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, base + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = String(cString: strerror(errno))
                    return
                }
                offset += written
            }
        }
        if failure == nil, fsync(fd) != 0 {
            failure = String(cString: strerror(errno))
        }
        close(fd)
        if failure == nil, rename(temp.path, url.path) != 0 {
            failure = String(cString: strerror(errno))
        }
        if let failure {
            unlink(temp.path)
            throw KeyringError.io("cannot write \(url.lastPathComponent): \(failure)")
        }
    }
}
