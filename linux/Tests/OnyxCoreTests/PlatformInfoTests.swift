import XCTest
@testable import OnyxCore

final class PlatformInfoTests: XCTestCase {
    func testArchNormalisation() {
        XCTAssertEqual(PlatformInfo.normalizeArch("x86_64"), "x86_64")
        XCTAssertEqual(PlatformInfo.normalizeArch("amd64"), "x86_64")
        XCTAssertEqual(PlatformInfo.normalizeArch("aarch64"), "aarch64")
        XCTAssertEqual(PlatformInfo.normalizeArch("arm64"), "aarch64")
        XCTAssertEqual(PlatformInfo.normalizeArch("riscv64"), "riscv64")
    }

    func testAdoptiumArchAndNativesClassifier() {
        XCTAssertEqual(PlatformInfo.adoptiumArch(forArch: "x86_64"), "x64")
        XCTAssertEqual(PlatformInfo.adoptiumArch(forArch: "aarch64"), "aarch64")
        XCTAssertEqual(PlatformInfo.adoptiumArch(forArch: "arm64"), "aarch64")
        XCTAssertEqual(PlatformInfo.nativesClassifier(forArch: "x86_64"), "natives-linux")
        XCTAssertEqual(PlatformInfo.nativesClassifier(forArch: "aarch64"), "natives-linux-arm64")
    }

    func testRuntimeValuesAreConsistent() {
        XCTAssertEqual(PlatformInfo.osName, "linux")
        XCTAssertEqual(PlatformInfo.nativeLibraryExtension, "so")
        XCTAssertFalse(PlatformInfo.machine.isEmpty)
        XCTAssertEqual(PlatformInfo.arch, PlatformInfo.normalizeArch(PlatformInfo.machine))
        XCTAssertEqual(PlatformInfo.adoptiumArch, PlatformInfo.adoptiumArch(forArch: PlatformInfo.arch))
        XCTAssertFalse(PlatformInfo.prettyOSVersion.isEmpty)
    }

    func testParseOSRelease() {
        let text = """
        # comment
        NAME="Ubuntu"
        VERSION_ID='22.04'
        PRETTY_NAME="Ubuntu 22.04.5 LTS"
        ID=ubuntu

        BROKEN LINE
        """
        let fields = PlatformInfo.parseOSRelease(text)
        XCTAssertEqual(fields["NAME"], "Ubuntu")
        XCTAssertEqual(fields["VERSION_ID"], "22.04")
        XCTAssertEqual(fields["PRETTY_NAME"], "Ubuntu 22.04.5 LTS")
        XCTAssertEqual(fields["ID"], "ubuntu")
        XCTAssertNil(fields["BROKEN LINE"])
    }

    func testPrettyOSVersion() {
        XCTAssertEqual(
            PlatformInfo.prettyOSVersion(osRelease: "PRETTY_NAME=\"Fedora Linux 41\"\n", kernel: "6.11.4"),
            "Fedora Linux 41 (Linux 6.11.4)"
        )
        XCTAssertEqual(PlatformInfo.prettyOSVersion(osRelease: "NAME=Arch\n", kernel: ""), "Arch")
        XCTAssertEqual(PlatformInfo.prettyOSVersion(osRelease: nil, kernel: "6.1"), "Linux (Linux 6.1)")
    }

    func testIsAppImage() {
        XCTAssertTrue(PlatformInfo.isAppImage(environment: ["APPIMAGE": "/home/me/Onyx.AppImage"]))
        XCTAssertFalse(PlatformInfo.isAppImage(environment: ["APPIMAGE": ""]))
        XCTAssertFalse(PlatformInfo.isAppImage(environment: [:]))
    }

    func testIsFlatpak() {
        XCTAssertTrue(PlatformInfo.isFlatpak(fileExists: { $0 == "/.flatpak-info" }))
        XCTAssertFalse(PlatformInfo.isFlatpak(fileExists: { _ in false }))
        XCTAssertFalse(PlatformInfo.isFlatpak(fileExists: { $0 == "/etc/os-release" }))
    }
}
