import Foundation
#if canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let horizonLogger = Logger(subsystem: "com.onyx.launcher", category: "HorizonService")

/// Installs, prepares and starts Horizon (Minecraft rewritten in Rust). Microsoft accounts only.
@MainActor
@Observable
final class HorizonService {
    // MARK: State

    private(set) var activity: HorizonActivity = .idle
    private(set) var lastError: HorizonError?
    private(set) var latestRelease: HorizonRelease?
    private(set) var log: [HorizonLogLine] = []
    /// The Minecraft version the installed release plays, from its research-lock.json, e.g. "26.3".
    private(set) var minecraftVersion: String?
    private(set) var isPrepared = false
    /// True for the whole action, also before it sets `activity`, e.g. while it looks up the release.
    private(set) var isWorking = false
    /// Not shared with instance launches, so `cancel()` stops only Horizon's files.
    let gameFilesDownloader = DownloadManager()

    var installedVersion: String? { appData?.globalConfig.horizonVersion }
    var previousVersion: String? { appData?.globalConfig.horizonPreviousVersion }
    var isInstalled: Bool { installedVersion != nil }
    var isRunning: Bool { activity == .running }
    var isBusy: Bool { isWorking || (activity != .idle && activity != .running) }
    var updateAvailable: Bool {
        guard let latest = latestRelease?.tag, let installed = installedVersion else { return false }
        return latest != installed
    }
    var canRollBack: Bool { previousVersion != nil && !isBusy && !isRunning }
    /// `HORIZON_HOME`: saves, options and logs.
    var gameDirectory: URL? { paths?.game }
    /// For bringing the game's window to the front.
    var gameProcessIdentifier: Int32? { gameProcess?.processIdentifier }

    /// True when Horizon can start `version` right now: turned on, installed, prepared and idle.
    func canPlay(version: String?) -> Bool {
        guard let version, appData?.globalConfig.enableHorizon == true, Self.isAvailable else { return false }
        refreshInstalledState()
        return isInstalled && isPrepared && !isBusy && !isRunning && minecraftVersion == version
    }
    /// `<base directory>/horizon`, for Onyx's own files about Horizon.
    var rootDirectory: URL? { paths?.root }
    /// The installed release's game binary. It also carries the mod API level, see `HorizonModChecks.apiLevel`.
    var clientExecutable: URL? {
        guard let paths, let tag = installedVersion else { return nil }
        return paths.release(tag).appendingPathComponent("horizon-client")
    }

    /// Set it to true while Horizon can't be downloaded, for example when its GitHub page is unavailable.
    /// `isAvailable` is then false everywhere.
    static let isTemporarilyHidden = false

    static var isAvailable: Bool { isSupported && !isTemporarilyHidden }

    /// Onyx only installs the Apple Silicon build on the Mac and the x86_64 build on Linux.
    static var isSupported: Bool {
        #if os(Linux) && arch(x86_64)
        return true
        #elseif os(Linux)
        return false
        #elseif arch(arm64)
        return true
        #else
        return false
        #endif
    }

    // MARK: Dependencies

    var appData: AppDataManager?
    var manifestService: ManifestService?
    var javaManager: JavaManager?
    var accountManager: AccountManager?
    var launchController: LaunchController?
    @ObservationIgnored var hooks: (any LaunchHooks)?

    private var paths: HorizonPaths? { appData.map { HorizonPaths(baseDirectory: $0.baseDirectory) } }

    @ObservationIgnored private var currentTask: Task<Void, Never>?
    @ObservationIgnored private var toolProcess: Process?
    @ObservationIgnored private var gameProcess: Process?
    @ObservationIgnored private var lastUpdateCheck: Date?
    /// Masked in the log: the running game's access token.
    @ObservationIgnored private var secretsToRedact: [String] = []
    /// What the dynamic loader printed when a program of the release could not start (exit 127).
    @ObservationIgnored private var loaderError: HorizonError?
    @ObservationIgnored private var gameOutput: Task<Void, Never>?

    private static let maxLogLines = 2000
    private static let resourcesManifestName = "horizon-resources.json"
    /// Horizon refuses a session file older than 120 s, so one it hasn't read by now is useless and gets removed.
    private static let sessionFileLifetime: Duration = .seconds(130)

    // MARK: Actions

    /// Asks GitHub at most once an hour, unless `force`.
    func checkForUpdates(force: Bool = false) async {
        refreshInstalledState()
        if !isRunning, let paths {
            removeSessionFiles(in: paths.sessions)
        }
        guard Self.isSupported else {
            lastError = .unsupportedMac
            return
        }
        guard let paths, !isBusy else { return }
        if !force, let lastUpdateCheck, Date().timeIntervalSince(lastUpdateCheck) < 3600 { return }

        let showsActivity = activity == .idle
        if showsActivity { activity = .checkingForUpdates }
        defer { if showsActivity && activity == .checkingForUpdates { activity = .idle } }
        do {
            latestRelease = try await HorizonReleaseInstaller(paths: paths).latestRelease()
            lastUpdateCheck = Date()
        } catch let error as HorizonError {
            // Not worth an error when a release is already installed, the log is enough
            if isInstalled {
                horizonLogger.error("Horizon update check failed: \(error.localizationKey, privacy: .public) \(error.detail ?? "", privacy: .public)")
                appendLog("Could not check for Horizon updates: \(error.detail ?? error.localizationKey)", isError: true)
            } else {
                record(error)
            }
        } catch {
            horizonLogger.error("Horizon update check failed: \(error.localizedDescription)")
            appendLog("Could not check for Horizon updates: \(error.localizedDescription)", isError: true)
        }
    }

    /// Installs or updates to the newest release, then prepares it if needed.
    func installLatest() async {
        await perform { [self] in
            guard let paths else { return }
            let installer = HorizonReleaseInstaller(paths: paths)
            let release: HorizonRelease
            if let latestRelease {
                release = latestRelease
            } else {
                release = try await installer.latestRelease()
                latestRelease = release
            }

            // Reinstalling the same release would only throw its prepared resources away
            if release.tag == installedVersion, try installer.installedTags().contains(release.tag) {
                refreshInstalledState()
                if !isPrepared { try await runPreparation() }
                return
            }

            appendLog("Installing Horizon \(release.tag) (\(release.archiveName))")
            activity = .downloadingRelease(fraction: 0)
            _ = try await installer.install(release) { fraction in
                Task { @MainActor [weak self] in
                    guard let self, case .downloadingRelease = self.activity else { return }
                    self.activity = .downloadingRelease(fraction: fraction)
                }
            }
            try Task.checkCancellation()
            appendLog("Horizon \(release.tag) installed")

            let replaced = installedVersion
            if let replaced, replaced != release.tag {
                setVersions(current: release.tag, previous: replaced)
            } else {
                setVersions(current: release.tag, previous: previousVersion)
            }
            await pruneReleases(installer)
            refreshInstalledState()

            if !isPrepared, let replaced, replaced != release.tag {
                await reusePreparedResources(from: replaced, to: release.tag)
                refreshInstalledState()
            }
            if !isPrepared {
                try await runPreparation()
            }
        }
    }

    /// Swaps the current and the previous release, so a second call undoes it.
    func rollBack() async {
        await perform { [self] in
            guard let paths, let previous = previousVersion, let current = installedVersion else { return }
            let installed: [String]
            do {
                installed = try HorizonReleaseInstaller(paths: paths).installedTags()
            } catch let error as HorizonError {
                throw error
            } catch {
                throw HorizonError.fileSystem(error.localizedDescription)
            }
            guard installed.contains(previous) else {
                setVersions(current: current, previous: nil)
                throw HorizonError.notInstalled
            }
            appendLog("Switching from Horizon \(current) back to \(previous)")
            setVersions(current: previous, previous: current)
            refreshInstalledState()
            if !isPrepared {
                try await runPreparation()
            }
        }
    }

    /// Downloads the Minecraft files the release needs and runs `horizon-prepare`.
    func prepare() async {
        await perform { [self] in
            try await runPreparation()
        }
    }

    /// Microsoft accounts only. With `server` (`host:port`) the game joins it right after the start.
    func play(account: Account, server: String? = nil) async {
        guard !isRunning else {
            record(.alreadyRunning)
            return
        }
        // One game at a time. `LaunchController.otherGameRunning` is the same check from the other side.
        if let launchController, launchController.isGameRunning || launchController.isLaunching {
            record(.otherGameRunning)
            return
        }
        await perform { [self] in
            try await launch(account: account, server: server)
        }
    }

    func stop() {
        guard let gameProcess, gameProcess.isRunning else { return }
        appendLog("Stopping Horizon")
        gameProcess.terminate()
    }

    /// Cancels a download or preparation. A running game is ended with `stop()`.
    func cancel() {
        guard isBusy else { return }
        appendLog("Cancelling")
        currentTask?.cancel()
        if activity == .downloadingGameFiles {
            gameFilesDownloader.cancel()
        }
        if let toolProcess, toolProcess.isRunning {
            toolProcess.terminate()
        }
    }

    /// Keeps the game folder with the worlds unless `deleteWorlds`.
    func uninstall(deleteWorlds: Bool) async {
        guard !isBusy, !isRunning, let paths else { return }
        lastError = nil
        isWorking = true
        defer { isWorking = false }
        let failures = await Task.detached(priority: .userInitiated) {
            Self.removeInstall(paths: paths, deleteWorlds: deleteWorlds)
        }.value
        if let failure = failures.last {
            record(.fileSystem(failure))
        }
        setVersions(current: nil, previous: nil)
        refreshInstalledState()
        appendLog(deleteWorlds ? "Horizon and its worlds were removed" : "Horizon was removed; its worlds were kept")
    }

    /// Worlds and prepared resources run to hundreds of MB, so this stays off the main actor. Returns the failures.
    private nonisolated static func removeInstall(paths: HorizonPaths, deleteWorlds: Bool) -> [String] {
        let fm = FileManager.default
        var targets = [paths.releases, paths.downloads]
        do {
            if fm.fileExists(atPath: paths.root.path(percentEncoded: false)) {
                let jars = try fm.contentsOfDirectory(at: paths.root, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix("server-") && $0.pathExtension == "jar" }
                targets.append(contentsOf: jars)
            }
        } catch {
            horizonLogger.error("Could not list \(paths.root.path(percentEncoded: false), privacy: .public): \(error.localizedDescription)")
        }
        if deleteWorlds { targets = [paths.root] }

        var failures: [String] = []
        for target in targets where fm.fileExists(atPath: target.path(percentEncoded: false)) {
            do {
                try fm.removeItem(at: target)
            } catch {
                horizonLogger.error("Could not remove \(target.path(percentEncoded: false), privacy: .public): \(error.localizedDescription)")
                failures.append(error.localizedDescription)
            }
        }
        return failures
    }

    func clearLog() { log.removeAll() }
    func dismissError() { lastError = nil }

    // MARK: - Work

    /// Runs one action at a time, records its error and sets `activity` back to idle.
    private func perform(_ work: @escaping @MainActor () async throws -> Void) async {
        guard Self.isSupported else {
            record(.unsupportedMac)
            return
        }
        guard !isBusy else {
            record(.busy)
            return
        }
        // An update, rollback or preparation would change the files under the running game
        guard !isRunning else {
            record(.alreadyRunning)
            return
        }
        lastError = nil
        isWorking = true
        defer { isWorking = false }
        let task = Task { @MainActor [weak self] in
            do {
                try await work()
            } catch is CancellationError {
                self?.appendLog("Cancelled")
            } catch let error as HorizonError {
                self?.record(error)
            } catch {
                self?.record(.fileSystem(error.localizedDescription))
            }
            guard let self else { return }
            if self.activity != .running { self.activity = .idle }
        }
        currentTask = task
        await task.value
        currentTask = nil
    }

    private func runPreparation() async throws {
        guard let paths, let tag = installedVersion else { throw HorizonError.notInstalled }
        guard let appData, let javaManager else { return }
        let downloadManager = gameFilesDownloader
        let lock = try researchLock(tag: tag)
        let version = lock.minecraft.version
        let release = paths.release(tag)

        // Minecraft's own files go into the shared cache, which has the official launcher's layout that Horizon reads.
        // Use Horizon's pinned version JSON, not Mojang's current one. Mojang republished the one for 26.3 with other
        // lwjgl builds (like 3.4.3-mojang-2.15.0), and Horizon wants the libraries from its pinned copy.
        activity = .downloadingGameFiles
        appendLog("Downloading the Minecraft \(version) files Horizon prepares from")
        guard let pinnedURL = URL(string: "https://piston-meta.mojang.com/v1/packages/\(lock.minecraft.manifestSHA1)/\(version).json") else {
            throw HorizonError.gameFilesFailed("Invalid pinned version JSON sha1 \(lock.minecraft.manifestSHA1)")
        }
        let pinnedManifest = paths.pinnedManifest(tag: tag, minecraftVersion: version)
        try await download([DownloadItem(
            url: pinnedURL,
            destination: pinnedManifest,
            expectedSHA1: lock.minecraft.manifestSHA1,
            expectedSize: nil,
            label: "\(version).json (pinned)",
            verifyExistingSHA1: true
        )], with: downloadManager)
        let detail: VersionDetail
        do {
            let data = try Data(contentsOf: pinnedManifest)
            detail = try JSONDecoder().decode(VersionDetail.self, from: data)
        } catch {
            horizonLogger.error("Could not read Horizon's pinned version JSON: \(error.localizedDescription)")
            throw HorizonError.gameFilesFailed(error.localizedDescription)
        }
        let builder = InstanceBuilder(appData: appData)
        try await download(builder.buildDownloadList(for: detail), with: downloadManager)
        if let assetIndex = detail.assetIndex {
            let assetItems: [DownloadItem]
            do {
                assetItems = try builder.buildAssetDownloadList(assetIndexId: assetIndex.id)
            } catch {
                throw HorizonError.gameFilesFailed(error.localizedDescription)
            }
            try await download(assetItems, with: downloadManager)
        }

        guard let server = detail.downloads?.server, let serverURL = URL(string: server.url) else {
            throw HorizonError.gameFilesFailed("Minecraft \(version) has no server download")
        }
        guard server.sha1 == lock.minecraft.serverSHA1 else {
            throw HorizonError.gameFilesFailed("Minecraft \(version) server jar \(server.sha1) is not the one Horizon pins (\(lock.minecraft.serverSHA1))")
        }
        let serverJar = paths.serverJar(minecraftVersion: version)
        try await download([DownloadItem(
            url: serverURL,
            destination: serverJar,
            expectedSHA1: server.sha1,
            expectedSize: server.size,
            label: "server-\(version).jar",
            verifyExistingSHA1: true
        )], with: downloadManager)

        // horizon-prepare runs Minecraft's own code to export the resources, so it needs Java
        let javaPath: String
        do {
            javaPath = try await javaManager.javaExecutable(forMajorVersion: lock.minecraft.javaMajor)
        } catch {
            throw HorizonError.javaUnavailable(error.localizedDescription)
        }
        try Task.checkCancellation()
        let javaHome = URL(filePath: javaPath).deletingLastPathComponent().deletingLastPathComponent()
        var environment = Self.childEnvironment()
        environment["JAVA_HOME"] = javaHome.path(percentEncoded: false)
        environment["PATH"] = javaHome.appendingPathComponent("bin").path(percentEncoded: false) + ":" + (environment["PATH"] ?? "/usr/bin:/bin")

        activity = .preparing
        let preparer = release.appendingPathComponent("horizon-prepare")
        let root = release.path(percentEncoded: false)
        let minecraftDir = appData.cacheDirectory.path(percentEncoded: false)
        appendLog("Preparing Horizon's resources from Minecraft \(version); this takes a few minutes")
        let status = try await runTool(preparer, arguments: [
            "--root", root,
            "--prepare", "--server-jar", serverJar.path(percentEncoded: false),
            "--minecraft-dir", minecraftDir,
        ], environment: environment, directory: release)
        try Task.checkCancellation()
        if status == 127, let loaderError { throw loaderError }
        guard status == 0 else { throw HorizonError.prepareFailed("horizon-prepare exited with \(status)") }

        // The sounds are optional, as in Horizon's own launcher
        let soundsStatus = try await runTool(preparer, arguments: [
            "sounds", "--root", root, "--minecraft-dir", minecraftDir,
        ], environment: environment, directory: release)
        try Task.checkCancellation()
        if soundsStatus != 0 {
            appendLog("The sounds could not be copied (exit \(soundsStatus)); Horizon will play without sound", isError: true)
        }

        refreshInstalledState()
        guard isPrepared else { throw HorizonError.prepareFailed("No \(Self.resourcesManifestName) after preparing") }
        appendLog("Horizon is ready to play")
    }

    private func download(_ items: [DownloadItem], with downloadManager: DownloadManager) async throws {
        guard !items.isEmpty else { return }
        await downloadManager.download(items: items)
        if downloadManager.isCancelled || Task.isCancelled { throw CancellationError() }
        if !downloadManager.errors.isEmpty {
            throw HorizonError.gameFilesFailed(downloadManager.errors.prefix(3).joined(separator: "; "))
        }
    }

    private func launch(account: Account, server: String?) async throws {
        guard account.type == .microsoft else { throw HorizonError.noMicrosoftAccount }
        guard let paths, let tag = installedVersion else { throw HorizonError.notInstalled }
        refreshInstalledState()
        guard isPrepared, let version = minecraftVersion else { throw HorizonError.notPrepared }
        activity = .launching

        var signedIn = account
        // The tokens arrive from the keyring after the accounts do, so the caller's copy may still have the placeholder
        #if os(Linux)
        if let accountManager {
            await accountManager.waitForKeyring()
            if signedIn.accessToken == "0", let loaded = accountManager.accounts.first(where: { $0.id == signedIn.id }) {
                signedIn = loaded
            }
        }
        #endif
        if let accountManager {
            do {
                try await accountManager.refreshMicrosoftTokenIfNeeded(account: &signedIn)
            } catch AccountError.tokenExpired {
                throw HorizonError.signInExpired
            } catch {
                // As in LaunchController: the saved token may still work when Microsoft's service can't be reached
                horizonLogger.error("Microsoft token refresh before Horizon failed: \(error.localizedDescription)")
                appendLog("Microsoft token refresh failed (\(error.localizedDescription)); using the saved sign-in", isError: true)
            }
        }
        guard !signedIn.accessToken.isEmpty, signedIn.accessToken != "0" else { throw HorizonError.signInExpired }
        try Task.checkCancellation()

        removeSessionFiles(in: paths.sessions)
        let sessionFile = try Self.writeSessionFile(
            name: signedIn.username, uuid: signedIn.uuid, accessToken: signedIn.accessToken,
            xuid: signedIn.xuid, in: paths.sessions
        )
        secretsToRedact = [signedIn.accessToken]

        // Onyx's game settings only count on the first start, when there is no options.txt yet. After that the game
        // keeps what the player set in it.
        let config = appData?.globalConfig
        let fullscreen = config?.defaultFullscreen ?? false
        let firstStart = Self.seedGameSettings(in: paths.game, fullscreen: fullscreen, language: config?.language ?? .en)

        let game = LaunchedGame(id: UUID(), name: "Horizon", minecraftVersion: version, loaderName: nil, startedAt: Date())
        let process = Process()
        process.executableURL = paths.release(tag).appendingPathComponent("horizon-client")
        process.arguments = [
            "--resources", paths.resources(tag: tag, minecraftVersion: version).path(percentEncoded: false),
            "--session-file", sessionFile.path(percentEncoded: false),
        ]
        if firstStart, !fullscreen, let width = config?.defaultGameWidth, let height = config?.defaultGameHeight, width > 0, height > 0 {
            process.arguments?.append(contentsOf: ["--width", "\(width)", "--height", "\(height)"])
        }
        if let server {
            process.arguments?.append(contentsOf: ["--server", server])
        }
        var environment = Self.childEnvironment()
        environment["HORIZON_HOME"] = paths.game.path(percentEncoded: false)
        if appData?.globalConfig.horizonTelemetry == false {
            environment["HORIZON_TELEMETRY_URL"] = "off"
        }
        process.environment = environment
        // Without this the game would share the launcher's own stdin
        process.standardInput = FileHandle.nullDevice
        process.currentDirectoryURL = paths.game

        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            let reason = finished.terminationReason
            Task { @MainActor [weak self] in
                self?.gameDidExit(game.id, status: status, reason: reason, sessionFile: sessionFile)
            }
        }

        do {
            try process.run()
        } catch {
            removeSessionFile(sessionFile)
            secretsToRedact = []
            throw HorizonError.launchFailed(error.localizedDescription)
        }
        gameProcess = process
        loaderError = nil
        gameOutput = streamLines(from: output.fileHandleForReading) { [weak self] line in
            guard let hooks = self?.hooks, let finding = hooks.scanOutput(line) else { return }
            hooks.gameOutput(finding, from: game.id)
        }
        activity = .running
        appendLog("Horizon \(tag) started as \(signedIn.username)")
        hooks?.gameStarted(game, isFirst: true)

        // The game deletes the file when it reads it. One it never read still holds a token, so don't leave it on disk.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.sessionFileLifetime)
            self?.removeSessionFile(sessionFile)
        }
    }

    private func gameDidExit(_ gameId: UUID, status: Int32, reason: Process.TerminationReason, sessionFile: URL) {
        removeSessionFile(sessionFile)
        gameProcess = nil
        hooks?.gameStopped(gameId, primary: nil)
        // Keep secretsToRedact until the next launch: the last lines of output may still be on their way
        activity = .idle
        if reason == .exit && status == 0 {
            appendLog("Horizon closed")
        } else {
            let how = reason == .uncaughtSignal ? "signal \(status)" : "exit code \(status)"
            appendLog("Horizon stopped (\(how))", isError: true)
            // Exit code 127: a library is missing and the game never started. The loader names it in its output, so wait for that
            #if os(Linux)
            if reason == .exit && status == 127, let gameOutput {
                Task { @MainActor [weak self] in
                    await Self.awaitOutput(gameOutput)
                    // `loaderError` belongs to the next game if one has started since
                    guard let self, self.gameProcess == nil else { return }
                    self.record(self.loaderError ?? .launchFailed(how))
                }
                return
            }
            #endif
            if reason == .exit {
                record(.launchFailed(how))
            }
        }
    }

    nonisolated static func childEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        sanitizedEnvironment(environment)
    }

    /// On the first start (no options.txt yet) writes Onyx's full screen and language there. Horizon reads the same
    /// keys as vanilla. Later starts leave the file alone, so what the player changes in the game stays.
    /// Returns whether it was the first start.
    nonisolated static func seedGameSettings(in game: URL, fullscreen: Bool, language: AppLanguage) -> Bool {
        let options = game.appendingPathComponent("options.txt")
        guard !FileManager.default.fileExists(atPath: options.path(percentEncoded: false)) else { return false }
        LaunchController.patchOptionsTxt(at: options, fullscreen: fullscreen, language: language)
        return true
    }

    // MARK: - Session file

    private struct SessionFile: Encodable {
        let name: String
        let uuid: String
        let accessToken: String
        let userType = "msa"
        let xuid: String?

        enum CodingKeys: String, CodingKey {
            case name, uuid, xuid
            case accessToken = "access_token"
            case userType = "user_type"
        }
    }

    /// Horizon reads the session once and deletes it (docs/microsoft-account.md in Horizon). It refuses a file other
    /// users can read, so the file and its folder are owner-only.
    nonisolated static func writeSessionFile(name: String, uuid: String, accessToken: String, xuid: String?, in folder: URL) throws -> URL {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path(percentEncoded: false))
        } catch {
            throw HorizonError.fileSystem(error.localizedDescription)
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(SessionFile(name: name, uuid: uuid, accessToken: accessToken, xuid: xuid))
        } catch {
            throw HorizonError.launchFailed(error.localizedDescription)
        }
        let file = folder.appendingPathComponent("session-\(UUID().uuidString).json")
        // Foundation's createFile on Linux sets the attributes only after writing, so for a moment others could read
        // the token. open(2) creates the file with 0600
        #if os(Linux)
        let fd = open(file.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw HorizonError.fileSystem("Could not write the session file (errno \(errno))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            do {
                try fm.removeItem(at: file)  // the file holds a token
            } catch let removeError {
                horizonLogger.error("Could not remove a half-written session file: \(removeError.localizedDescription)")
            }
            throw HorizonError.fileSystem("Could not write the session file: \(error.localizedDescription)")
        }
        #else
        guard fm.createFile(atPath: file.path(percentEncoded: false), contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw HorizonError.fileSystem("Could not write the session file")
        }
        #endif
        return file
    }

    /// A session file the game never read (Onyx quit or crashed before that) still holds a token.
    private func removeSessionFiles(in folder: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        do {
            for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("session-") && file.pathExtension == "json" {
                removeSessionFile(file)
            }
        } catch {
            horizonLogger.error("Could not list Horizon's session files: \(error.localizedDescription)")
        }
    }

    private func removeSessionFile(_ file: URL) {
        let path = file.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            horizonLogger.error("Could not remove a Horizon session file: \(error.localizedDescription)")
        }
    }

    // MARK: - Processes

    /// Runs one of the release's tools with its output going to the log. Returns the exit status.
    private func runTool(_ executable: URL, arguments: [String], environment: [String: String], directory: URL) async throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        toolProcess = process
        defer { toolProcess = nil }
        loaderError = nil
        var toolOutput: Task<Void, Never>?
        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { finished in
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                    toolOutput = streamLines(from: output.fileHandleForReading)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            throw HorizonError.prepareFailed(error.localizedDescription)
        }
        // The caller looks at `loaderError` next
        #if os(Linux)
        if status == 127, let toolOutput { await Self.awaitOutput(toolOutput) }
        #endif
        return status
    }

    #if os(Linux)
    /// Waits for a `streamLines` task. The limit is for a child process that inherited the pipe and keeps it open.
    private static func awaitOutput(_ task: Task<Void, Never>, limit: Duration = .seconds(2)) async {
        let done = OSAllocatedUnfairLock(initialState: false)
        Task {
            await task.value
            done.withLock { $0 = true }
        }
        let deadline = ContinuousClock.now.advanced(by: limit)
        while !done.withLock({ $0 }), ContinuousClock.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return
            }
        }
    }
    #endif

    /// Copies a process's output to the log line by line, with the secrets masked. `onLine` gets every line too.
    @discardableResult
    private func streamLines(from handle: FileHandle, onLine: ((String) -> Void)? = nil) -> Task<Void, Never> {
        #if os(Linux)
        // `FileHandle.bytes` only exists on Apple platforms. Lines go to the main actor in batches, because a hop for
        // each one is slow when the game logs a lot
        let batches = AsyncStream<[String]> { continuation in
            let buffer = GameOutputLineBuffer()
            handle.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    let tail = buffer.flush()
                    if !tail.isEmpty { continuation.yield(tail) }
                    continuation.finish()
                    return
                }
                let lines = buffer.append(data)
                if !lines.isEmpty { continuation.yield(lines) }
            }
        }
        return Task { @MainActor [weak self] in
            for await lines in batches {
                for text in lines {
                    guard let self else { continue }
                    let line = self.redacted(text)
                    if let error = HorizonError.fromLoaderOutput(line) { self.loaderError = error }
                    self.appendLog(line)
                    onLine?(line)
                }
            }
        }
        #else
        return Task { @MainActor [weak self] in
            do {
                for try await text in handle.bytes.lines {
                    // Keep reading even without self: a full pipe would block the process
                    guard let self else { continue }
                    let line = self.redacted(text)
                    self.appendLog(line)
                    onLine?(line)
                }
            } catch {
                horizonLogger.error("Reading Horizon output failed: \(error.localizedDescription)")
            }
        }
        #endif
    }

    // MARK: - Releases and resources

    private func setVersions(current: String?, previous: String?) {
        guard let appData else { return }
        appData.globalConfig.horizonVersion = current
        appData.globalConfig.horizonPreviousVersion = previous == current ? nil : previous
        appData.saveConfig()
    }

    private func pruneReleases(_ installer: HorizonReleaseInstaller) async {
        let keep = Set([installedVersion, previousVersion].compactMap { $0 })
        await Task.detached(priority: .utility) {
            do {
                try installer.prune(keeping: keep)
            } catch {
                horizonLogger.error("Could not remove old Horizon releases: \(error.localizedDescription)")
            }
        }.value
    }

    private func researchLock(tag: String) throws -> HorizonResearchLock {
        guard let paths else { throw HorizonError.notInstalled }
        let file = paths.release(tag).appendingPathComponent("research-lock.json")
        do {
            return try JSONDecoder().decode(HorizonResearchLock.self, from: Data(contentsOf: file))
        } catch {
            throw HorizonError.archiveLayout("research-lock.json: \(error.localizedDescription)")
        }
    }

    /// Reads the installed release's Minecraft version and whether its resources are prepared.
    private func refreshInstalledState() {
        guard let paths, let tag = installedVersion else {
            minecraftVersion = nil
            isPrepared = false
            return
        }
        do {
            let version = try researchLock(tag: tag).minecraft.version
            minecraftVersion = version
            let manifest = paths.resources(tag: tag, minecraftVersion: version).appendingPathComponent(Self.resourcesManifestName)
            isPrepared = FileManager.default.fileExists(atPath: manifest.path(percentEncoded: false))
        } catch {
            horizonLogger.error("Horizon \(tag, privacy: .public) has no readable research-lock.json: \(error.localizedDescription)")
            minecraftVersion = nil
            isPrepared = false
        }
    }

    /// Copies the previous release's prepared resources, which saves a few minutes of preparing. Both releases must pin
    /// the same Minecraft files and have the same output version. Horizon's launcher does the same.
    private func reusePreparedResources(from oldTag: String, to newTag: String) async {
        guard let paths else { return }
        do {
            let old = try researchLock(tag: oldTag).minecraft
            let new = try researchLock(tag: newTag).minecraft
            guard old.version == new.version, old.clientSHA1 == new.clientSHA1, old.serverSHA1 == new.serverSHA1,
                  let oldOutput = preparerOutputVersion(tag: oldTag),
                  oldOutput == preparerOutputVersion(tag: newTag) else { return }

            let source = paths.resources(tag: oldTag, minecraftVersion: old.version)
            guard FileManager.default.fileExists(atPath: source.appendingPathComponent(Self.resourcesManifestName).path(percentEncoded: false)) else { return }
            let target = paths.resources(tag: newTag, minecraftVersion: new.version)
            let partial = target.deletingLastPathComponent().appendingPathComponent(".\(new.version).partial")
            // About 28,000 files, so off the main actor. Renamed into place once complete.
            try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                if fm.fileExists(atPath: partial.path(percentEncoded: false)) { try fm.removeItem(at: partial) }
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: partial)
                if fm.fileExists(atPath: target.path(percentEncoded: false)) { try fm.removeItem(at: target) }
                try fm.moveItem(at: partial, to: target)
            }.value
            appendLog("Reused the resources prepared for Horizon \(oldTag)")
        } catch {
            horizonLogger.error("Could not reuse Horizon's prepared resources: \(error.localizedDescription)")
            appendLog("Could not reuse the previous resources, preparing again", isError: true)
        }
    }

    /// `OUTPUT_VERSION` from the release's preparer sources. Prepared resources only work within the same one.
    private func preparerOutputVersion(tag: String) -> Int? {
        guard let paths else { return nil }
        let lib = paths.release(tag).appendingPathComponent("crates/horizon-prepare/src/lib.rs")
        let text: String
        do {
            text = try String(contentsOf: lib, encoding: .utf8)
        } catch {
            horizonLogger.error("Could not read Horizon's preparer version: \(error.localizedDescription)")
            return nil
        }
        return Self.outputVersion(inPreparerSource: text)
    }

    nonisolated static func outputVersion(inPreparerSource text: String) -> Int? {
        let prefix = "pub const OUTPUT_VERSION: u32 = "
        return text.split(separator: "\n").lazy.compactMap { line -> Int? in
            guard line.hasPrefix(prefix), line.hasSuffix(";") else { return nil }
            return Int(line.dropFirst(prefix.count).dropLast())
        }.first
    }

    // MARK: - Log

    private func redacted(_ text: String) -> String {
        secretsToRedact.filter { !$0.isEmpty }.reduce(text) { $0.replacingOccurrences(of: $1, with: "<hidden>") }
    }

    func appendLog(_ text: String, isError: Bool = false) {
        log.append(HorizonLogLine(text: redacted(text), isError: isError))
        // Trim in batches: dropping one line per append would shift the whole array every time
        if log.count > Self.maxLogLines + Self.maxLogLines / 8 {
            log.removeFirst(log.count - Self.maxLogLines)
        }
    }

    private func record(_ error: HorizonError) {
        lastError = error
        let detail = error.detail.map { ": \($0)" } ?? ""
        appendLog("\(error.localizationKey)\(detail)", isError: true)
        horizonLogger.error("Horizon: \(error.localizationKey, privacy: .public)\(detail, privacy: .public)")
    }
}
