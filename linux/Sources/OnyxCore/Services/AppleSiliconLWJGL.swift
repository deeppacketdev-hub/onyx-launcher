import Foundation

/// Runs Minecraft 1.14-1.18.2 without Rosetta 2 on Apple Silicon.
///
/// These versions ship LWJGL 3.1 or 3.2, which has only x86_64 natives for macOS, so the whole JVM would have to be
/// x86_64 too. Their LWJGL is swapped for 3.3.1, which has arm64 natives and is what Mojang itself moved to in 1.19.
/// Prism Launcher does the same. `java-objc-bridge` 1.0.0 is x86_64 only as well and becomes 1.1, which is universal.
/// 1.13.x stays on Rosetta, see `narratorFailureIsFatal`.
///
/// The files are the ones in Mojang's 1.19 version JSON. They are downloaded from Maven Central, where SHA-1 and size
/// are the same.
enum AppleSiliconLWJGL {
    static let lwjglVersion = "3.3.1"

    private static let maven = "https://repo1.maven.org/maven2/"

    struct Module: Sendable {
        let jar: LibraryArtifact
        let arm64Natives: LibraryArtifact
    }

    /// By artifact id. These are all the modules Minecraft 1.13-1.18.2 uses.
    static let modules: [String: Module] = [
        "lwjgl": module("lwjgl", jar: ("ae58664f88e18a9bb2c77b063833ca7aaec484cb", 724243),
                        natives: ("71d0d5e469c9c95351eb949064497e3391616ac9", 42693)),
        "lwjgl-jemalloc": module("lwjgl-jemalloc", jar: ("a817bcf213db49f710603677457567c37d53e103", 36601),
                                 natives: ("e577b87d8ad2ade361aaea2fcf226c660b15dee8", 103475)),
        "lwjgl-openal": module("lwjgl-openal", jar: ("2623a6b8ae1dfcd880738656a9f0243d2e6840bd", 88237),
                               natives: ("23d55e7490b57495320f6c9e1936d78fd72c4ef8", 346125)),
        "lwjgl-opengl": module("lwjgl-opengl", jar: ("831a5533a21a5f4f81bbc51bb13e9899319b5411", 921563),
                               natives: ("eafe34b871d966292e8db0f1f3d6b8b110d4e91d", 41665)),
        "lwjgl-glfw": module("lwjgl-glfw", jar: ("cbac1b8d30cb4795149c1ef540f912671a8616d0", 128801),
                             natives: ("cac0d3f712a3da7641fa174735a5f315de7ffe0a", 129077)),
        "lwjgl-stb": module("lwjgl-stb", jar: ("b119297cf8ed01f247abe8685857f8e7fcf5980f", 112380),
                            natives: ("fcf073ed911752abdca5f0b00a53cfdf17ff8e8b", 178408)),
        "lwjgl-tinyfd": module("lwjgl-tinyfd", jar: ("0ff1914111ef2e3e0110ef2dabc8d8cdaad82347", 6767),
                               natives: ("972ecc17bad3571e81162153077b4d47b7b9eaa9", 41380)),
    ]

    /// The `libjcocoa.dylib` inside this jar is universal (x86_64 and arm64).
    static let objcBridge = LibraryArtifact(
        path: "ca/weblite/java-objc-bridge/1.1/java-objc-bridge-1.1.jar",
        sha1: "1227f9e0666314f9de41477e3ec277e542ed7f7b",
        size: 1330045,
        url: maven + "ca/weblite/java-objc-bridge/1.1/java-objc-bridge-1.1.jar"
    )

    private static func module(_ artifactId: String, jar: (String, Int), natives: (String, Int)) -> Module {
        let base = "org/lwjgl/\(artifactId)/\(lwjglVersion)/\(artifactId)-\(lwjglVersion)"
        return Module(
            jar: LibraryArtifact(path: base + ".jar", sha1: jar.0, size: jar.1, url: maven + base + ".jar"),
            arm64Natives: LibraryArtifact(path: base + "-natives-macos-arm64.jar", sha1: natives.0, size: natives.1,
                                          url: maven + base + "-natives-macos-arm64.jar")
        )
    }

    /// True for an LWJGL 3 older than 3.3 without arm64 macOS natives, except on 1.13 (`narratorFailureIsFatal`).
    /// If one module has no replacement the version stays as it is, because modules of different LWJGL versions do not
    /// work together.
    static func needsOverride(_ detail: VersionDetail) -> Bool {
        guard !hasArm64MacNatives(detail.libraries), !narratorFailureIsFatal(detail) else { return false }
        let lwjgl = detail.libraries.compactMap { MavenCoordinate($0.name) }.filter { $0.group == "org.lwjgl" }
        guard !lwjgl.isEmpty else { return false }
        return lwjgl.allSatisfy { coordinate in
            coordinate.version.hasPrefix("3.") && isOlderThan33(coordinate.version) && modules[coordinate.artifact] != nil
        }
    }

    /// Swaps LWJGL and java-objc-bridge. Returns `detail` unchanged if `needsOverride` is false.
    static func apply(to detail: VersionDetail) -> VersionDetail {
        guard needsOverride(detail) else { return detail }
        var libraries: [Library] = []
        var insertedLWJGL = false
        var usedModules: [String] = []
        var seen = Set<String>()
        for library in detail.libraries {
            guard let coordinate = MavenCoordinate(library.name), coordinate.group == "org.lwjgl" else { continue }
            if seen.insert(coordinate.artifact).inserted { usedModules.append(coordinate.artifact) }
        }
        let osx = [Rule(action: "allow", os: OSRule(name: "osx", arch: nil, version: nil), features: nil)]
        for library in detail.libraries {
            let coordinate = MavenCoordinate(library.name)
            if coordinate?.group == "org.lwjgl" {
                // The new set goes where the first LWJGL entry was, to keep the classpath order
                guard !insertedLWJGL else { continue }
                insertedLWJGL = true
                for artifact in usedModules {
                    guard let module = modules[artifact] else { continue }
                    libraries.append(Library(name: "org.lwjgl:\(artifact):\(lwjglVersion)",
                                             downloads: LibraryDownloads(artifact: module.jar, classifiers: nil),
                                             rules: nil, natives: nil, url: nil))
                    libraries.append(Library(name: "org.lwjgl:\(artifact):\(lwjglVersion):natives-macos-arm64",
                                             downloads: LibraryDownloads(artifact: module.arm64Natives, classifiers: nil),
                                             rules: osx, natives: nil, url: nil))
                }
            } else if coordinate?.group == "ca.weblite", coordinate?.artifact == "java-objc-bridge" {
                guard !libraries.contains(where: { $0.name == "ca.weblite:java-objc-bridge:1.1" }) else { continue }
                libraries.append(Library(name: "ca.weblite:java-objc-bridge:1.1",
                                         downloads: LibraryDownloads(artifact: objcBridge, classifiers: nil),
                                         rules: osx, natives: nil, url: nil))
            } else {
                libraries.append(library)
            }
        }
        var result = detail.replacingLibraries(libraries)
        result.appleSiliconLWJGLOverride = true
        return result
    }

    /// Since 1.19 Mojang lists them as `...:natives-macos-arm64`. An arm64 classifier counts too.
    static func hasArm64MacNatives(_ libraries: [Library]) -> Bool {
        libraries.contains { library in
            library.name.contains("natives-macos-arm64") || library.name.contains("osx-arm64")
                || library.name.contains("osx-aarch_64")
                || (library.downloads?.classifiers?.keys.contains { $0.contains("arm64") || $0.contains("aarch_64") } ?? false)
        }
    }

    /// The universal objc bridge is built for Java 11, so on Java 8 the narrator can't load it. text2speech before 1.11
    /// (Minecraft 1.13.x) does not catch that error and the game crashes at start. From 1.14 on the game logs
    /// "Error while loading the narrator" and goes on.
    /// Tested on an M1 with 1.13, 1.14.4, 1.15.2 and 1.16.5 on arm64 Zulu 8, and with 1.18.2.
    static func narratorFailureIsFatal(_ detail: VersionDetail) -> Bool {
        guard (detail.javaVersion?.majorVersion ?? 8) <= 8 else { return false }
        return detail.libraries.contains { library in
            guard let coordinate = MavenCoordinate(library.name), coordinate.group == "com.mojang",
                  coordinate.artifact == "text2speech" else { return false }
            let parts = coordinate.version.split(separator: ".").map { Int($0) ?? 0 }
            return (parts.first ?? 0) < 1 || (parts.first == 1 && (parts.count > 1 ? parts[1] : 0) < 11)
        }
    }

    private static func isOlderThan33(_ version: String) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        let major = parts.first ?? 0
        let minor = parts.count > 1 ? parts[1] : 0
        return major < 3 || (major == 3 && minor < 3)
    }
}

/// `group:artifact:version[:classifier]`
struct MavenCoordinate: Equatable {
    let group: String
    let artifact: String
    let version: String
    let classifier: String?

    init?(_ name: String) {
        let parts = name.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3 else { return nil }
        group = parts[0]
        artifact = parts[1]
        version = parts[2]
        classifier = parts.count > 3 ? parts[3] : nil
    }
}
