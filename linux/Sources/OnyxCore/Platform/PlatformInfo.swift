import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// OS and CPU facts. The helpers at the end take their input as arguments, so the tests can run on any machine.
public enum PlatformInfo {
    /// What Mojang calls this OS in the rules of a version JSON.
    public static let osName = "linux"

    public static let nativeLibraryExtension = "so"

    public static let machine: String = unameField(\.machine)

    public static let kernelRelease: String = unameField(\.release)

    /// `x86_64` or `aarch64`. Any other CPU keeps its `uname -m` name.
    public static let arch: String = normalizeArch(machine)

    public static let adoptiumArch: String = adoptiumArch(forArch: arch)

    public static let isArm64: Bool = arch == "aarch64"

    public static let lwjglNativesClassifier: String = nativesClassifier(forArch: arch)

    /// For example `Ubuntu 22.04.5 LTS (Linux 6.8.0-45-generic)`.
    public static var prettyOSVersion: String {
        return prettyOSVersion(osRelease: readOSRelease(), kernel: kernelRelease)
    }

    private static let logger = Logger(subsystem: "com.onyx.launcher", category: "PlatformInfo")

    /// Minimal images have no os-release at all, so a missing file is not worth a log line.
    private static func readOSRelease() -> String? {
        for path in ["/etc/os-release", "/usr/lib/os-release"] where FileManager.default.fileExists(atPath: path) {
            do {
                return try String(contentsOfFile: path, encoding: .utf8)
            } catch {
                logger.debug("Cannot read \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        return nil
    }

    /// The AppImage runtime sets `APPIMAGE` to the path of the image file.
    public static var isAppImage: Bool {
        isAppImage(environment: ProcessInfo.processInfo.environment)
    }

    /// Flatpak creates `/.flatpak-info` in every sandbox and only there. Don't check `FLATPAK_ID`, it can leak into a
    /// shell outside of the sandbox.
    public static var isFlatpak: Bool {
        isFlatpak(fileExists: { FileManager.default.fileExists(atPath: $0) })
    }

    // MARK: Helpers

    public static func normalizeArch(_ machine: String) -> String {
        switch machine.lowercased() {
        case "x86_64", "amd64", "x64": return "x86_64"
        case "aarch64", "arm64", "armv8l", "armv8b": return "aarch64"
        default: return machine
        }
    }

    public static func adoptiumArch(forArch arch: String) -> String {
        normalizeArch(arch) == "aarch64" ? "aarch64" : "x64"
    }

    public static func nativesClassifier(forArch arch: String) -> String {
        normalizeArch(arch) == "aarch64" ? "natives-linux-arm64" : "natives-linux"
    }

    public static func isAppImage(environment: [String: String]) -> Bool {
        !(environment["APPIMAGE"] ?? "").isEmpty
    }

    public static func isFlatpak(fileExists: (String) -> Bool) -> Bool {
        fileExists("/.flatpak-info")
    }

    public static func parseOSRelease(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            var value = String(line[line.index(after: eq)...])
            if value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    public static func prettyOSVersion(osRelease: String?, kernel: String) -> String {
        let fields = osRelease.map(parseOSRelease) ?? [:]
        let name = fields["PRETTY_NAME"] ?? fields["NAME"] ?? "Linux"
        return kernel.isEmpty ? name : "\(name) (Linux \(kernel))"
    }

    private static func unameField<T>(_ field: KeyPath<utsname, T>) -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "unknown" }
        let value = info[keyPath: field]
        return withUnsafeBytes(of: value) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
