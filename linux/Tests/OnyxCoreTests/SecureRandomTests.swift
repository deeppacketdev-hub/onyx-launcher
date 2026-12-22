import XCTest
@testable import OnyxCore

final class SecureRandomTests: XCTestCase {
    func testLength() {
        XCTAssertEqual(secureRandomBytes(count: 0), [])
        XCTAssertEqual(secureRandomBytes(count: -3), [])
        XCTAssertEqual(secureRandomBytes(count: 32).count, 32)
    }

    func testValuesDifferAndAreNotConstant() {
        let a = secureRandomBytes(count: 32)
        let b = secureRandomBytes(count: 32)
        XCTAssertNotEqual(a, b)
        XCTAssertGreaterThan(Set(secureRandomBytes(count: 256)).count, 32)
    }
}
