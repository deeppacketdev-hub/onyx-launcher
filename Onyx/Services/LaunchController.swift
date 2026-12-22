import Foundation
import CryptoKit
import Observation
import AppKit
import OSLog

private let launchLogger = Logger(subsystem: "com.onyx.launcher", category: "LaunchController")

/// Starts instances: natives, mod loader libraries, arguments, the Java process and its output.
@MainActor
@Observable
final class LaunchController {
    /// Prepare one launch at a time: `launchStatus` and the downloads are shared. `launch` does not check this, the
    /// caller has to. Running games do not block it.
    var isLaunching = false
    /// Set by the caller: the localized reason why another game (Horizon) blocks the launch, or nil.
    @ObservationIgnored var otherGameRunning: (() -> String?)?
    /// Set by the caller: the localized error for starting an instance that is already running.
    @ObservationIgnored var instanceRunningMessage: (() -> String)?
    var activeInstanceId: UUID?
    var launchStatus: String = ""
    var launchTask: Task<Void, Never>?
    var logLines: [LogLine] = []

    struct RunningGame {
        let instance: Instance
        let process: Process
        let startedAt: Date
        var wasManuallyStopped = false

        var launched: LaunchedGame {
            LaunchedGame(id: instance.id, name: instance.name, minecraftVersion: instance.minecraftVersion,
                         loaderName: instance.modLoader?.displayName, startedAt: startedAt)
        }
    }

    /// By instance id. Several instances may run at once, but never two copies of one: they would share a game
    /// directory, its natives and its world locks.
    private(set) var runningGames: [UUID: RunningGame] = [:]
    /// The game started last, for callers that can only show one.
    private var primaryGameId: UUID?

    var gameProcess: Process? { primaryGame?.process }
    var runningInstance: Instance? { primaryGame?.instance }
    var primaryGame: RunningGame? {
        primaryGameId.flatMap { runningGames[$0] } ?? runningGames.values.max { $0.startedAt < $1.startedAt }
    }

    private var pendingLogs: [LogLine] = []
    private var isBatchingLogs = false
    /// Access tokens by instance id. Old versions print them ("Session ID is token:..."), so game output is masked.
    private var secretsToRedact: [UUID: [String]] = [:]

    /// Output of each instance's current or last session, tokens masked. Kept until its next launch.
    @ObservationIgnored private var outputCaptures: [UUID: GameOutputCapture] = [:]

    func capturedOutput(for instanceId: UUID) -> GameOutputCapture? {
        outputCaptures[instanceId]
    }

    var isGameRunning: Bool {
        !runningGames.isEmpty
    }

    func isRunning(_ instanceId: UUID) -> Bool {
        runningGames[instanceId] != nil
    }

    private let appData: AppDataManager
    private let instanceStore: InstanceStore
    var authlibInjectorManager: AuthlibInjectorManager?
    @ObservationIgnored var hooks: (any LaunchHooks)?

    private static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(appData: AppDataManager, instanceStore: InstanceStore, authlibInjectorManager: AuthlibInjectorManager? = nil) {
        self.appData = appData
        self.instanceStore = instanceStore
        self.authlibInjectorManager = authlibInjectorManager
    }

    func launch(
        instance: Instance,
        versionDetail: VersionDetail,
        javaPath: String,
        account: Account,
        accountManager: AccountManager? = nil,
        directJoinServer: String? = nil,
        directJoinPort: Int? = nil
    ) async throws {
        if let message = otherGameRunning?() {
            throw LaunchBlockedError(message: message)
        }
        // A second copy could wipe the natives the first one has loaded, and they would fight over the world locks
        if isRunning(instance.id) {
            throw LaunchBlockedError(message: instanceRunningMessage?() ?? "")
        }
        isLaunching = true
        activeInstanceId = instance.id

        var activeAccount = account
        if account.type == .microsoft, let manager = accountManager {
            do {
                try await manager.refreshMicrosoftTokenIfNeeded(account: &activeAccount)
            } catch AccountError.tokenExpired {
                // The sign-in was revoked. With the old token the game starts, then fails with "Invalid session"
                isLaunching = false
                activeInstanceId = nil
                throw AccountError.tokenExpired
            } catch {
                // api.minecraftservices.com may be slow or down. The cached token may still work, so go on
                appendLog("[Onyx] Microsoft token refresh failed (\(error.localizedDescription)). Using cached credentials.", type: .warning)
            }
        } else if account.type == .ely, let manager = accountManager {
            do {
                try await manager.refreshElyTokenIfNeeded(account: &activeAccount)
            } catch AccountError.tokenExpired {
                // Same as Microsoft: the game would start, then fail at every server join
                isLaunching = false
                activeInstanceId = nil
                throw AccountError.tokenExpired
            } catch {
                appendLog("[Onyx] Ely.by token refresh failed (\(error.localizedDescription)). Using cached credentials.", type: .warning)
            }
        }

        let nickname = activeAccount.username
        let token = activeAccount.accessToken
        let secrets = token.count >= 8 && token != "0" ? [token] : []
        secretsToRedact[instance.id] = secrets
        let gameMinecraftDir = appData.instancesDirectory
            .appendingPathComponent(instance.directoryName)
            .appendingPathComponent(".minecraft")
        await ModpackInstaller.sanitizeModsFolder(minecraftDirectory: gameMinecraftDir)

        if activeAccount.type == .ely {
            // authlib-injector is a Java agent, so it works in vanilla and with every mod loader
            if let injectorManager = authlibInjectorManager {
                launchStatus = "Preparing Ely.by skin engine..."
                do {
                    try await injectorManager.ensureAvailable()
                    appendLog("[Onyx] Ely.by skin engine ready: \(injectorManager.installedVersion ?? "latest")", type: .info)
                } catch {
                    appendLog("[Onyx] Warning: Failed to prepare authlib-injector: \(error.localizedDescription)", type: .warning)
                }
            } else {
                appendLog("[Onyx] Warning: authlib-injector manager is not configured.", type: .warning)
            }
        }

        await hooks?.prepareLaunch(of: instance, in: gameMinecraftDir, for: activeAccount)

        if let index = instanceStore.instances.firstIndex(where: { $0.id == instance.id }) {
            var inst = instanceStore.instances[index]
            inst.status = .preparing
            instanceStore.saveInstance(inst)
        }

        var launchSucceeded = false
        defer { 
            if !launchSucceeded {
                isLaunching = false 
                activeInstanceId = nil
                hooks?.launchSettled()
                if !self.isRunning(instance.id) {
                    self.secretsToRedact[instance.id] = nil
                    if let index = self.instanceStore.instances.firstIndex(where: { $0.id == instance.id }) {
                        var inst = self.instanceStore.instances[index]
                        inst.status = .ready
                        self.instanceStore.saveInstance(inst)
                    }
                }
            }
        }

        let gameDir = appData.instancesDirectory
            .appendingPathComponent(instance.directoryName)
            .appendingPathComponent(".minecraft")

        let useFullscreen = instance.fullscreen || appData.globalConfig.defaultFullscreen

        Self.patchOptionsTxt(
            at: gameDir.appendingPathComponent("options.txt"),
            fullscreen: useFullscreen,
            language: appData.globalConfig.language
        )

        launchStatus = "Extracting native libraries..."
        try Task.checkCancellation()
        let nativesDir = gameDir.appendingPathComponent("natives")
        try await extractNatives(for: versionDetail, to: nativesDir)

        let builder = InstanceBuilder(appData: appData)
        let classpath = builder.buildClasspath(for: versionDetail)

        var finalClasspath = classpath
        var finalMainClass = versionDetail.mainClass
        var fabricJvmArgs: [String] = []
        var forgeJvmArgs: [String] = []
        var forgeGameArgs: [String] = []
        var isLegacyArgs = false

        // Before 1.13 the version JSON has one `minecraftArguments` string instead of the `arguments` object
        if versionDetail.arguments == nil, let legacyArgsStr = versionDetail.minecraftArguments {
            let parsedArgs = legacyArgsStr.components(separatedBy: " ").filter { !$0.isEmpty }
            forgeGameArgs = parsedArgs
            isLegacyArgs = true
            launchLogger.info("Using legacy minecraftArguments for \(instance.minecraftVersion)")
        }

        if let loader = instance.modLoader, (loader == .fabric || loader == .quilt), let loaderVersion = instance.modLoaderVersion {
            launchStatus = "Loading \(loader.displayName)..."
            let fabricInstaller = FabricInstaller(appData: appData)
            do {
                let fabricData = try await fabricInstaller.prepareLoader(mcVersion: instance.minecraftVersion, loaderVersion: loaderVersion, isQuilt: loader == .quilt)
                finalMainClass = fabricData.mainClass
                fabricJvmArgs = fabricData.jvmArgs
                
                if !fabricData.classpath.isEmpty {
                    finalClasspath = fabricData.classpath.joined(separator: ":") + ":" + finalClasspath
                }
            } catch {
                appendLog("[Onyx] Failed to load \(loader.displayName): \(error)", type: .error)
                throw error
            }
        } else if let loader = instance.modLoader, (loader == .forge || loader == .neoforge), let loaderVersion = instance.modLoaderVersion {
            launchStatus = "Preparing \(loader.displayName)..."
            
            let versionsDir = appData.cacheDirectory.appendingPathComponent("versions")
            var forgeJsonPath: URL? = nil
            
            let findForgeJson = { () -> URL? in
                guard let subdirs = try? FileManager.default.contentsOfDirectory(at: versionsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                    return nil
                }
                for subdir in subdirs {
                    if Self.isForgeFolder(
                        subdir.lastPathComponent,
                        loaderVersion: loaderVersion,
                        minecraftVersion: instance.minecraftVersion,
                        isNeoForge: loader == .neoforge
                    ) {
                        let potentialJson = subdir.appendingPathComponent("\(subdir.lastPathComponent).json")
                        if FileManager.default.fileExists(atPath: potentialJson.path(percentEncoded: false)) {
                            return potentialJson
                        }
                    }
                }
                return nil
            }
            
            forgeJsonPath = findForgeJson()
            
            if forgeJsonPath == nil {
                let forgeInstaller = ForgeInstaller(appData: appData)
                try await forgeInstaller.installForge(
                    mcVersion: instance.minecraftVersion,
                    forgeVersion: loaderVersion,
                    javaPath: javaPath,
                    isNeoForge: loader == .neoforge
                )
                forgeJsonPath = findForgeJson()
            }
            
            guard let finalForgeJsonPath = forgeJsonPath else {
                let errorMsg = "Failed to locate installed \(loader.displayName) configuration JSON in cache versions directory."
                appendLog("[Onyx] \(errorMsg)", type: .error)
                throw NSError(
                    domain: "LaunchController",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: errorMsg]
                )
            }
            
            do {
                let data = try Data(contentsOf: finalForgeJsonPath)
                let forgeDetail = try JSONDecoder().decode(VersionDetail.self, from: data)
                
                finalMainClass = forgeDetail.mainClass
                
                var downloadTasks: [([URL], URL)] = []
                for library in forgeDetail.libraries {
                    guard shouldIncludeArgument(rules: library.rules) else { continue }
                    
                    let targetURL = appData.libraryPath(for: library.name)
                    
                    // The installer builds the main Forge/NeoForge jar on this machine. Sometimes it exits before its
                    // processors finish writing the jar, so wait up to 10 seconds
                    let parts = library.name.components(separatedBy: ":")
                    var isMainModLoader = false
                    if parts.count >= 2 {
                        let group = parts[0]
                        let artifact = parts[1]
                        isMainModLoader = (group.contains("minecraftforge") && artifact == "forge") ||
                                          (group.contains("neoforged") && artifact == "neoforge")
                        if isMainModLoader && !FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                            appendLog("[Onyx] Waiting for background \(artifact.capitalized) processor to finish writing jar file...", type: .info)
                            var found = false
                            for _ in 0..<20 {
                                if FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                                    found = true
                                    break
                                }
                                try? await Task.sleep(for: .milliseconds(500))
                            }
                            if found {
                                appendLog("[Onyx] Main ModLoader jar found and verified successfully!", type: .info)
                            } else {
                                appendLog("[Onyx] Main ModLoader jar was not found after waiting. Launch might fail.", type: .warning)
                            }
                        }
                    }
                    
                    if FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)) {
                        continue
                    }
                    
                    if isMainModLoader {
                        // The installer makes this jar, so do not download it
                        continue
                    }
                    
                    var candidateUrls: [URL] = []
                    
                    if let artifact = library.downloads?.artifact, let url = URL(string: artifact.url) {
                        candidateUrls.append(url)
                    }
                    
                    if parts.count >= 3 {
                        let group = parts[0]
                        let groupPath = group.replacingOccurrences(of: ".", with: "/")
                        let artifact = parts[1]
                        let version = parts[2]
                        var filename = "\(artifact)-\(version)"
                        if parts.count >= 4 {
                            filename += "-\(parts[3])"
                        }
                        filename += ".jar"
                        
                        let relPath = "\(groupPath)/\(artifact)/\(version)/\(filename)"
                        
                        if let baseMavenUrlStr = library.url, !baseMavenUrlStr.isEmpty {
                            let fullMavenUrlStr = baseMavenUrlStr.hasSuffix("/") ? "\(baseMavenUrlStr)\(relPath)" : "\(baseMavenUrlStr)/\(relPath)"
                            if let url = URL(string: fullMavenUrlStr) {
                                candidateUrls.append(url)
                            }
                        }
                        
                        if group.contains("neoforged") {
                            if let url = URL(string: "https://maven.neoforged.net/releases/\(relPath)") { candidateUrls.append(url) }
                            if let url = URL(string: "https://maven.minecraftforge.net/\(relPath)") { candidateUrls.append(url) }
                        } else if group.contains("minecraftforge") {
                            if let url = URL(string: "https://maven.minecraftforge.net/\(relPath)") { candidateUrls.append(url) }
                            if let url = URL(string: "https://maven.neoforged.net/releases/\(relPath)") { candidateUrls.append(url) }
                        } else if group.contains("fabricmc") {
                            if let url = URL(string: "https://maven.fabricmc.net/\(relPath)") { candidateUrls.append(url) }
                        } else if group.contains("quiltmc") {
                            if let url = URL(string: "https://maven.quiltmc.org/repository/release/\(relPath)") { candidateUrls.append(url) }
                        }
                        
                        // Mojang's Maven is the last resort
                        if let url = URL(string: "https://libraries.minecraft.net/\(relPath)") {
                            candidateUrls.append(url)
                        }
                    }
                    
                    if !candidateUrls.isEmpty {
                        downloadTasks.append((candidateUrls, targetURL))
                    }
                }
                
                if !downloadTasks.isEmpty {
                    launchStatus = "Downloading mod loader libraries..."
                    appendLog("[Onyx] Downloading \(downloadTasks.count) missing ModLoader libraries...", type: .info)
                    
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        for task in downloadTasks {
                            group.addTask {
                                try Task.checkCancellation()
                                var lastError: Error?
                                for url in task.0 {
                                    do {
                                        let (tempURL, response) = try await URLSession.onyxSession.download(from: url)
                                        if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                                            try FileManager.default.createDirectory(at: task.1.deletingLastPathComponent(), withIntermediateDirectories: true)
                                            if FileManager.default.fileExists(atPath: task.1.path(percentEncoded: false)) {
                                                try FileManager.default.removeItem(at: task.1)
                                            }
                                            // A captive portal can answer 200 with a web page. Saved as a jar, it would
                                            // crash every later launch
                                            if task.1.pathExtension.lowercased() == "jar", !DownloadManager.isZipFile(at: tempURL) {
                                                do {
                                                    try FileManager.default.removeItem(at: tempURL)
                                                } catch {
                                                    launchLogger.error("Could not remove the rejected download \(tempURL.lastPathComponent): \(error.localizedDescription)")
                                                }
                                                lastError = NSError(domain: "ForgeLibraryDownload", code: -2, userInfo: [NSLocalizedDescriptionKey: "\(url) did not return a jar"])
                                                continue
                                            }
                                            try FileManager.default.moveItem(at: tempURL, to: task.1)
                                            return
                                        } else {
                                            try? FileManager.default.removeItem(at: tempURL)
                                            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                                            lastError = NSError(domain: "ForgeLibraryDownload", code: code, userInfo: [NSLocalizedDescriptionKey: "Failed to download from \(url) - HTTP \(code)"])
                                        }
                                    } catch {
                                        lastError = error
                                    }
                                }
                                throw lastError ?? NSError(domain: "ForgeLibraryDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to download library: all candidate URLs failed"])
                            }
                        }
                        try await group.waitForAll()
                    }
                    appendLog("[Onyx] Successfully downloaded all ModLoader libraries!", type: .info)
                }
                
                let forgeClasspath = builder.buildClasspath(for: forgeDetail)
                finalClasspath = forgeClasspath + ":" + finalClasspath
                
                if let legacyArgsStr = forgeDetail.minecraftArguments {
                    let parsedArgs = legacyArgsStr.components(separatedBy: " ")
                    forgeGameArgs = parsedArgs.filter { !$0.isEmpty }
                    isLegacyArgs = true
                } else if let argsObj = forgeDetail.arguments {
                    if let gameArgs = argsObj.game {
                        forgeGameArgs = gameArgs.flatMap { extractStrings(from: $0) }
                    }
                    if let jvmArgs = argsObj.jvm {
                        forgeJvmArgs = jvmArgs.flatMap { extractStrings(from: $0) }
                    }
                }
            } catch {
                appendLog("[Onyx] Failed to parse Forge profile: \(error)", type: .error)
                throw error
            }
        }

        let uuid: String
        let accessToken: String
        let userType: String

        switch activeAccount.type {
        case .microsoft:
            uuid = activeAccount.uuid
            accessToken = activeAccount.accessToken
            userType = "msa"
        case .ely:
            uuid = activeAccount.uuid
            accessToken = activeAccount.accessToken
            userType = "mojang"
        case .offline:
            uuid = Self.offlineUUID(for: nickname)
            accessToken = "0"
            userType = "legacy"
        }

        // Versions up to 1.7.2 look assets up by name, not by hash (`virtual` / `map_to_resources` in the asset index)
        if let assetIndexId = versionDetail.assetIndex?.id {
            do {
                try builder.reconstructLegacyAssets(assetIndexId: assetIndexId, gameDir: gameDir)
            } catch {
                appendLog("[Onyx] Legacy asset reconstruction warning: \(error)", type: .warning)
            }
            // Before 1.6 launchwrapper's VanillaTweakInjector reads icons/icon_16x16.png and icon_32x32.png.
            // Without them it throws "javax.imageio.IIOException: Can't read input file!"
            builder.ensureLegacyIconFiles(assetIndexId: assetIndexId)
        }

        let deduplicatedClasspathStr = deduplicateClasspath(finalClasspath.components(separatedBy: ":"))
        let args = buildArguments(
            instance: instance,
            versionDetail: versionDetail,
            gameDir: gameDir,
            nativesDir: nativesDir,
            classpath: deduplicatedClasspathStr,
            mainClass: finalMainClass,
            fabricJvmArgs: fabricJvmArgs,
            forgeJvmArgs: forgeJvmArgs,
            forgeGameArgs: forgeGameArgs,
            isLegacyArgs: isLegacyArgs,
            nickname: nickname,
            uuid: uuid,
            accessToken: accessToken,
            userType: userType,
            accountType: activeAccount.type,
            useFullscreen: useFullscreen,
            directJoinServer: directJoinServer,
            directJoinPort: directJoinPort
        )

        let startTime = Date()
        let instanceId = instance.id
        let instanceName = instance.name
        launchStatus = "Launching Minecraft..."
        appendLog("[Onyx] Launching \(instance.name) (Minecraft \(instance.minecraftVersion))", type: .info)
        appendLog("[Onyx] Java: \(javaPath)", type: .info)
        appendLog("[Onyx] Nickname: \(nickname)", type: .info)
        appendLog("[Onyx] UUID: \(uuid)", type: .info)
        appendLog("[Onyx] Game directory: \(gameDir.path(percentEncoded: false))", type: .info)
        if activeAccount.type == .ely {
            if let injectorManager = authlibInjectorManager, injectorManager.isInstalled {
                appendLog("[Onyx] Ely.by Java agent injected: \(injectorManager.injectorPath.lastPathComponent)", type: .info)
            } else {
                appendLog("[Onyx] Warning: authlib-injector is missing; Ely.by session authentication agent was not injected.", type: .warning)
            }
        }
        
        appendLog("[Onyx] Full Java command arguments:", type: .info)
        for arg in Self.maskedArguments(args, secrets: secrets) {
            appendLog("  \(arg)", type: .info)
        }
        appendLog("", type: .info)

        let process = Process()
        process.executableURL = URL(filePath: javaPath)
        process.arguments = args
        process.currentDirectoryURL = gameDir
        
        try Task.checkCancellation()

        var env = ProcessInfo.processInfo.environment
        env["JAVA_HOME"] = URL(filePath: javaPath)
            .deletingLastPathComponent()  // bin/
            .deletingLastPathComponent()  // Home/ or root
            .path(percentEncoded: false)
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // A read can end inside a line or a UTF-8 character, so each pipe gets a buffer that hands out whole lines
        let stdoutLines = GameOutputLineBuffer()
        let stderrLines = GameOutputLineBuffer()
        // Tokens are masked and the hooks see each line on the reader thread. The main actor only gets one finished
        // batch per read.
        let stdoutProcessor = GameOutputProcessor(secrets: secretsToRedact.values.flatMap { $0 }, isStderr: false, hooks: hooks)
        let stderrProcessor = GameOutputProcessor(secrets: stdoutProcessor.secrets, isStderr: true, hooks: hooks)
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = stdoutLines.append(data)
            guard !lines.isEmpty else { return }
            let batch = stdoutProcessor.process(lines)
            Task { @MainActor [weak self] in
                self?.appendGameOutput(batch, instanceId: instanceId)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let lines = stderrLines.append(data)
            guard !lines.isEmpty else { return }
            let batch = stderrProcessor.process(lines)
            Task { @MainActor [weak self] in
                self?.appendGameOutput(batch, instanceId: instanceId)
            }
        }

        process.terminationHandler = { [weak self] proc in
            // Clear the pipe handlers to break the retain cycles, then read what is still buffered: a crash trace
            // is usually at the very end
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            // Do not wait for the end of the pipe: a child of the game that inherited it can keep it open forever
            let stdoutTail = stdoutProcessor.process(
                stdoutLines.append(Self.drainBufferedOutput(stdoutPipe.fileHandleForReading)) + stdoutLines.flush())
            let stderrTail = stderrProcessor.process(
                stderrLines.append(Self.drainBufferedOutput(stderrPipe.fileHandleForReading)) + stderrLines.flush())

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.appendGameOutput(stdoutTail, instanceId: instanceId)
                self.appendGameOutput(stderrTail, instanceId: instanceId)

                // Compare the process, because the entry may already belong to a relaunch of the instance
                let game = self.runningGames[instanceId].flatMap { $0.process === proc ? $0 : nil }
                let wasManuallyStopped = game?.wasManuallyStopped ?? false
                if game != nil {
                    self.gameDidExit(instanceId: instanceId)
                }

                let duration = Date().timeIntervalSince(startTime)
                let code = proc.terminationStatus
                if let index = self.instanceStore.instances.firstIndex(where: { $0.id == instanceId }) {
                    var updated = self.instanceStore.instances[index]
                    updated.lastSessionTime = duration
                    updated.totalPlayTime += duration
                    updated.lastPlayedAt = Date()
                    updated.status = wasManuallyStopped || code == 0 ? .ready : .crashed
                    self.instanceStore.saveInstance(updated)
                }

                // While another launch is being prepared, the status line belongs to it
                let anotherLaunchRuns = self.isLaunching && self.activeInstanceId != instanceId
                let name = instanceName
                if wasManuallyStopped {
                    self.appendLog("[Onyx] \(name) stopped by user.", type: .info)
                    if !anotherLaunchRuns { self.launchStatus = "Game stopped" }
                } else if code == 0 {
                    self.appendLog("[Onyx] \(name) exited normally. Played for \(Int(duration))s", type: .info)
                    if !anotherLaunchRuns { self.launchStatus = "Game closed" }
                } else {
                    self.appendLog("[Onyx] \(name) crashed with exit code \(code). Played for \(Int(duration))s", type: .error)
                    if !anotherLaunchRuns { self.launchStatus = "Game crashed (exit code \(code))" }
                }

                if self.activeInstanceId == instanceId {
                    self.isLaunching = false
                    self.activeInstanceId = nil
                    self.hooks?.launchSettled()
                }

                self.hooks?.sessionEnded(GameExit(instanceId: instanceId, exitCode: code, wasManuallyStopped: wasManuallyStopped, startedAt: startTime))
            }
        }

        outputCaptures[instance.id] = GameOutputCapture(startedAt: startTime,
                                                        usedAppleSiliconLWJGL: versionDetail.appleSiliconLWJGLOverride)
        if versionDetail.appleSiliconLWJGLOverride {
            appendLog("[Onyx] Apple Silicon: \(instance.minecraftVersion) runs natively (LWJGL \(AppleSiliconLWJGL.lwjglVersion) arm64)", type: .info)
        }
        try process.run()
        let isFirstGame = runningGames.isEmpty
        let game = RunningGame(instance: instance, process: process, startedAt: startTime)
        runningGames[instance.id] = game
        primaryGameId = instance.id
        launchStatus = "Game is running"

        hooks?.gameStarted(game.launched, isFirst: isFirstGame)

        if let index = instanceStore.instances.firstIndex(where: { $0.id == instance.id }) {
            var inst = instanceStore.instances[index]
            inst.status = .running
            instanceStore.saveInstance(inst)
        }

        if appData.globalConfig.closeLauncherOnLaunch {
            if hooks?.allowsQuitting == false || directJoinServer != nil {
                // A hook or the caller of a direct join may still need the launcher, so only hide it
                NSApplication.shared.hide(nil)
            } else {
                // Once Onyx quits, the termination handler that records the session never runs
                if var inst = instanceStore.instances.first(where: { $0.id == instance.id }) {
                    inst.lastPlayedAt = Date()
                    instanceStore.saveInstance(inst)
                }
                NSApplication.shared.terminate(nil)
            }
        }

        let runningInstanceId = instance.id
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            try? await Task.sleep(for: .seconds(5.5))
            if self.activeInstanceId == runningInstanceId && self.isLaunching {
                self.isLaunching = false
                self.activeInstanceId = nil
                self.hooks?.launchSettled()
            }
        }

        launchSucceeded = true
    }

    /// Stops the instance's game, or the launch being prepared for it. Without an id it stops every game and the
    /// current launch.
    func stopGame(instanceId: UUID? = nil) {
        let cancelsLaunch = isLaunching && (instanceId == nil || activeInstanceId == instanceId)
        let targets = instanceId.map { [$0] } ?? Array(runningGames.keys)
        if cancelsLaunch || !isLaunching {
            launchStatus = "Stopping..."
        }
        appendLogs([LogLine(text: "[Onyx] Terminating game process and stopping launch...", type: .warning)])

        if cancelsLaunch {
            launchTask?.cancel()
        }

        for id in targets {
            guard let game = runningGames[id] else { continue }
            // The termination handler reads this: a stopped game is not a crash and goes back to .ready
            runningGames[id]?.wasManuallyStopped = true
            if var inst = instanceStore.instances.first(where: { $0.id == id }), inst.status == .running {
                inst.status = .stopping
                instanceStore.saveInstance(inst)
            }
            game.process.terminate()

            // A JVM with a hung render thread ignores SIGTERM and would stay "stopping" forever
            let process = game.process
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.runningGames[id]?.process === process, process.isRunning else { return }
                self.appendLogs([LogLine(text: "[Onyx] The game did not stop, killing it.", type: .warning)])
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    /// If the primary game ended, the last started of the others takes its place.
    private func gameDidExit(instanceId: UUID) {
        runningGames[instanceId] = nil
        secretsToRedact[instanceId] = nil
        if runningGames.isEmpty {
            primaryGameId = nil
        } else if primaryGameId == instanceId {
            primaryGameId = runningGames.values.max { $0.startedAt < $1.startedAt }?.instance.id
        }
        hooks?.gameStopped(instanceId, primary: primaryGame?.launched)
    }

    // MARK: - Forge

    /// The installer names the folder itself: "1.20.1-forge-47.2.0", "1.8.9-forge1.8.9-11.15.1.2318-1.8.9",
    /// "1.7.10-Forge10.13.4.1614-1.7.10" or "neoforge-21.1.77", while `loaderVersion` is "1.20.1-47.2.0" for Forge.
    /// So only the build number can be compared, without the Minecraft version around it.
    nonisolated static func isForgeFolder(_ folder: String, loaderVersion: String, minecraftVersion: String, isNeoForge: Bool) -> Bool {
        var name = folder.lowercased()
        var build = loaderVersion.lowercased()
        let minecraft = minecraftVersion.lowercased()
        guard name.contains("forge"), name.contains("neoforge") == isNeoForge else { return false }

        if !isNeoForge {
            if build.hasPrefix(minecraft + "-") { build.removeFirst(minecraft.count + 1) }
            if build.hasSuffix("-" + minecraft) { build.removeLast(minecraft.count + 1) }
            if name.hasSuffix("-" + minecraft) { name.removeLast(minecraft.count + 1) }
        }
        guard !build.isEmpty, name.hasSuffix(build) else { return false }
        // "neoforge-121.1.7" is not 21.1.7
        guard let before = name.dropLast(build.count).last else { return true }
        return !before.isNumber && before != "."
    }

    // MARK: - Log4Shell

    /// The log4j a Minecraft version ships. Nil before 1.7, which has none.
    nonisolated static func log4jVersion(of versionDetail: VersionDetail) -> String? {
        let prefix = "org.apache.logging.log4j:log4j-core:"
        return versionDetail.libraries.first { $0.name.hasPrefix(prefix) }.map { String($0.name.dropFirst(prefix.count)) }
    }

    /// The game's own console and latest.log layout, made safe for log4j before 2.10. Nil for newer ones.
    ///
    /// `%msg{nolookups}` needs log4j 2.7. The one in Minecraft 1.7 - 1.11.2 ignores it, so there a filter drops every
    /// line with a lookup in it. Mojang's config does the same, but its regex takes seconds on a long line of "${". Keep
    /// `.*?` lazy: in Java 8 a greedy one overflows the stack on a long line with emoji.
    ///
    /// Old versions also log "(Session ID is token:...)". That line is dropped too, because players post their latest.log
    /// when they ask for help.
    nonisolated static func log4jMitigationConfig(log4jVersion: String) -> (fileName: String, xml: String)? {
        func isOlder(than version: String) -> Bool {
            log4jVersion.compare(version, options: .numeric) == .orderedAscending
        }
        guard isOlder(than: "2.10") else { return nil }
        let dropsLookups = isOlder(than: "2.7")
        let lookupFilter = dropsLookups
            ? "\n" + #"                <RegexFilter regex="(?s).*?\$\{.*?" onMatch="DENY" onMismatch="NEUTRAL" />"#
            : ""
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Configuration status="WARN" packages="com.mojang.util">
            <Appenders>
                <Console name="SysOut" target="SYSTEM_OUT">
                    <PatternLayout pattern="[%d{HH:mm:ss}] [%t/%level]: %msg{nolookups}%n" />
                </Console>
                <RollingRandomAccessFile name="File" fileName="logs/latest.log" filePattern="logs/%d{yyyy-MM-dd}-%i.log.gz">
                    <PatternLayout pattern="[%d{HH:mm:ss}] [%t/%level]: %msg{nolookups}%n" />
                    <Policies>
                        <TimeBasedTriggeringPolicy />
                        <OnStartupTriggeringPolicy />
                    </Policies>
                </RollingRandomAccessFile>
            </Appenders>
            <Loggers>
                <Root level="info">
                    <filters>
                        <MarkerFilter marker="NETWORK_PACKETS" onMatch="DENY" onMismatch="NEUTRAL" />
                        <RegexFilter regex="(?s)\\(Session ID is .*?" onMatch="DENY" onMismatch="NEUTRAL" />\(lookupFilter)
                    </filters>
                    <AppenderRef ref="SysOut"/>
                    <AppenderRef ref="File"/>
                </Root>
            </Loggers>
        </Configuration>

        """
        return (dropsLookups ? "log4j2-onyx-filter.xml" : "log4j2-onyx-nolookups.xml", xml)
    }

    /// Writes the config once, and again when a new build changes it. Nil when the version needs none or the write
    /// fails: the game should still start then, just without it.
    nonisolated static func ensureLog4jMitigationConfig(log4jVersion: String, in directory: URL) -> URL? {
        guard let config = log4jMitigationConfig(log4jVersion: log4jVersion) else { return nil }
        let url = directory.appendingPathComponent(config.fileName)
        let wanted = Data(config.xml.utf8)
        do {
            if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)),
               try Data(contentsOf: url) == wanted {
                return url
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try wanted.write(to: url, options: .atomic)
            return url
        } catch {
            launchLogger.error("Could not write the log4j config: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Offline UUID

    /// Version 3 (MD5) UUID, the same one Spigot gives the player in offline mode.
    nonisolated static func offlineUUID(for nickname: String) -> String {
        let input = "OfflinePlayer:\(nickname)"
        let hash = Insecure.MD5.hash(data: Data(input.utf8))
        var bytes = Array(hash)
        bytes[6] = (bytes[6] & 0x0F) | 0x30  // version 3
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // variant 10

        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let idx = hex.index(hex.startIndex, offsetBy: 0)
        let i8 = hex.index(hex.startIndex, offsetBy: 8)
        let i12 = hex.index(hex.startIndex, offsetBy: 12)
        let i16 = hex.index(hex.startIndex, offsetBy: 16)
        let i20 = hex.index(hex.startIndex, offsetBy: 20)

        return "\(hex[idx..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
    }

    // MARK: - Options and arguments

    /// The arguments as the console may show them. Up to 1.5.2 the game takes the token with no flag in front of it, so
    /// the token is masked wherever it stands.
    nonisolated static func maskedArguments(_ args: [String], secrets: [String]) -> [String] {
        let secretFlags: Set<String> = ["--accessToken", "--token", "--password", "--session"]
        var previous = ""
        return args.map { arg in
            defer { previous = arg }
            guard !secretFlags.contains(previous) else { return "********" }
            return secrets.reduce(arg) { $0.replacingOccurrences(of: $1, with: "********") }
        }
    }

    /// Horizon reads the same options.txt keys, so it goes through here too.
    nonisolated static func patchOptionsTxt(at url: URL, fullscreen: Bool, language: AppLanguage) {
        let fm = FileManager.default
        var lines: [String] = []
        if fm.fileExists(atPath: url.path(percentEncoded: false)) {
            if let content = try? String(contentsOf: url, encoding: .utf8) {
                lines = content.components(separatedBy: .newlines)
            }
        }
        
        var newLines: [String] = []
        var foundFullscreen = false
        var foundLang = false
        var foundOverrideW = false
        var foundOverrideH = false
        
        let langValue: String
        switch language {
        case .uk: langValue = "uk_ua"
        case .de: langValue = "de_de"
        case .es: langValue = "es_es"
        case .fr: langValue = "fr_fr"
        case .pl: langValue = "pl_pl"
        case .en: langValue = "en_us"
        }
        
        // LWJGL 3 does the switch to fullscreen itself. With overrideWidth and overrideHeight at 0 it takes the
        // monitor's native resolution.
        for line in lines {
            if line.hasPrefix("fullscreen:") {
                newLines.append("fullscreen:\(fullscreen ? "true" : "false")")
                foundFullscreen = true
            } else if line.hasPrefix("overrideWidth:") {
                newLines.append("overrideWidth:0")
                foundOverrideW = true
            } else if line.hasPrefix("overrideHeight:") {
                newLines.append("overrideHeight:0")
                foundOverrideH = true
            } else if line.hasPrefix("lang:") {
                newLines.append("lang:\(langValue)")
                foundLang = true
            } else {
                if !line.isEmpty {
                    newLines.append(line)
                }
            }
        }
        
        if !foundFullscreen { newLines.append("fullscreen:\(fullscreen ? "true" : "false")") }
        if !foundOverrideW { newLines.append("overrideWidth:0") }
        if !foundOverrideH { newLines.append("overrideHeight:0") }
        if !foundLang { newLines.append("lang:\(langValue)") }
        
        let newContent = newLines.joined(separator: "\n") + "\n"
        do {
            try newContent.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            launchLogger.error("Failed to write options.txt: \(error.localizedDescription)")
        }
    }

    func buildArguments(
        instance: Instance,
        versionDetail: VersionDetail,
        gameDir: URL,
        nativesDir: URL,
        classpath: String,
        mainClass: String,
        fabricJvmArgs: [String],
        forgeJvmArgs: [String] = [],
        forgeGameArgs: [String] = [],
        isLegacyArgs: Bool = false,
        nickname: String,
        uuid: String,
        accessToken: String = "0",
        userType: String = "legacy",
        accountType: AccountType = .offline,
        useFullscreen: Bool = false,
        directJoinServer: String? = nil,
        directJoinPort: Int? = nil
    ) -> [String] {
        var args: [String] = []

        let ramMB = instance.ramMB
        args.append(contentsOf: [
            "-Xms\(max(ramMB / 4, 512))M",
            "-Xmx\(ramMB)M",
        ])
        args.append(contentsOf: Self.garbageCollectorArguments(userJvmArguments: instance.jvmArguments))

        // Only LWJGL 3 (Minecraft 1.13+) needs this flag on macOS. LWJGL 2 (1.12.2 and older) uses AWT, which breaks
        // with it: the window stays invisible.
        if Self.usesLWJGL3(mcVersion: instance.minecraftVersion) {
            args.append("-XstartOnFirstThread")
        }

        // Log4Shell (CVE-2021-44228): turns message lookups off in log4j 2.10+ (Minecraft 1.17 - 1.18). Other
        // versions ignore it.
        args.append("-Dlog4j2.formatMsgNoLookups=true")
        // 1.7 - 1.16.5 ship a log4j that ignores that switch, so they get a logging config instead. It goes before the
        // mod loader's own arguments, so a loader's config wins.
        if let log4jVersion = Self.log4jVersion(of: versionDetail),
           let config = Self.ensureLog4jMitigationConfig(log4jVersion: log4jVersion, in: appData.cacheDirectory) {
            args.append("-Dlog4j.configurationFile=\(config.path(percentEncoded: false))")
        }

        args.append("-Djava.library.path=\(nativesDir.path(percentEncoded: false))")

        args.append("-Dminecraft.launcher.brand=Onyx")
        args.append("-Dminecraft.launcher.version=1.0")

        args.append(contentsOf: instance.jvmArguments)
        
        args.append(contentsOf: fabricJvmArgs)

        let processedForgeJvmArgs = forgeJvmArgs.map { arg in
            substituteTemplates(
                arg,
                instance: instance,
                versionDetail: versionDetail,
                gameDir: gameDir,
                nativesDir: nativesDir,
                classpath: classpath,
                nickname: nickname,
                uuid: uuid,
                accessToken: accessToken,
                userType: userType
            )
        }
        args.append(contentsOf: processedForgeJvmArgs)

        if accountType == .ely,
           let injectorManager = authlibInjectorManager,
           injectorManager.isInstalled {
            let agentArg = "-javaagent:\(injectorManager.injectorPath.path(percentEncoded: false))=https://authserver.ely.by/api/authlib-injector"
            args.append(agentArg)
        }

        args.append("-cp")
        args.append(classpath)

        args.append(mainClass)

        if isLegacyArgs {
            let processedForgeGameArgs = forgeGameArgs.map { arg in
                substituteTemplates(
                    arg,
                    instance: instance,
                    versionDetail: versionDetail,
                    gameDir: gameDir,
                    nativesDir: nativesDir,
                    classpath: classpath,
                    nickname: nickname,
                    uuid: uuid,
                    accessToken: accessToken,
                    userType: userType
                )
            }
            args.append(contentsOf: processedForgeGameArgs)
        } else {
            args.append(contentsOf: [
                "--username", nickname,
                "--version", versionDetail.id,
                "--gameDir", gameDir.path(percentEncoded: false),
                "--assetsDir", appData.assetsDirectory.path(percentEncoded: false),
                "--assetIndex", versionDetail.assetIndex?.id ?? "legacy",
                "--uuid", uuid,
                "--accessToken", accessToken,
                "--userType", userType,
                "--versionType", versionDetail.type.rawValue,
            ])

            let processedForgeGameArgs = forgeGameArgs.map { arg in
                substituteTemplates(
                    arg,
                    instance: instance,
                    versionDetail: versionDetail,
                    gameDir: gameDir,
                    nativesDir: nativesDir,
                    classpath: classpath,
                    nickname: nickname,
                    uuid: uuid,
                    accessToken: accessToken,
                    userType: userType
                )
            }
            args.append(contentsOf: processedForgeGameArgs)
        }

        if useFullscreen {
            // options.txt already says fullscreen:true. Adding --width, --height or --fullscreen breaks LWJGL 3's
            // Retina scaling on macOS and shifts the mouse.
        } else if let w = instance.gameWidth, let h = instance.gameHeight, w > 0, h > 0 {
            args.append(contentsOf: ["--width", "\(w)", "--height", "\(h)"])
        }

        let serverToJoin = directJoinServer ?? instance.autoJoinServer
        let portToJoin = directJoinServer != nil ? directJoinPort : (instance.autoJoinServer != nil ? instance.autoJoinPort : nil)

        if let server = serverToJoin, !server.isEmpty {
            let v = instance.minecraftVersion
            let isModern: Bool
            let components = v.split(separator: ".").compactMap { Int($0.prefix(while: { $0.isNumber })) }
            let isOldPre16 = components.count >= 2 && components[0] == 1 && components[1] < 6

            if isOldPre16 {
                // The game has no --server and --port before 1.6
            } else {
                if let first = components.first, first >= 20 {
                    isModern = true
                } else if components.count > 1, components[1] >= 20 {
                    isModern = true
                } else if v.hasPrefix("23w") || v.hasPrefix("24w") || v.hasPrefix("25w") || v.hasPrefix("26w") {
                    isModern = true
                } else {
                    isModern = false
                }

                if isModern {
                    var serverTarget = server
                    if let port = portToJoin, port > 0 {
                        serverTarget = "\(server):\(port)"
                    }
                    args.append(contentsOf: ["--quickPlayMultiplayer", serverTarget])
                } else {
                    if let port = portToJoin, port > 0 {
                        args.append(contentsOf: ["--server", server, "--port", "\(port)"])
                    } else {
                        args.append(contentsOf: ["--server", server])
                    }
                }
            }
        }

        return args
    }

    private func shouldIncludeArgument(rules: [Rule]?) -> Bool {
        guard let rules = rules, !rules.isEmpty else {
            return true
        }
        var allowed = false
        for rule in rules {
            let ruleMatches: Bool
            if let os = rule.os {
                let nameMatches = os.name == nil || os.name == "osx" || os.name == "macos"
                let archMatches: Bool
                if let requiredArch = os.arch {
                    // Mojang writes aarch64, uname says arm64
                    let normalizedRequired = (requiredArch == "aarch64") ? "arm64" : requiredArch
                    archMatches = (normalizedRequired == Self.currentCPUArchitecture)
                } else {
                    archMatches = true
                }
                // `os.version` is a regex. Old versions pick their LWJGL build with it
                let versionMatches: Bool
                if let versionPattern = os.version, !versionPattern.isEmpty {
                    let macVersion = InstanceBuilder.currentMacOSVersion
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

    private func extractStrings(from argValue: ArgumentValue) -> [String] {
        switch argValue {
        case .string(let s):
            return [s]
        case .conditional(let cond):
            if shouldIncludeArgument(rules: cond.rules) {
                return cond.value.values
            }
            return []
        }
    }

    private func substituteTemplates(
        _ arg: String,
        instance: Instance,
        versionDetail: VersionDetail,
        gameDir: URL,
        nativesDir: URL,
        classpath: String,
        nickname: String,
        uuid: String,
        accessToken: String,
        userType: String
    ) -> String {
        var result = arg
        result = result.replacingOccurrences(of: "${version_name}", with: versionDetail.id)
        result = result.replacingOccurrences(of: "${game_directory}", with: gameDir.path(percentEncoded: false))
        result = result.replacingOccurrences(of: "${assets_root}", with: appData.assetsDirectory.path(percentEncoded: false))
        result = result.replacingOccurrences(of: "${assets_index_name}", with: versionDetail.assetIndex?.id ?? "legacy")
        result = result.replacingOccurrences(of: "${auth_uuid}", with: uuid)
        result = result.replacingOccurrences(of: "${auth_access_token}", with: accessToken)
        result = result.replacingOccurrences(of: "${user_type}", with: userType)
        result = result.replacingOccurrences(of: "${version_type}", with: versionDetail.type.rawValue)
        result = result.replacingOccurrences(of: "${natives_directory}", with: nativesDir.path(percentEncoded: false))
        result = result.replacingOccurrences(of: "${classpath}", with: classpath)
        result = result.replacingOccurrences(of: "${auth_player_name}", with: nickname)
        result = result.replacingOccurrences(of: "${user_properties}", with: "{}")
        result = result.replacingOccurrences(of: "${library_directory}", with: appData.librariesDirectory.path(percentEncoded: false))
        result = result.replacingOccurrences(of: "${classpath_separator}", with: ":")

        // ${game_assets} and ${auth_session} only appear in old versions
        let assetIndexId = versionDetail.assetIndex?.id ?? "legacy"
        let virtualAssetsDir = appData.assetsDirectory
            .appendingPathComponent("virtual")
            .appendingPathComponent(assetIndexId)
            .path(percentEncoded: false)
        result = result.replacingOccurrences(of: "${game_assets}", with: virtualAssetsDir)
        result = result.replacingOccurrences(of: "${auth_session}", with: accessToken)
        return result
    }

    // MARK: - Platform and natives

    /// "arm64" on Apple Silicon, "x86_64" on Intel.
    nonisolated static let currentCPUArchitecture: String = {
        var sysInfo = utsname()
        uname(&sysInfo)
        let machine = withUnsafeBytes(of: &sysInfo.machine) { bytes in
            bytes.bindMemory(to: CChar.self).baseAddress.flatMap { String(cString: $0) } ?? ""
        }
        return machine
    }()

    /// Minecraft moved to LWJGL 3 in 1.13 (snapshot 17w43a). 1.12.2 and older, Beta, Alpha, Classic, Infdev and
    /// Pre-classic use LWJGL 2.
    nonisolated static func usesLWJGL3(mcVersion: String) -> Bool {
        let v = mcVersion

        // Beta (b1.x), Classic (c0.x), Alpha (a1.x), Infdev (inf-*), Pre-classic (rd-*)
        let lowered = v.lowercased()
        if lowered.hasPrefix("b") || lowered.hasPrefix("c") || lowered.hasPrefix("a") ||
           lowered.hasPrefix("inf-") || lowered.hasPrefix("rd-") {
            return false
        }

        // Snapshots are "YYwNNx", like "17w43a" or "23w51a"
        if v.contains("w") {
            let parts = v.split(separator: "w")
            if let weekYear = Int(parts.first ?? "") {
                if weekYear >= 18 { return true }
                if weekYear == 17, let weekPart = parts.last {
                    let weekNum = Int(weekPart.prefix(while: { $0.isNumber })) ?? 0
                    return weekNum >= 43  // 17w43a is the first 1.13 snapshot
                }
            }
            return false
        }

        // "1.16-pre1", "1.19-rc1", "1.14 Pre-Release 1"
        if v.contains("-pre") || v.contains("-rc") || v.contains(" Pre-Release") {
            let base = v.components(separatedBy: "-").first
                        ?? v.components(separatedBy: " ").first
                        ?? v
            return Self.usesLWJGL3(mcVersion: base)
        }

        // Releases are "1.X.Y", or "2X.Y.Z" where 2X is the year
        let components = v.split(separator: ".").compactMap { Int($0.prefix(while: { $0.isNumber })) }
        guard components.count >= 2 else { return false }  // unknown format, LWJGL 2 is the safer guess

        if components[0] >= 2 { return true }
        if components[0] == 1 && components[1] >= 13 { return true }
        return false
    }

    private func extractNatives(for detail: VersionDetail, to nativesDir: URL) async throws {
        let fm = FileManager.default
        let builder = InstanceBuilder(appData: appData)
        let nativeLibs = builder.nativeLibraries(for: detail)

        // Unzipping and signing every dylib takes about a second, most of it starting processes. Skip it while the
        // folder still holds what these jars produced last time.
        let stampURL = nativesDir.appendingPathComponent(Self.nativesStampName)
        let stampKey = Self.nativesStampKey(jars: nativeLibs.map { appData.librariesDirectory.appendingPathComponent($0.path) })
        if Self.nativesAreCurrent(in: nativesDir, stampURL: stampURL, key: stampKey) {
            launchLogger.info("Natives are up to date, extraction skipped")
            return
        }

        if fm.fileExists(atPath: nativesDir.path(percentEncoded: false)) {
            try fm.removeItem(at: nativesDir)
        }
        try fm.createDirectory(at: nativesDir, withIntermediateDirectories: true)

        for artifact in nativeLibs {
            let jarPath = appData.librariesDirectory.appendingPathComponent(artifact.path)

            guard fm.fileExists(atPath: jarPath.path(percentEncoded: false)) else {
                launchLogger.warning("Native JAR not found: \(artifact.path)")
                continue
            }

            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/unzip")
            process.arguments = ["-o", "-j", jarPath.path(percentEncoded: false), "*.dylib", "*.jnilib", "-d", nativesDir.path(percentEncoded: false)]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice

            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                process.terminationHandler = { proc in
                    // unzip exits with 1 for warnings and 11 when no file matched, both are fine
                    if proc.terminationStatus == 0 || proc.terminationStatus == 1 || proc.terminationStatus == 11 {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: NSError(domain: "ExtractNatives", code: Int(proc.terminationStatus)))
                    }
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        // Gatekeeper blocks libraries with the quarantine attribute
        let xattrProcess = Process()
        xattrProcess.executableURL = URL(filePath: "/usr/bin/xattr")
        xattrProcess.arguments = ["-cr", nativesDir.path(percentEncoded: false)]
        xattrProcess.standardOutput = FileHandle.nullDevice
        xattrProcess.standardError = FileHandle.nullDevice
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                xattrProcess.terminationHandler = { _ in continuation.resume() }
                do {
                    try xattrProcess.run()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            launchLogger.warning("Failed to remove quarantine attributes: \(error.localizedDescription)")
        }

        // macOS Sonoma and Sequoia may refuse to load an unsigned library. An ad-hoc signature is enough
        do {
            let files = try fm.contentsOfDirectory(at: nativesDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for file in files {
                let ext = file.pathExtension.lowercased()
                if ext == "dylib" || ext == "jnilib" {
                    let signProcess = Process()
                    signProcess.executableURL = URL(filePath: "/usr/bin/codesign")
                    signProcess.arguments = ["-f", "-s", "-", file.path(percentEncoded: false)]
                    signProcess.standardOutput = FileHandle.nullDevice
                    signProcess.standardError = FileHandle.nullDevice

                    do {
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                            signProcess.terminationHandler = { _ in continuation.resume() }
                            do {
                                try signProcess.run()
                            } catch {
                                continuation.resume(throwing: error)
                            }
                        }
                    } catch {
                        launchLogger.warning("Failed to codesign \(file.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            launchLogger.error("Failed to enumerate native libraries for codesigning: \(error.localizedDescription)")
        }

        // Written last, so an extraction that failed or was cut short leaves no stamp and runs again
        do {
            let extracted = try fm.contentsOfDirectory(atPath: nativesDir.path(percentEncoded: false))
                .filter { !$0.hasPrefix(".") }
                .sorted()
            let stamp = ([stampKey] + extracted).joined(separator: "\n")
            try Data(stamp.utf8).write(to: stampURL, options: .atomic)
        } catch {
            launchLogger.warning("Failed to write the natives stamp: \(error.localizedDescription)")
        }
    }

    nonisolated static let nativesStampName = ".onyx-natives-stamp"

    /// Path, size and modification date of each jar, so a jar that is downloaded again changes the key.
    nonisolated static func nativesStampKey(jars: [URL]) -> String {
        let fm = FileManager.default
        let parts = jars.map { jar -> String in
            let path = jar.path(percentEncoded: false)
            do {
                let attributes = try fm.attributesOfItem(atPath: path)
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
                let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                return "\(path)|\(size)|\(Int64(modified))"
            } catch {
                return "\(path)|missing"
            }
        }
        return "v1;" + parts.sorted().joined(separator: ";")
    }

    /// True when the stamp names these jars and every file it lists is still in the folder.
    nonisolated static func nativesAreCurrent(in nativesDir: URL, stampURL: URL, key: String) -> Bool {
        let data: Data
        do {
            data = try Data(contentsOf: stampURL)
        } catch {
            return false   // first launch, or the last extraction did not finish
        }
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        guard lines.first == key else { return false }
        let fm = FileManager.default
        return lines.dropFirst().allSatisfy {
            fm.fileExists(atPath: nativesDir.appendingPathComponent($0).path(percentEncoded: false))
        }
    }

    /// `GameOutputProcessor` has already masked and scanned these lines off the main actor.
    private func appendGameOutput(_ batch: [ProcessedGameLine], instanceId: UUID) {
        guard !batch.isEmpty else { return }
        // With several games in one console, each line names its game
        let prefix = runningGames.count > 1 ? runningGames[instanceId].map { "[\($0.instance.name)] " } : nil
        var logs: [LogLine] = []
        logs.reserveCapacity(batch.count)
        for line in batch {
            // Append in place. With a local copy every append would copy the whole array
            outputCaptures[instanceId]?.append(line.text)
            if let finding = line.finding {
                hooks?.gameOutput(finding, from: instanceId)
            }
            logs.append(LogLine(text: prefix.map { $0 + line.text } ?? line.text, type: line.type))
        }
        appendLogs(logs)
    }

    func appendLauncherLog(_ text: String, type: LogType = .info) {
        let timeStr = Self.logDateFormatter.string(from: Date())
        // The queue keeps the order with game output, and the flush keeps the console under `maxLogLines`
        pendingLogs.append(LogLine(text: "[Onyx Launcher] [\(timeStr)] \(text)", type: type))
        flushPendingLogs()
    }

    private let maxLogLines = 10_000

    private func appendLogs(_ logs: [LogLine]) {
        pendingLogs.append(contentsOf: logs)

        if !isBatchingLogs {
            isBatchingLogs = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(150)) // about 6 updates a second are enough for a console
                guard let self = self else { return }
                self.flushPendingLogs()
                self.isBatchingLogs = false
            }
        }
        
        #if DEBUG
        for log in logs {
            launchLogger.debug("[Game Log] [\(log.type)] \(log.text)")
        }
        #endif
    }

    private func flushPendingLogs() {
        guard !pendingLogs.isEmpty else { return }
        logLines.append(contentsOf: pendingLogs)
        if logLines.count > maxLogLines {
            logLines.removeFirst(logLines.count - maxLogLines)
        }
        pendingLogs.removeAll()
    }

    func appendLog(_ text: String, type: LogType) {
        appendLogs([LogLine(text: text, type: type)])
    }

    private func deduplicateClasspath(_ paths: [String]) -> String {
        var artifactMap: [String: (version: String, path: String)] = [:]
        var resultPaths: [String] = []
        
        let libsDir = appData.librariesDirectory.path(percentEncoded: false)
        
        // "org/lwjgl/lwjgl" plus the classifier, so a natives jar never replaces the main one
        let getArtifactKey = { (parts: [String], version: String) -> String in
            let baseKey = parts.dropLast(2).joined(separator: "/")
            guard let filename = parts.last else { return baseKey }
            
            var classifier = ""
            if filename.contains(version) {
                let suffix = filename.components(separatedBy: version).last ?? ""
                let clean = suffix
                    .replacingOccurrences(of: ".jar", with: "")
                    .replacingOccurrences(of: ".zip", with: "")
                if clean.hasPrefix("-") {
                    classifier = String(clean.dropFirst())
                }
            }
            return classifier.isEmpty ? baseKey : "\(baseKey):\(classifier)"
        }
        
        // Highest version of each artifact
        for path in paths {
            if path.hasPrefix(libsDir) {
                let relative = String(path.dropFirst(libsDir.count + (libsDir.hasSuffix("/") ? 0 : 1)))
                let parts = relative.components(separatedBy: "/")
                if parts.count >= 3 {
                    let version = parts[parts.count - 2]
                    let artifactKey = getArtifactKey(parts, version)
                    
                    if let existing = artifactMap[artifactKey] {
                        if version.compare(existing.version, options: .numeric) == .orderedDescending {
                            artifactMap[artifactKey] = (version, path)
                        }
                    } else {
                        artifactMap[artifactKey] = (version, path)
                    }
                }
            }
        }
        
        // Keep the order in which the artifacts first appear
        var addedArtifacts = Set<String>()
        for path in paths {
            if path.hasPrefix(libsDir) {
                let relative = String(path.dropFirst(libsDir.count + (libsDir.hasSuffix("/") ? 0 : 1)))
                let parts = relative.components(separatedBy: "/")
                if parts.count >= 3 {
                    let version = parts[parts.count - 2]
                    let artifactKey = getArtifactKey(parts, version)
                    if !addedArtifacts.contains(artifactKey) {
                        if let best = artifactMap[artifactKey] {
                            resultPaths.append(best.path)
                            addedArtifacts.insert(artifactKey)
                        }
                    }
                } else {
                    resultPaths.append(path)
                }
            } else {
                resultPaths.append(path)
            }
        }
        
        return resultPaths.joined(separator: ":")
    }

    /// Reads what a pipe already holds, up to 4 MB, without waiting for its end.
    nonisolated static func drainBufferedOutput(_ handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while result.count < 4 * 1024 * 1024 {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }      // 0 = end of file, -1 = nothing buffered (EAGAIN) or an error
            result.append(contentsOf: buffer[0..<count])
        }
        return result
    }

    /// Our G1 setup, unless the user's JVM arguments pick a collector. With two the JVM refuses to start ("Multiple
    /// garbage collectors selected"), and flags copied from a forum or another launcher often set one.
    /// `UnlockExperimentalVMOptions` stays because some GC flags need it.
    nonisolated static func garbageCollectorArguments(userJvmArguments: [String]) -> [String] {
        let userPicksGC = userJvmArguments.contains { argument in
            userGCSelectors.contains(argument.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if userPicksGC {
            return ["-XX:+UnlockExperimentalVMOptions"]
        }
        return [
            "-XX:+UseG1GC",
            "-XX:+UnlockExperimentalVMOptions",
            "-XX:G1NewSizePercent=20",
            "-XX:G1ReservePercent=20",
            "-XX:MaxGCPauseMillis=50",
            "-XX:G1HeapRegionSize=16m",
        ]
    }

    /// HotSpot flags that select a collector (Java 8-25). `-Xconcgc` and `-Xincgc` are Java 8's CMS switches.
    nonisolated private static let userGCSelectors: Set<String> = [
        "-XX:+UseG1GC", "-XX:+UseZGC", "-XX:+UseShenandoahGC", "-XX:+UseParallelGC", "-XX:+UseParallelOldGC",
        "-XX:+UseSerialGC", "-XX:+UseEpsilonGC", "-XX:+UseConcMarkSweepGC", "-XX:+UseParNewGC",
        "-Xconcgc", "-Xincgc",
    ]
}

/// One line of game output, masked and ready for the console.
struct ProcessedGameLine: Sendable {
    let text: String
    let type: LogType
    /// What `LaunchHooks.scanOutput` found in the line.
    let finding: (any Sendable)?
}

/// Masks tokens, guesses the type of stderr lines and shows every line to the hooks. Runs on the pipe's reader thread.
struct GameOutputProcessor: Sendable {
    let secrets: [String]
    let isStderr: Bool
    var hooks: (any LaunchHooks)?

    func process(_ lines: [String]) -> [ProcessedGameLine] {
        lines.map(process)
    }

    func process(_ line: String) -> ProcessedGameLine {
        var text = line
        for secret in secrets where text.contains(secret) {
            text = text.replacingOccurrences(of: secret, with: "********")
        }
        let type: LogType
        if isStderr {
            type = text.contains("ERROR") || text.contains("Exception") ? .error : text.contains("WARN") ? .warning : .game
        } else {
            type = .game
        }
        return ProcessedGameLine(text: text, type: type, finding: hooks?.scanOutput(text))
    }
}

/// Cuts a child process's output into whole lines. A read can end inside a line or a multi-byte UTF-8 character, and
/// the unfinished part waits for the next read. Called from the pipe's reader thread.
final class GameOutputLineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()
    /// Longer lines come out in pieces, so a runaway line cannot grow the buffer forever.
    private static let maxLineBytes = 64 * 1024

    func append(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let lineData = pending[pending.startIndex..<newline]
            lines.append(Self.decode(lineData))
            pending.removeSubrange(pending.startIndex...newline)
        }
        if pending.count > Self.maxLineBytes {
            lines.append(Self.decode(pending))
            pending.removeAll()
        }
        return lines
    }

    /// The last line may have no newline. Call this once the process has exited.
    func flush() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else { return [] }
        let line = Self.decode(pending)
        pending.removeAll()
        return [line]
    }

    private static func decode(_ data: Data) -> String {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasSuffix("\r") {
            text.removeLast()
        }
        return text
    }
}

struct GameExit: Sendable {
    let instanceId: UUID
    let exitCode: Int32
    let wasManuallyStopped: Bool
    let startedAt: Date
}

/// The start and the end of a session's output. The middle of a long session is dropped.
struct GameOutputCapture: Sendable {
    static let headLimit = 1500
    static let tailLimit = 3000

    let startedAt: Date
    /// True when 1.14-1.18.2 ran natively on Apple Silicon with a newer LWJGL, see `AppleSiliconLWJGL`.
    let usedAppleSiliconLWJGL: Bool
    private var head: [String] = []
    private var tail: [String] = []
    private var skippedLines = false

    init(startedAt: Date, usedAppleSiliconLWJGL: Bool = false) {
        self.startedAt = startedAt
        self.usedAppleSiliconLWJGL = usedAppleSiliconLWJGL
    }

    mutating func append(_ line: String) {
        if head.count < Self.headLimit {
            head.append(line)
            return
        }
        tail.append(line)
        // Trim in batches: dropping one line per append would copy the array every time
        if tail.count > Self.tailLimit * 2 {
            tail.removeFirst(tail.count - Self.tailLimit)
            skippedLines = true
        }
    }

    var text: String {
        let end = tail.suffix(Self.tailLimit)
        let skipped = skippedLines || tail.count > Self.tailLimit
        return (head + (skipped ? ["[…]"] : []) + end).joined(separator: "\n")
    }
}

/// Thrown when Horizon or the instance itself is already running.
struct LaunchBlockedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
