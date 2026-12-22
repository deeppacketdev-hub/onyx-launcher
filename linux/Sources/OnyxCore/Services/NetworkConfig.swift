import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Remembers which hosts are failing, so not every request has to wait for a dead server first.
final class HostHealthTracker: @unchecked Sendable {
    static let shared = HostHealthTracker()

    private let lock = NSLock()
    private var unhealthyHosts: [String: Date] = [:]
    /// Failures in a row. One stalled file out of thousands must not send all the others to the mirror
    private var consecutiveFailures: [String: Int] = [:]
    private let failureThreshold = 3
    private let failureCooldown: TimeInterval = 120

    private init() {}

    func isHealthy(_ host: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let failTime = unhealthyHosts[host.lowercased()] {
            if Date().timeIntervalSince(failTime) < failureCooldown {
                return false
            } else {
                unhealthyHosts.removeValue(forKey: host.lowercased())
                consecutiveFailures.removeValue(forKey: host.lowercased())
                return true
            }
        }
        return true
    }

    /// The host only counts as unhealthy after `failureThreshold` calls in a row. `markHealthy` resets the count.
    func markUnhealthy(_ host: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = host.lowercased()
        let failures = (consecutiveFailures[key] ?? 0) + 1
        consecutiveFailures[key] = failures
        if failures >= failureThreshold {
            unhealthyHosts[key] = Date()
        }
    }

    func markHealthy(_ host: String) {
        lock.lock()
        defer { lock.unlock() }
        unhealthyHosts.removeValue(forKey: host.lowercased())
        consecutiveFailures.removeValue(forKey: host.lowercased())
    }

    /// Whether to blame the host. A cancelled request says nothing about it. Neither does a 404, which a healthy
    /// server sends too.
    static func isHostFailure(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError, urlError.code == .cancelled { return false }
        return true
    }

    static func isHostFailure(httpStatus: Int) -> Bool {
        httpStatus >= 500 || httpStatus == 408 || httpStatus == 429 || httpStatus == 0
    }

    func prioritizeURLs(_ urls: [URL]) -> [URL] {
        urls.sorted { u1, u2 in
            let h1 = u1.host ?? ""
            let h2 = u2.host ?? ""
            let healthy1 = isHealthy(h1)
            let healthy2 = isHealthy(h2)
            if healthy1 == healthy2 { return false }
            return healthy1 && !healthy2
        }
    }
}

extension URLSession {
    static let onyxSession: URLSession = {
        let config = URLSessionConfiguration.default
        // On Linux this limits the whole transfer, and 30 seconds are too short for a big file on a slow connection
        #if os(Linux)
        config.timeoutIntervalForRequest = 600
        #else
        config.timeoutIntervalForRequest = 30
        #endif
        config.timeoutIntervalForResource = 1200 // A JDK is about 200 MB, give a slow connection 20 minutes
        return URLSession(configuration: config)
    }()
}

