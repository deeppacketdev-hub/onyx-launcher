import XCTest
@testable import OnyxCore
#if canImport(os)
import os
#endif

final class LockCompatTests: XCTestCase {
    private final class Counter: @unchecked Sendable { var value = 0 }

    // Not async, because Apple does not allow lock() and unlock() in async code
    private static func increment(_ counter: Counter, under lock: OSAllocatedUnfairLock<Void>, times: Int) {
        for _ in 0..<times {
            lock.lock()
            counter.value += 1
            lock.unlock()
        }
    }

    func testManualLockProtectsCounter() async {
        let lock = OSAllocatedUnfairLock()
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { Self.increment(counter, under: lock, times: 2_000) }
            }
        }
        XCTAssertEqual(counter.value, 16_000)
    }

    func testWithLockMutatesState() async {
        let lock = OSAllocatedUnfairLock(initialState: 0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<1_000 { lock.withLock { $0 += 1 } }
                }
            }
        }
        XCTAssertEqual(lock.withLock { $0 }, 8_000)
    }
}
