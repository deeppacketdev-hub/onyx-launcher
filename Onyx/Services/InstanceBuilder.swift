import Foundation
import OSLog

private let builderLogger = Logger(subsystem: "com.onyx.launcher", category: "InstanceBuilder")

/// Turns a version's JSON into the download list, the classpath and the native libraries.
final class InstanceBuilder {
    /// For the `os.version` regexes in library rules, e.g. "14.4.1".
    static let currentMacOSVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }()
    private let appData: AppDataManager

    init(appData: AppDataManager) {
        self.appData = appData
    }

    func buildDownloadList(for versionDetail: VersionDetail) -> [DownloadItem] {
        var items: [DownloadItem] = []

        let clientJar = appData.versionsDirectory
            .appendingPathComponent(versionDetail.id)
            .appendingPathComponent("\(versionDetail.id).jar")

        if let downloads = versionDetail.downloads {
            if let clientURL = URL(string: downloads.client.url) {
                items.append(DownloadItem(
                    url: clientURL,
                    destination: clientJar,
                    expectedSHA1: downloads.client.sha1,
                    expectedSize: downloads.client.size,
                    label: "\(versionDetail.id).jar",
                    verifyExistingSHA1: true
                ))
            } else {
                builderLogger.error("Skipping client jar for \(versionDetail.id): invalid URL \(downloads.client.url)")
            }
        }

        let libraryItems = buildLibraryList(from: versionDetail.libraries)
        items.append(contentsOf: libraryItems)

        if let assetIndex = versionDetail.assetIndex {
            let assetIndexFile = appData.assetsIndexesDirectory
                .appendingPathComponent("\(assetIndex.id).json")

            if let assetIndexURL = URL(string: assetIndex.url) {
                items.append(DownloadItem(
                    url: assetIndexURL,
                    destination: assetIndexFile,
                    expectedSHA1: assetIndex.sha1,
                    expectedSize: assetIndex.size,
                    label: "Asset Index \(assetIndex.id)",
                    verifyExistingSHA1: true
                ))
            } else {
                builderLogger.error("Skipping asset index \(assetIndex.id): invalid URL \(assetIndex.url)")
            }
        }

        return items
    }

    /// Reads the asset index from disk, so that file has to be downloaded first.
    func buildAssetDownloadList(assetIndexId: String) throws -> [DownloadItem] {
        let indexFile = appData.assetsIndexesDirectory
            .appendingPathComponent("\(assetIndexId).json")

        guard FileManager.default.fileExists(atPath: indexFile.path(percentEncoded: false)) else {
            throw NSError(
                domain: "InstanceBuilder",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Asset index '\(assetIndexId).json' was not downloaded."]
            )
        }

        let assetIndex = try AssetIndexCache.shared.load(indexFile)

        return assetIndex.objects.compactMap { (name, asset) -> DownloadItem? in
            let objectPath = appData.assetsObjectsDirectory
                .appendingPathComponent(asset.hashPrefix)
                .appendingPathComponent(asset.hash)

            guard let url = URL(string: "https://resources.download.minecraft.net/\(asset.hashPrefix)/\(asset.hash)") else {
                builderLogger.error("Skipping asset \(name): invalid hash \(asset.hash)")
                return nil
            }

            return DownloadItem(
                url: url,
                destination: objectPath,
                expectedSHA1: asset.hash,
                expectedSize: asset.size,
                label: name
            )
        }
    }

    func requiredJavaVersion(for detail: VersionDetail) -> Int {
        detail.javaVersion?.majorVersion ?? 8
    }

    /// The version as this instance launches it. On Apple Silicon, 1.14-1.18.2 get the arm64 LWJGL set
    /// (`AppleSiliconLWJGL`) unless the instance is set to Rosetta. Call this before downloading: the download list,
    /// the classpath, the natives and the Java architecture all have to match the swapped libraries.
    /// An instance with its own Java keeps the original libraries, because that Java may be x86_64.
    func launchDetail(_ detail: VersionDetail, for instance: Instance) -> VersionDetail {
        let ownJava = !(instance.javaPath ?? "").isEmpty
        return Self.launchDetail(detail, forceRosetta: instance.forceRosetta || ownJava,
                                 cpuArchitecture: LaunchController.currentCPUArchitecture)
    }

    static func launchDetail(_ detail: VersionDetail, forceRosetta: Bool, cpuArchitecture: String) -> VersionDetail {
        guard cpuArchitecture == "arm64", !forceRosetta else { return detail }
        return AppleSiliconLWJGL.apply(to: detail)
    }

    /// Minecraft 1.19+ ships arm64 natives for macOS, and 1.14-1.18.2 get them from `launchDetail`. Older versions
    /// and instances set to Rosetta have x86_64 natives only, so on Apple Silicon their JVM has to run under Rosetta 2.
    func hasArm64Natives(for detail: VersionDetail) -> Bool {
        for library in detail.libraries {
            guard shouldIncludeLibrary(library) else { continue }
            if library.name.contains("natives-macos-arm64") ||
               library.name.contains("osx-arm64") ||
               library.name.contains("osx-aarch_64") {
                return true
            }
            if let classifiers = library.downloads?.classifiers {
                for key in classifiers.keys {
                    if key.contains("arm64") || key.contains("aarch_64") {
                        return true
                    }
                }
            }
        }
        return false
    }

    func buildClasspath(for detail: VersionDetail) -> String {
        var paths: [String] = []
        let isAppleSiliconNative = (LaunchController.currentCPUArchitecture == "arm64" && hasArm64Natives(for: detail))

        for library in detail.libraries {
            guard shouldIncludeLibrary(library) else { continue }

            // Mojang lists the x86_64 and the arm64 natives jar for every Mac. Only the arm64 one may stay here
            if isAppleSiliconNative && (library.name.contains("natives-macos") || library.name.contains("natives-osx")) {
                if !library.name.contains("arm64") && !library.name.contains("aarch_64") {
                    continue
                }
            }

            if let artifact = library.downloads?.artifact {
                let path = appData.librariesDirectory
                    .appendingPathComponent(artifact.path)
                    .path(percentEncoded: false)
                paths.append(path)
            } else if library.url != nil || library.downloads == nil {
                // Mod loader libraries often have just a Maven name and no download info
                let path = appData.libraryPath(for: library.name)
                    .path(percentEncoded: false)
                paths.append(path)
            }
        }

        let clientJar = appData.versionsDirectory
            .appendingPathComponent(detail.id)
            .appendingPathComponent("\(detail.id).jar")
            .path(percentEncoded: false)
        paths.append(clientJar)

        return paths.joined(separator: ":")
    }

    /// The jars to extract native libraries from.
    func nativeLibraries(for detail: VersionDetail) -> [LibraryArtifact] {
        var nativeArtifacts: [LibraryArtifact] = []
        let isAppleSiliconNative = (LaunchController.currentCPUArchitecture == "arm64" && hasArm64Natives(for: detail))

        for library in detail.libraries {
            guard shouldIncludeLibrary(library) else { continue }

            // Older versions: the natives are a classifier of the library
            if let natives = library.natives,
               let classifierKey = natives["osx"] ?? natives["macos"],
               let classifiers = library.downloads?.classifiers,
               let nativeArtifact = classifiers[classifierKey] {
                nativeArtifacts.append(nativeArtifact)
            }

            // Newer versions: the natives are a library of their own, with the platform in its name
            if let artifact = library.downloads?.artifact,
               library.name.contains("natives-macos") || library.name.contains("natives-osx") {
                if isAppleSiliconNative && !library.name.contains("arm64") && !library.name.contains("aarch_64") {
                    continue
                }
                nativeArtifacts.append(artifact)
            }
        }

        return nativeArtifacts
    }

    // MARK: - Private

    private func buildLibraryList(from libraries: [Library]) -> [DownloadItem] {
        var items: [DownloadItem] = []

        for library in libraries {
            guard shouldIncludeLibrary(library) else { continue }

            if let artifact = library.downloads?.artifact, let url = URL(string: artifact.url) {
                let dest = appData.librariesDirectory.appendingPathComponent(artifact.path)
                items.append(DownloadItem(
                    url: url,
                    destination: dest,
                    expectedSHA1: artifact.sha1,
                    expectedSize: artifact.size,
                    label: library.name
                ))
            }

            if let natives = library.natives,
               let classifierKey = natives["osx"] ?? natives["macos"],
               let classifiers = library.downloads?.classifiers,
               let nativeArtifact = classifiers[classifierKey],
               let url = URL(string: nativeArtifact.url) {
                let dest = appData.librariesDirectory.appendingPathComponent(nativeArtifact.path)
                items.append(DownloadItem(
                    url: url,
                    destination: dest,
                    expectedSHA1: nativeArtifact.sha1,
                    expectedSize: nativeArtifact.size,
                    label: "\(library.name) (native)"
                ))
            }
        }

        return items
    }

    /// Applies the library's rules: OS name, architecture and OS version.
    ///
    /// Classic, Alpha and Beta pick their LWJGL by macOS version. c0.30_01c, for example, has an LWJGL 2.9.1-nightly
    /// only for `{"os": {"name": "osx", "version": "^10\\.5\\.\\d$"}}` (Leopard). Without the version check the wrong
    /// LWJGL ends up on the classpath and the game dies with a ClassNotFoundException.
    private func shouldIncludeLibrary(_ library: Library) -> Bool {
        // Mojang's rules for the arm64 LWJGL natives have no os.arch, so they match on Intel too.
        // There the game would load arm64 dylibs and crash with an UnsatisfiedLinkError.
        let isIntel = (LaunchController.currentCPUArchitecture == "x86_64")
        if isIntel {
            if library.name.contains("natives-macos-arm64") ||
               library.name.contains("osx-arm64") ||
               library.name.contains("osx-aarch_64") {
                return false
            }
        }

        guard let rules = library.rules, !rules.isEmpty else {
            return true
        }

        var allowed = false

        for rule in rules {
            let ruleMatches: Bool

            if let os = rule.os {
                let nameMatches = os.name == nil || os.name == "osx" || os.name == "macos"
                let archMatches: Bool
                if let requiredArch = os.arch {
                    // Mojang writes "aarch64", uname on a Mac says "arm64"
                    let normalizedRequired = (requiredArch == "aarch64") ? "arm64" : requiredArch
                    archMatches = (normalizedRequired == LaunchController.currentCPUArchitecture)
                } else {
                    archMatches = true
                }
                let versionMatches: Bool
                if let versionPattern = os.version, !versionPattern.isEmpty {
                    let macVersion = Self.currentMacOSVersion
                    versionMatches = macVersion.range(of: versionPattern, options: .regularExpression) != nil
                } else {
                    versionMatches = true
                }
                ruleMatches = nameMatches && archMatches && versionMatches
            } else {
                ruleMatches = true
            }

            if ruleMatches {
                allowed = (rule.action == "allow")
            }
        }

        return allowed
    }

    // MARK: - Legacy assets

    /// Versions up to 1.7.2 read assets by name from `assets/virtual/{id}/` or `{gameDir}/resources/`, not by hash
    /// from `assets/objects/{hash-prefix}/{hash}`. This fills those folders with symlinks to the hashed files.
    func reconstructLegacyAssets(assetIndexId: String, gameDir: URL) throws {
        let indexFile = appData.assetsIndexesDirectory
            .appendingPathComponent("\(assetIndexId).json")

        guard FileManager.default.fileExists(atPath: indexFile.path(percentEncoded: false)) else {
            return
        }

        let assetIndex = try AssetIndexCache.shared.load(indexFile)

        let fm = FileManager.default

        // Versions before 1.6 need assets/virtual/{id}/ as well, though their index only asks for resources/.
        // `--assetsDir ${game_assets}` points there, and VanillaTweakInjector reads the window icons from it.
        let needsVirtualDir = assetIndex.virtual == true ||
                              assetIndex.mapToResources == true ||
                              assetIndexId == "pre-1.6" ||
                              assetIndexId == "legacy"

        if needsVirtualDir {
            let virtualDir = appData.assetsDirectory
                .appendingPathComponent("virtual")
                .appendingPathComponent(assetIndexId)

            for (name, asset) in assetIndex.objects {
                let source = appData.assetsObjectsDirectory
                    .appendingPathComponent(asset.hashPrefix)
                    .appendingPathComponent(asset.hash)
                let target = virtualDir.appendingPathComponent(name)

                guard fm.fileExists(atPath: source.path(percentEncoded: false)) else { continue }

                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: target.path(percentEncoded: false)) {
                    try fm.createSymbolicLink(at: target, withDestinationURL: source)
                }
            }
        }

        if assetIndex.mapToResources == true {
            let resourcesDir = gameDir.appendingPathComponent("resources")

            for (name, asset) in assetIndex.objects {
                let source = appData.assetsObjectsDirectory
                    .appendingPathComponent(asset.hashPrefix)
                    .appendingPathComponent(asset.hash)
                let target = resourcesDir.appendingPathComponent(name)

                guard fm.fileExists(atPath: source.path(percentEncoded: false)) else { continue }

                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !fm.fileExists(atPath: target.path(percentEncoded: false)) {
                    try fm.createSymbolicLink(at: target, withDestinationURL: source)
                }
            }
        }
    }

    /// Copies the window icons, which are stored by hash, to `assets/icons/` under their real names. Before 1.6
    /// launchwrapper's VanillaTweakInjector reads `icons/icon_16x16.png` and `icon_32x32.png` from the assets folder.
    func ensureLegacyIconFiles(assetIndexId: String) {
        let fm = FileManager.default
        let indexFile = appData.assetsIndexesDirectory
            .appendingPathComponent("\(assetIndexId).json")

        guard fm.fileExists(atPath: indexFile.path(percentEncoded: false)) else { return }
        let assetIndex: AssetIndex
        do {
            assetIndex = try AssetIndexCache.shared.load(indexFile)
        } catch {
            builderLogger.error("Could not read asset index \(assetIndexId): \(error.localizedDescription)")
            return
        }

        let iconsDir = appData.assetsDirectory.appendingPathComponent("icons")
        try? fm.createDirectory(at: iconsDir, withIntermediateDirectories: true)

        let iconNames = ["icons/icon_16x16.png", "icons/icon_32x32.png", "icons/minecraft.icns"]
        for iconName in iconNames {
            guard let asset = assetIndex.objects[iconName] else { continue }

            let source = appData.assetsObjectsDirectory
                .appendingPathComponent(asset.hashPrefix)
                .appendingPathComponent(asset.hash)
            let target = iconsDir.appendingPathComponent(URL(filePath: iconName).lastPathComponent)

            guard fm.fileExists(atPath: source.path(percentEncoded: false)) else { continue }

            if !fm.fileExists(atPath: target.path(percentEncoded: false)) {
                try? fm.copyItem(at: source, to: target)
            }
        }
    }
}

/// Keeps the last decoded asset index. One launch needs the same file three times (download list, legacy layout,
/// icons), and it can have over 4,000 entries.
final class AssetIndexCache: @unchecked Sendable {
    static let shared = AssetIndexCache()
    private let lock = NSLock()
    private var entry: (key: String, index: AssetIndex)?

    func load(_ file: URL) throws -> AssetIndex {
        let path = file.path(percentEncoded: false)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(path)|\(size)|\(modified)"

        lock.lock()
        if let entry, entry.key == key {
            lock.unlock()
            return entry.index
        }
        lock.unlock()

        let index = try JSONDecoder().decode(AssetIndex.self, from: Data(contentsOf: file))
        lock.lock()
        entry = (key, index)
        lock.unlock()
        return index
    }
}
