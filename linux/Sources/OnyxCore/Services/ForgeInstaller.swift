import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let forgeLogger = Logger(subsystem: "com.onyx.launcher", category: "ForgeInstaller")

@MainActor
@Observable
final class ForgeInstaller {
    var isInstalling = false
    var status = ""
    var progress: Double = 0.0

    private let appData: AppDataManager

    init(appData: AppDataManager) {
        self.appData = appData
    }

    /// Forge for Minecraft 1.12.2 and older is unpacked here, everything newer runs the official installer.
    func installForge(mcVersion: String, forgeVersion: String, javaPath: String, isNeoForge: Bool) async throws {
        isInstalling = true
        defer { isInstalling = false }

        status = "Downloading \(isNeoForge ? "NeoForge" : "Forge") Installer..."
        
        let versionString: String
        if isNeoForge {
            versionString = forgeVersion
        } else if forgeVersion.hasPrefix("\(mcVersion)-") {
            versionString = forgeVersion
        } else {
            versionString = "\(mcVersion)-\(forgeVersion)"
        }
        
        let installerPath = appData.cacheDirectory.appendingPathComponent("\(isNeoForge ? "neoforge" : "forge")-installer-\(versionString).jar")

        var shouldDownload = true
        if FileManager.default.fileExists(atPath: installerPath.path(percentEncoded: false)) {
            if isValidJarFile(at: installerPath) {
                shouldDownload = false
            } else {
                forgeLogger.warning("Cached installer at \(installerPath.lastPathComponent) is invalid or corrupt. Re-downloading...")
                // If this fails, moving the new download into place throws anyway
                try? FileManager.default.removeItem(at: installerPath)
            }
        }

        if shouldDownload {
            if isNeoForge {
                let urlString = "https://maven.neoforged.net/releases/net/neoforged/neoforge/\(forgeVersion)/neoforge-\(forgeVersion)-installer.jar"
                guard let url = URL(string: urlString) else { throw URLError(.badURL) }
                try await downloadInstaller(from: url, to: installerPath)
            } else {
                // Some old builds repeat the Minecraft version at the end, like 1.7.10-10.13.4.1614-1.7.10
                let standardURL = "https://maven.minecraftforge.net/net/minecraftforge/forge/\(versionString)/forge-\(versionString)-installer.jar"
                let suffixedVersionString = "\(versionString)-\(mcVersion)"
                let suffixedURL = "https://maven.minecraftforge.net/net/minecraftforge/forge/\(suffixedVersionString)/forge-\(suffixedVersionString)-installer.jar"
                
                var downloaded = false
                
                if let url = URL(string: standardURL) {
                    do {
                        try await downloadInstaller(from: url, to: installerPath)
                        downloaded = true
                    } catch {
                        forgeLogger.info("Standard URL failed: \(error.localizedDescription), trying suffixed URL...")
                    }
                }
                
                if !downloaded {
                    guard let url = URL(string: suffixedURL) else { throw URLError(.badURL) }
                    try await downloadInstaller(from: url, to: installerPath)
                }
            }
        }

        if !isNeoForge && isLegacyForge(mcVersion: mcVersion) {
            status = "Extracting Legacy Forge..."
            try await installLegacyForge(mcVersion: mcVersion, installerPath: installerPath)
            status = "Forge installed successfully!"
            // If this fails, the next install just reuses the file
            try? FileManager.default.removeItem(at: installerPath)
            return
        }

        // The installer refuses to run without a launcher_profiles.json in the target folder
        let profilesPath = appData.cacheDirectory.appendingPathComponent("launcher_profiles.json")
        if !FileManager.default.fileExists(atPath: profilesPath.path(percentEncoded: false)) {
            let mockProfiles = "{ \"profiles\": {} }"
            do {
                try mockProfiles.write(to: profilesPath, atomically: true, encoding: .utf8)
            } catch {
                forgeLogger.error("Failed to write launcher_profiles.json: \(error)")
            }
        }

        status = "Running \(isNeoForge ? "NeoForge" : "Forge") Installer..."

        let process = Process()
        process.executableURL = URL(filePath: javaPath)
        process.arguments = [
            "-jar", installerPath.path(percentEncoded: false),
            "--installClient", appData.cacheDirectory.path(percentEncoded: false)
        ]
        
        // The installer must not read our stdin or load the libraries of our AppImage
        process.environment = sanitizedEnvironment()
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                // End of file. Left in place, the handler keeps firing and spins a thread.
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8) else { return }
            forgeLogger.debug("stdout: \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
            Task { @MainActor [weak self] in
                if line.contains("Downloading") {
                    self?.status = "Downloading libraries..."
                } else if line.contains("Extracting") {
                    self?.status = "Extracting files..."
                } else if line.contains("Processor") {
                    self?.status = "Running processors..."
                }
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let line = String(data: data, encoding: .utf8) else { return }
            forgeLogger.debug("stderr: \(line.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { proc in
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else if proc.terminationStatus == 15 || Task.isCancelled {
                        // 15 is SIGTERM, sent by terminate() below
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: NSError(
                            domain: "ForgeInstaller",
                            code: Int(proc.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "\(isNeoForge ? "NeoForge" : "Forge") installation failed with exit code \(proc.terminationStatus)"]
                        ))
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            process.terminate()
        }

        status = "\(isNeoForge ? "NeoForge" : "Forge") installed successfully!"
        
        let versionsDir = appData.cacheDirectory.appendingPathComponent("versions")
        if let contents = try? FileManager.default.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let names = contents.map { $0.lastPathComponent }
            forgeLogger.info("Versions directory contents after install: \(names)")
        }
        
        try? FileManager.default.removeItem(at: installerPath)
    }

    private func isLegacyForge(mcVersion: String) -> Bool {
        let parts = mcVersion.split(separator: ".").compactMap { Int($0.prefix(while: { $0.isNumber })) }
        guard parts.count >= 2 else { return false }
        return parts[0] == 1 && parts[1] <= 12
    }

    /// Old installers, like the one for 1.7.10, keep the version JSON in install_profile.json under `versionInfo`.
    /// Newer ones, like 1.12.2-14.23.5.2859, have `spec`, `json` and `path` there and a separate version.json.
    private func installLegacyForge(mcVersion: String, installerPath: URL) async throws {
        let data = try await Self.extractEntry("install_profile.json", fromJar: installerPath)

        let profile: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "install_profile.json is not a JSON object"])
            }
            profile = parsed
        } catch {
            forgeLogger.error("Failed to parse install_profile.json: \(error.localizedDescription)")
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to parse install_profile.json"])
        }

        if let jsonPath = profile["json"] as? String {
            try await installModernLegacyForge(profile: profile, jsonPath: jsonPath, installerPath: installerPath)
        } else if let versionInfo = profile["versionInfo"] as? [String: Any],
                  let installInfo = profile["install"] as? [String: Any] {
            try await installClassicLegacyForge(versionInfo: versionInfo, installInfo: installInfo, installerPath: installerPath)
        } else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to parse install_profile.json: unrecognized format (no 'json' or 'versionInfo' keys)"])
        }
    }

    /// The newer format, for example `json: "/version.json"` and
    /// `path: "net.minecraftforge:forge:1.12.2-14.23.5.2859"`.
    private func installModernLegacyForge(profile: [String: Any], jsonPath: String, installerPath: URL) async throws {
        let cleanJsonPath = jsonPath.hasPrefix("/") ? String(jsonPath.dropFirst()) : jsonPath
        forgeLogger.info("Modern legacy Forge format detected, extracting \(cleanJsonPath) from installer JAR")

        let versionJsonData = try await Self.extractEntry(cleanJsonPath, fromJar: installerPath)

        let parsedVersionJson: Any
        do {
            parsedVersionJson = try JSONSerialization.jsonObject(with: versionJsonData)
        } catch {
            forgeLogger.error("Failed to parse \(cleanJsonPath) from Forge installer: \(error.localizedDescription)")
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to extract or parse \(cleanJsonPath) from Forge installer"])
        }
        guard let versionJson = parsedVersionJson as? [String: Any],
              let id = versionJson["id"] as? String else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to extract or parse \(cleanJsonPath) from Forge installer"])
        }

        forgeLogger.info("Forge version ID: \(id)")

        let versionsDir = appData.cacheDirectory.appendingPathComponent("versions")
        let targetVersionDir = versionsDir.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: targetVersionDir, withIntermediateDirectories: true)

        let targetJsonPath = targetVersionDir.appendingPathComponent("\(id).json")
        let prettyData = try JSONSerialization.data(withJSONObject: versionJson, options: .prettyPrinted)
        try prettyData.write(to: targetJsonPath, options: .atomic)

        guard let mavenPath = profile["path"] as? String else {
            forgeLogger.warning("No 'path' in install_profile.json, skipping universal JAR extraction")
            return
        }

        let parts = mavenPath.components(separatedBy: ":")
        guard parts.count >= 3 else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Maven path in install_profile.json: \(mavenPath)"])
        }
        let group = parts[0].replacingOccurrences(of: ".", with: "/")
        let artifact = parts[1]
        let version = parts[2]

        // For example maven/net/minecraftforge/forge/1.12.2-14.23.5.2859/forge-1.12.2-14.23.5.2859.jar.
        // Some installers name it forge-1.12.2-14.23.5.2859-universal.jar. That one is not looked for.
        let mavenInsidePath = "maven/\(group)/\(artifact)/\(version)/\(artifact)-\(version).jar"
        let relativeJarPath = "\(group)/\(artifact)/\(version)/\(artifact)-\(version).jar"
        let targetJarPath = appData.librariesDirectory.appendingPathComponent(relativeJarPath)

        if !FileManager.default.fileExists(atPath: targetJarPath.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: targetJarPath.deletingLastPathComponent(), withIntermediateDirectories: true)

            do {
                let jarData = try await Self.extractEntry(mavenInsidePath, fromJar: installerPath)
                if jarData.count > 100, isZipData(jarData) {
                    try jarData.write(to: targetJarPath, options: .atomic)
                    forgeLogger.info("Extracted Forge universal JAR to \(relativeJarPath)")
                } else {
                    forgeLogger.warning("Forge universal JAR extraction yielded \(jarData.count) bytes that are not a jar, skipping")
                }
            } catch {
                forgeLogger.warning("Forge universal JAR not extracted (\(error.localizedDescription)) - file may not exist inside installer")
            }
        }
    }

    /// The old format: `versionInfo` is the version JSON itself, `install` names the jar and its Maven path.
    private func installClassicLegacyForge(versionInfo: [String: Any], installInfo: [String: Any], installerPath: URL) async throws {
        guard let id = versionInfo["id"] as? String else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing ID in versionInfo"])
        }

        forgeLogger.info("Classic legacy Forge format, id: \(id)")
        
        let versionsDir = appData.cacheDirectory.appendingPathComponent("versions")
        let targetVersionDir = versionsDir.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: targetVersionDir, withIntermediateDirectories: true)
        
        let targetJsonPath = targetVersionDir.appendingPathComponent("\(id).json")
        let versionData = try JSONSerialization.data(withJSONObject: versionInfo, options: .prettyPrinted)
        try versionData.write(to: targetJsonPath, options: .atomic)
        
        guard let filePath = installInfo["filePath"] as? String,
              let mavenPath = installInfo["path"] as? String else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing filePath or path in installInfo"])
        }
        
        let parts = mavenPath.components(separatedBy: ":")
        guard parts.count >= 3 else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Maven path in installInfo"])
        }
        let group = parts[0].replacingOccurrences(of: ".", with: "/")
        let artifact = parts[1]
        let version = parts[2]
        
        let relativeJarPath = "\(group)/\(artifact)/\(version)/\(artifact)-\(version).jar"
        let targetJarPath = appData.librariesDirectory.appendingPathComponent(relativeJarPath)
        try FileManager.default.createDirectory(at: targetJarPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        
        let jarData = try await Self.extractEntry(filePath, fromJar: installerPath)
        guard isZipData(jarData) else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "\(filePath) in the Forge installer is not a jar"])
        }
        try jarData.write(to: targetJarPath, options: .atomic)

        forgeLogger.info("Extracted classic Forge JAR to \(relativeJarPath)")
    }

    private func isZipData(_ data: Data) -> Bool {
        DownloadManager.hasZipMagic(data)
    }

    /// Throws for a missing entry and for an empty one.
    nonisolated private static func extractEntry(_ entry: String, fromJar jar: URL) async throws -> Data {
        #if os(Linux)
        return try await Task.detached(priority: .userInitiated) {
            guard let data = try ZipCompat.readEntry(entry, in: jar) else {
                throw NSError(domain: "ForgeInstaller", code: 11, userInfo: [NSLocalizedDescriptionKey: "unzip failed to extract \(entry) (no such entry)"])
            }
            guard !data.isEmpty else {
                throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "\(entry) is empty in the Forge installer"])
            }
            return data
        }.value
        #else
        // Into a file, because a large entry would fill the buffer of a pipe and deadlock
        let fm = FileManager.default
        let outputURL = fm.temporaryDirectory.appendingPathComponent("onyx-forge-\(UUID().uuidString)")
        guard fm.createFile(atPath: outputURL.path(percentEncoded: false), contents: nil) else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not create a temporary file to extract \(entry)"])
        }
        defer {
            do {
                try fm.removeItem(at: outputURL)
            } catch {
                forgeLogger.error("Failed to remove temporary file \(outputURL.lastPathComponent): \(error.localizedDescription)")
            }
        }

        let output = try FileHandle(forWritingTo: outputURL)
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/unzip")
        process.arguments = ["-p", jar.path(percentEncoded: false), entry]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { proc in
                    if proc.terminationStatus == 0 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: NSError(
                            domain: "ForgeInstaller",
                            code: Int(proc.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "unzip failed to extract \(entry) (exit code \(proc.terminationStatus))"]
                        ))
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            do { try output.close() } catch { forgeLogger.error("Failed to close temporary file: \(error.localizedDescription)") }
            throw error
        }
        try output.close()

        let data = try Data(contentsOf: outputURL)
        guard !data.isEmpty else {
            throw NSError(domain: "ForgeInstaller", code: -1, userInfo: [NSLocalizedDescriptionKey: "\(entry) is empty in the Forge installer"])
        }
        return data
        #endif
    }

    /// The server can answer with an error page. Saved as a jar, it would fail only later with "exit code 1",
    /// which doesn't tell anyone that the version is missing.
    private func downloadInstaller(from url: URL, to installerPath: URL) async throws {
        let (tempURL, response) = try await URLSession.onyxSession.download(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, isValidJarFile(at: tempURL) else {
            do {
                try FileManager.default.removeItem(at: tempURL)
            } catch {
                forgeLogger.debug("Temp installer already gone: \(error.localizedDescription)")
            }
            forgeLogger.error("Installer not available at \(url.absoluteString, privacy: .public) (HTTP \(status))")
            throw URLError(status == 404 ? .fileDoesNotExist : .badServerResponse)
        }
        try FileManager.default.moveItem(at: tempURL, to: installerPath)
    }

    private func isValidJarFile(at url: URL) -> Bool {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? fileHandle.close() }
        
        guard let data = try? fileHandle.read(upToCount: 4) else { return false }
        guard data.count == 4 else { return false }
        
        // ZIP magic, "PK\x03\x04"
        return data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04
    }
}
