import Foundation
#if canImport(OSLog)
import OSLog
#endif
#if canImport(os)
import os
#endif
#if os(Linux)
import CLibSecret
#endif

/// Keeps secrets in the Secret Service (libsecret: GNOME Keyring, KWallet, KeePassXC). Once that turns out to be
/// unavailable, `EncryptedFileSecretStore` is used until the process ends. Secrets that are already in a Secret Service
/// do not move to the file when the service goes away.
///
/// Calls run on a thread of their own, because a locked keyring blocks until the user answers the unlock prompt.
///
/// `ONYX_KEYRING=file` skips the Secret Service (headless machines, tests).
public final class LinuxKeyring: Sendable {
    public static let defaultTimeout: Duration = .seconds(30)

    private static let logger = Logger(subsystem: "com.onyx.launcher", category: "LinuxKeyring")

    private let primary: (any SecretStore)?
    private let fallback: any SecretStore
    private let timeout: Duration
    private let fallbackActive: OSAllocatedUnfairLock<Bool>

    public convenience init(
        directory: URL = LinuxPaths.appDataDirectory(),
        timeout: Duration = LinuxKeyring.defaultTimeout,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        #if os(Linux)
        let primary: (any SecretStore)? = environment["ONYX_KEYRING"] == "file" ? nil : SecretServiceStore()
        #else
        let primary: (any SecretStore)? = nil
        #endif
        self.init(primary: primary, fallback: EncryptedFileSecretStore(directory: directory), timeout: timeout)
    }

    init(primary: (any SecretStore)?, fallback: any SecretStore, timeout: Duration = LinuxKeyring.defaultTimeout) {
        self.primary = primary
        self.fallback = fallback
        self.timeout = timeout
        self.fallbackActive = OSAllocatedUnfairLock(initialState: primary == nil)
        if primary == nil {
            Self.logger.warning("[LinuxKeyring] No Secret Service in use, secrets go to the encrypted file store")
        }
    }

    public var isUsingFallback: Bool {
        fallbackActive.withLock { $0 }
    }

    public func set(_ data: Data, service: String, account: String) async throws {
        try await perform { try $0.set(data, service: service, account: account) }
        // An earlier run without a keyring may have left a copy in the file store, where the key lies next to it
        await removeFileStoreCopy(service: service, account: account)
    }

    /// Only while the Secret Service is in use. Otherwise the file holds the only copy.
    private func removeFileStoreCopy(service: String, account: String) async {
        guard primary != nil, !isUsingFallback else { return }
        let store = fallback
        do {
            try await Self.runBlocking(timeout: nil) { try store.delete(service: service, account: account) }
        } catch {
            Self.logger.warning("[LinuxKeyring] Cannot remove the file-store copy of \(account, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    public func get(service: String, account: String) async throws -> Data? {
        let value = try await perform { try $0.get(service: service, account: account) }
        guard value == nil, !isUsingFallback else { return value }
        // A secret saved while the Secret Service was unavailable is still in the file store. Without this the account
        // would look logged out as soon as the service is back
        guard let stored = await readFileStore(service: service, account: account) else { return nil }
        // `set` also removes the copy in the file store
        do {
            try await set(stored, service: service, account: account)
        } catch {
            Self.logger.warning("[LinuxKeyring] Cannot move \(account, privacy: .public) into the Secret Service: \(error.localizedDescription, privacy: .public)")
        }
        return stored
    }

    /// Deleting a secret that does not exist is not an error. Also removes a copy in the file store, which would
    /// otherwise come back through `get`.
    public func delete(service: String, account: String) async throws {
        try await perform { try $0.delete(service: service, account: account) }
        guard primary != nil, !isUsingFallback else { return }
        let store = fallback
        do {
            try await Self.runBlocking(timeout: nil) { try store.delete(service: service, account: account) }
        } catch {
            Self.logger.warning("[LinuxKeyring] Cannot remove the file-store copy of \(account, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// An unreadable file counts as "not there", because the Secret Service itself works.
    private func readFileStore(service: String, account: String) async -> Data? {
        let store = fallback
        do {
            return try await Self.runBlocking(timeout: nil) { try store.get(service: service, account: account) }
        } catch {
            Self.logger.warning("[LinuxKeyring] Cannot read the file store: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Dispatch

    private func perform<T: Sendable>(_ operation: @escaping @Sendable (any SecretStore) throws -> T) async throws -> T {
        if let primary, !isUsingFallback {
            do {
                return try await Self.runBlocking(timeout: timeout) { try operation(primary) }
            } catch let unavailable as SecretStoreUnavailable {
                activateFallback(reason: unavailable.reason)
            }
        }
        let store = fallback
        return try await Self.runBlocking(timeout: nil) { try operation(store) }
    }

    private func activateFallback(reason: String) {
        let first = fallbackActive.withLock { active -> Bool in
            let wasActive = active
            active = true
            return !wasActive
        }
        if first {
            Self.logger.warning("[LinuxKeyring] Secret Service unavailable (\(reason)); using the encrypted file store")
        }
    }

    /// Gives `body` a thread of its own. After a timeout that thread runs on in the background until the call returns.
    static func runBlocking<T: Sendable>(
        timeout: Duration?,
        _ body: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let pending = PendingResult(continuation)
            let thread = Thread {
                pending.finish(with: Result { try body() })
            }
            thread.name = "com.onyx.launcher.keyring"
            thread.start()
            if let timeout {
                pending.setTimer(Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return  // cancelled: the operation finished first
                    }
                    pending.finish(with: .failure(KeyringError.timedOut))
                })
            }
        }
    }
}

/// Resumes the continuation exactly once, no matter if the worker thread or the timer comes first.
private final class PendingResult<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var timer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    func setTimer(_ task: Task<Void, Never>) {
        let finished = lock.withLock { () -> Bool in
            if continuation == nil { return true }
            timer = task
            return false
        }
        if finished { task.cancel() }
    }

    func finish(with result: Result<T, any Error>) {
        let (pending, timer) = lock.withLock { () -> (CheckedContinuation<T, any Error>?, Task<Void, Never>?) in
            let pair = (continuation, self.timer)
            continuation = nil
            self.timer = nil
            return pair
        }
        timer?.cancel()
        pending?.resume(with: result)
    }
}

#if os(Linux)
/// The values are base64, because libsecret only takes valid UTF-8 strings.
struct SecretServiceStore: SecretStore {
    func set(_ data: Data, service: String, account: String) throws {
        let value = data.base64EncodedString()
        var message: UnsafeMutablePointer<CChar>?
        let code = onyx_secret_store(service, account, "Onyx Launcher: \(account)", value, &message)
        try check(code, message, action: "store")
    }

    func get(service: String, account: String) throws -> Data? {
        var password: UnsafeMutablePointer<CChar>?
        var message: UnsafeMutablePointer<CChar>?
        let code = onyx_secret_lookup(service, account, &password, &message)
        try check(code, message, action: "lookup")
        guard let password else { return nil }
        defer { onyx_secret_free_password(password) }
        guard let data = Data(base64Encoded: String(cString: password)) else {
            throw KeyringError.backend("item \(service)/\(account) does not hold base64 data")
        }
        return data
    }

    func delete(service: String, account: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = onyx_secret_clear(service, account, &message)
        try check(code, message, action: "delete")
    }

    private func check(_ code: Int32, _ message: UnsafeMutablePointer<CChar>?, action: String) throws {
        guard code != ONYX_SECRET_OK else { return }
        var text = "unknown error"
        if let message {
            text = String(cString: message)
            onyx_secret_free_string(message)
        }
        if code == ONYX_SECRET_UNAVAILABLE {
            throw SecretStoreUnavailable(reason: text)
        }
        if code == ONYX_SECRET_TIMEOUT {
            throw KeyringError.timedOut
        }
        throw KeyringError.backend("\(action): \(text)")
    }
}
#endif
