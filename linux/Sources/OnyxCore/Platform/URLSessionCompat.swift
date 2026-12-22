import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `data(for:)` keeps the whole body in memory, which is too much for a JDK of about 200 MB. This writes it to a file.
///
/// Newer versions of swift-corelibs-foundation have an async `download` of their own. The methods at the end of this
/// file are `@_disfavoredOverload`, so they are only called where Foundation has none.
enum URLSessionCompat {
    /// The file is in the temporary directory, and the caller has to move or delete it.
    static func download(session: URLSession, request: URLRequest) async throws -> (URL, URLResponse) {
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(URL, URLResponse), Error>) in
                let task = session.downloadTask(with: request) { location, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let location, let response else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    // Foundation deletes `location` as soon as this handler returns.
                    let kept = FileManager.default.temporaryDirectory
                        .appendingPathComponent("onyx-download-\(UUID().uuidString)")
                    do {
                        try FileManager.default.moveItem(at: location, to: kept)
                        continuation.resume(returning: (kept, response))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
                box.set(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// `onCancel` can run before the task exists, so this remembers the cancellation until then.
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        func set(_ task: URLSessionTask) {
            lock.lock()
            self.task = task
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }
}

extension URLSession {
    @_disfavoredOverload
    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        try await URLSessionCompat.download(session: self, request: request)
    }

    @_disfavoredOverload
    func download(from url: URL) async throws -> (URL, URLResponse) {
        try await URLSessionCompat.download(session: self, request: URLRequest(url: url))
    }
}
