import Foundation

/// Good enough for keys: on Linux `SystemRandomNumberGenerator` uses `getrandom(2)` and cannot fail.
public func secureRandomBytes(count: Int) -> [UInt8] {
    guard count > 0 else { return [] }
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
}
