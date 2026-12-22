import Foundation

/// The CPU and kernel that the rules and natives of a version JSON are checked against. `InstanceBuilder` takes it as
/// an argument, so both architectures can be tested on any host.
struct LibraryTarget: Sendable, Equatable {
    /// `x86_64` or `aarch64`
    let arch: String

    /// The official launcher matches `os.version` rules against the JVM property of that name. On Linux that is the
    /// kernel release (`uname -r`), not `operatingSystemVersionString`.
    let osVersion: String

    init(arch: String, osVersion: String) {
        self.arch = PlatformInfo.normalizeArch(arch)
        self.osVersion = osVersion
    }

    var isArm64: Bool { arch == "aarch64" }

    static let host = LibraryTarget(arch: PlatformInfo.arch, osVersion: PlatformInfo.kernelRelease)

    static let x86_64 = LibraryTarget(arch: "x86_64", osVersion: "6.8.0-45-generic")
    static let aarch64 = LibraryTarget(arch: "aarch64", osVersion: "6.8.0-45-generic")
}
