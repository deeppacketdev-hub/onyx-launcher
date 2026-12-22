import Foundation
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "AppDataManager")

/// The folders everything is stored in, and the settings file.
@MainActor
@Observable
final class AppDataManager {
    /// Not the folder the released app uses, so your build cannot touch its data.
    nonisolated static let defaultDirectoryName = "com.onyx.launcher.open"
    /// `ONYX_DIR_NAME` gives a test its own data
    nonisolated static var directoryName: String {
        ProcessInfo.processInfo.environment["ONYX_DIR_NAME"] ?? defaultDirectoryName
    }

    let baseDirectory: URL
    let javaDirectory: URL
    let cacheDirectory: URL
    let instancesDirectory: URL
    let metaDirectory: URL
    let authlibInjectorDirectory: URL
    let configFile: URL
    let accountsFile: URL

    let assetsDirectory: URL
    let assetsIndexesDirectory: URL
    let assetsObjectsDirectory: URL
    let librariesDirectory: URL
    let versionsDirectory: URL

    /// Holds the sign-ins, see `ServiceKeys.accountsKeychainService`
    let keyring: LinuxKeyring

    var globalConfig = GlobalConfig()

    init() {
        let base = LinuxPaths.dataHome().appendingPathComponent(Self.directoryName)
        baseDirectory = base
        keyring = LinuxKeyring(directory: base)
        javaDirectory = base.appendingPathComponent("java")
        cacheDirectory = base.appendingPathComponent("cache")
        instancesDirectory = base.appendingPathComponent("instances")
        metaDirectory = base.appendingPathComponent("meta")
        authlibInjectorDirectory = base.appendingPathComponent("authlib-injector")
        configFile = base.appendingPathComponent("config.json")
        accountsFile = base.appendingPathComponent("accounts.json")

        assetsDirectory = base.appendingPathComponent("cache/assets")
        assetsIndexesDirectory = base.appendingPathComponent("cache/assets/indexes")
        assetsObjectsDirectory = base.appendingPathComponent("cache/assets/objects")
        librariesDirectory = base.appendingPathComponent("cache/libraries")
        versionsDirectory = base.appendingPathComponent("cache/versions")

        guard FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false)) else { return }
        do {
            globalConfig = try JSONDecoder().decode(GlobalConfig.self, from: Data(contentsOf: configFile))
        } catch {
            logger.error("Could not read the settings: \(error.localizedDescription)")
        }
    }

    func initializeDirectories() {
        let directories = [
            javaDirectory, instancesDirectory, metaDirectory, authlibInjectorDirectory,
            assetsIndexesDirectory, assetsObjectsDirectory, librariesDirectory, versionsDirectory
        ]
        for directory in directories {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                logger.error("Could not create \(directory.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    func saveConfig() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            try encoder.encode(globalConfig).write(to: configFile, options: .atomic)
        } catch {
            logger.error("Could not save the settings: \(error.localizedDescription)")
        }
    }

    /// "com.mojang:authlib:1.0" -> com/mojang/authlib/1.0/authlib-1.0.jar. A fourth part, like "natives-linux-arm64",
    /// goes into the file name.
    nonisolated func libraryPath(for mavenName: String) -> URL {
        let parts = mavenName.split(separator: ":")
        guard parts.count >= 3 else { return librariesDirectory }

        let group = parts[0].replacingOccurrences(of: ".", with: "/")
        let artifact = String(parts[1])
        let version = String(parts[2])

        var filename = "\(artifact)-\(version)"
        if parts.count >= 4 {
            filename += "-\(parts[3])"
        }
        filename += ".jar"

        return librariesDirectory
            .appendingPathComponent(group)
            .appendingPathComponent(artifact)
            .appendingPathComponent(version)
            .appendingPathComponent(filename)
    }
}
