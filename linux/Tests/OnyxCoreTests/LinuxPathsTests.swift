import XCTest
@testable import OnyxCore

final class LinuxPathsTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/home/me", isDirectory: true)

    func testDefaultsUnderHome() {
        XCTAssertEqual(LinuxPaths.dataHome(environment: [:], home: home).path, "/home/me/.local/share")
        XCTAssertEqual(LinuxPaths.cacheHome(environment: [:], home: home).path, "/home/me/.cache")
        XCTAssertEqual(LinuxPaths.stateHome(environment: [:], home: home).path, "/home/me/.local/state")
        XCTAssertNil(LinuxPaths.runtimeDir(environment: [:]))
    }

    func testAbsoluteXDGVariablesWin() {
        let env = [
            "XDG_DATA_HOME": "/data", "XDG_CACHE_HOME": "/cache",
            "XDG_STATE_HOME": "/state", "XDG_RUNTIME_DIR": "/run/user/1000",
        ]
        XCTAssertEqual(LinuxPaths.dataHome(environment: env, home: home).path, "/data")
        XCTAssertEqual(LinuxPaths.cacheHome(environment: env, home: home).path, "/cache")
        XCTAssertEqual(LinuxPaths.stateHome(environment: env, home: home).path, "/state")
        XCTAssertEqual(LinuxPaths.runtimeDir(environment: env)?.path, "/run/user/1000")
    }

    func testRelativeOrEmptyXDGValuesAreIgnored() {
        let env = ["XDG_DATA_HOME": "relative/dir", "XDG_CACHE_HOME": "", "XDG_RUNTIME_DIR": "tmp"]
        XCTAssertEqual(LinuxPaths.dataHome(environment: env, home: home).path, "/home/me/.local/share")
        XCTAssertEqual(LinuxPaths.cacheHome(environment: env, home: home).path, "/home/me/.cache")
        XCTAssertNil(LinuxPaths.runtimeDir(environment: env))
    }

    func testAppDirectoriesUseDefaultAndOverriddenName() {
        XCTAssertEqual(
            LinuxPaths.appDataDirectory(environment: [:], home: home).path,
            "/home/me/.local/share/\(AppDataManager.defaultDirectoryName)"
        )
        XCTAssertEqual(
            LinuxPaths.appCacheDirectory(environment: ["ONYX_DIR_NAME": "onyx-dev"], home: home).path,
            "/home/me/.cache/onyx-dev"
        )
        XCTAssertEqual(
            LinuxPaths.appStateDirectory(environment: ["ONYX_DIR_NAME": ""], home: home).path,
            "/home/me/.local/state/\(AppDataManager.defaultDirectoryName)"
        )
    }

    func testHomeDirectoryIsAbsolute() {
        XCTAssertTrue(LinuxPaths.homeDirectory.path.hasPrefix("/"))
    }
}
