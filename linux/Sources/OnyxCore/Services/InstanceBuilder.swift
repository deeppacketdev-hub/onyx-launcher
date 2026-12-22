import Foundation
#if canImport(OSLog)
import OSLog
#endif

private let builderLogger = Logger(subsystem: "com.onyx.launcher", category: "InstanceBuilder")

/// Turns a version's JSON into the download list, the classpath and the native libraries.
final class InstanceBuilder {
    private let appData: AppDataManager
    /// The system the library rules and natives are picked for. Only tests pass another one than the host.
    private let target: LibraryTarget

    init(appData: AppDataManager, target: LibraryTarget = .host) {
        self.appData = appData
        self.target = target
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

    /// On Apple Silicon, 1.14-1.18.2 get the arm64 LWJGL set (`AppleSiliconLWJGL`) unless the instance is set to Rosetta.
    /// Linux on arm64 has `LWJGLArm64Override` for this.
    static func launchDetail(_ detail: VersionDetail, forceRosetta: Bool, cpuArchitecture: String) -> VersionDetail {
        guard cpuArchitecture == "arm64", !forceRosetta else { return detail }
        return AppleSiliconLWJGL.apply(to: detail)
    }

    /// Whether the version has aarch64 natives, its own or from `LWJGLArm64Override`. Linux has nothing like Rosetta, so
    /// without them the version can't run on aarch64.
    func hasArm64Natives(for detail: VersionDetail) -> Bool {
        for library in detail.libraries {
            guard Self.shouldInclude(library, target: .aarch64) else { continue }
            if Self.linuxNativesArch(ofName: library.name) == "aarch64" { return true }
            if library.natives?["linux-arm64"] != nil { return true }
        }
        return false
    }

    func buildClasspath(for detail: VersionDetail) -> String {
        var paths: [String] = []

        for library in detail.libraries {
            guard shouldIncludeLibrary(library) else { continue }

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

        for library in detail.libraries {
            guard shouldIncludeLibrary(library) else { continue }

            // Older versions: the natives are a classifier of the library
            if let classifierKey = nativeClassifier(for: library),
               let classifiers = library.downloads?.classifiers,
               let nativeArtifact = classifiers[classifierKey] {
                nativeArtifacts.append(nativeArtifact)
            }

            // Newer versions: the natives are a library of their own, with the platform in its name
            if let artifact = library.downloads?.artifact,
               Self.linuxNativesArch(ofName: library.name) != nil {
                nativeArtifacts.append(artifact)
            }
        }

        return nativeArtifacts
    }

    // MARK: - Natives

    /// Reads the architecture from a Maven name like `org.lwjgl:lwjgl:3.3.3:natives-linux-arm64`. `other` means arm32,
    /// riscv64 and so on, nil means the library is not a Linux natives jar.
    static func linuxNativesArch(ofName name: String) -> String? {
        let parts = name.split(separator: ":")
        guard parts.count >= 4 else { return nil }
        let classifier = String(parts[3])
        if classifier == "natives-linux" { return "x86_64" }
        if classifier == "natives-linux-arm64" || classifier == "natives-linux-aarch64" { return "aarch64" }
        if classifier.hasPrefix("natives-linux-") { return "other" }
        return nil
    }

    /// Mojang's `linux` entry is always x86_64, so aarch64 only takes an explicit `linux-arm64` one.
    /// In old manifests `${arch}` stands for 32 or 64 bit.
    private func nativeClassifier(for library: Library) -> String? {
        guard let natives = library.natives else { return nil }
        let key = target.isArm64 ? natives["linux-arm64"] : natives["linux"]
        return key?.replacingOccurrences(of: "${arch}", with: "64")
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

            if let classifierKey = nativeClassifier(for: library),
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

    /// Applies the library's rules: OS name, architecture and OS version. The version is there for Classic, Alpha and
    /// Beta, whose LWJGL depends on the version of macOS.
    private func shouldIncludeLibrary(_ library: Library) -> Bool {
        Self.shouldInclude(library, target: target)
    }

    static func shouldInclude(_ library: Library, target: LibraryTarget) -> Bool {
        // Mojang's rules for the LWJGL natives have no os.arch, so they match on every architecture.
        // With the wrong natives the game crashes with an UnsatisfiedLinkError.
        if let nativesArch = linuxNativesArch(ofName: library.name), nativesArch != target.arch {
            return false
        }

        guard let rules = library.rules, !rules.isEmpty else {
            return true
        }

        var allowed = false

        for rule in rules {
            let ruleMatches: Bool

            if let os = rule.os {
                let nameMatches = os.name == nil || os.name == PlatformInfo.osName
                let archMatches: Bool
                if let requiredArch = os.arch {
                    // Mojang writes "x86" (32 bit), "x86_64", "aarch64" or "arm64"
                    archMatches = PlatformInfo.normalizeArch(requiredArch) == target.arch
                } else {
                    archMatches = true
                }
                let versionMatches: Bool
                if let versionPattern = os.version, !versionPattern.isEmpty {
                    versionMatches = target.osVersion.range(of: versionPattern, options: .regularExpression) != nil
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
