import Foundation

#if !canImport(os)

// `os.OSAllocatedUnfairLock` exists only on Apple systems, this stands in for it
public final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    fileprivate let mutex = NSLock()
    private var state: State

    public init(initialState: State) {
        state = initialState
    }

    public func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        mutex.lock()
        defer { mutex.unlock() }
        return try body(&state)
    }

    public func withLockIfAvailable<R>(_ body: (inout State) throws -> R) rethrows -> R? {
        guard mutex.try() else { return nil }
        defer { mutex.unlock() }
        return try body(&state)
    }
}

extension OSAllocatedUnfairLock where State == Void {
    public convenience init() {
        self.init(initialState: ())
    }

    // Like on Apple, manual locking needs a Void state
    public func lock() { mutex.lock() }
    public func unlock() { mutex.unlock() }
}

#endif
