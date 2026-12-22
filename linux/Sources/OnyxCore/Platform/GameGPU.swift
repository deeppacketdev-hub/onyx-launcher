import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// Which GPU the game should run on, for laptops with two. The program that uses this library decides, and passes it in
/// `ONYX_GAME_GPU` or to `GameGPU.update`. The variables go into the java process only.
///
/// The choice does not work with every driver, see `GameGPU.gameEnded`.
struct GameGPUDecision: Codable, Equatable, Sendable {
    /// `[name, value]` pairs
    var env: [[String]]
    var line: String
    var reason: String
    /// Stands for the GPUs and drivers of this machine. A remembered failure only counts for the same key.
    var key: String
    /// The player insists on this GPU, so use it even if it failed before.
    var forced: Bool

    /// The variables that select a GPU. All others are dropped: the decision comes from outside, and it must not put
    /// something like `LD_PRELOAD` into java's environment.
    static let allowedNames: Set<String> = [
        "DRI_PRIME", "__NV_PRIME_RENDER_OFFLOAD", "__NV_PRIME_RENDER_OFFLOAD_PROVIDER", "__GLX_VENDOR_LIBRARY_NAME",
        "__VK_LAYER_NV_optimus", "MESA_VK_DEVICE_SELECT", "VK_LOADER_DRIVERS_SELECT",
    ]

    var variables: [String: String] {
        var result: [String: String] = [:]
        for pair in env where pair.count == 2 && Self.allowedNames.contains(pair[0]) {
            result[pair[0]] = pair[1]
        }
        return result
    }
}

@MainActor
final class GameGPU {
    nonisolated private static let logger = Logger(subsystem: "com.onyx.launcher", category: "GameGPU")
    nonisolated static let environmentKey = "ONYX_GAME_GPU"
    /// A GL context that fails later than this after the start has some other cause.
    nonisolated static let failureWindow: TimeInterval = 30

    private(set) var decision: GameGPUDecision?
    private var failedKeys: Set<String>
    private let memoryFile: URL?
    /// Instances whose last launch got the variables
    private var launchedWithGPU: Set<UUID> = []
    /// Instances whose next launch goes without them, because the last one failed
    private var withoutGPU: Set<UUID> = []

    struct LaunchChoice: Equatable {
        let variables: [String: String]
        let line: String
    }

    init(decision: GameGPUDecision?, memoryFile: URL?) {
        self.decision = decision
        self.memoryFile = memoryFile
        failedKeys = Self.loadFailedKeys(memoryFile)
    }

    nonisolated static func decision(fromEnvironment environment: [String: String]) -> GameGPUDecision? {
        guard let raw = environment[environmentKey], !raw.isEmpty else { return nil }
        do {
            return try JSONDecoder().decode(GameGPUDecision.self, from: Data(raw.utf8))
        } catch {
            logger.error("ONYX_GAME_GPU is not a GPU decision: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func update(_ decision: GameGPUDecision) {
        self.decision = decision
    }

    /// Call this once per launch: it also records whether the instance got the variables.
    func choice(forLaunchOf instanceId: UUID) -> LaunchChoice {
        launchedWithGPU.remove(instanceId)
        if withoutGPU.remove(instanceId) != nil {
            return LaunchChoice(variables: [:], line: "default (started again without the discrete GPU)")
        }
        guard let decision else { return LaunchChoice(variables: [:], line: "default (GPUs unknown)") }
        let variables = decision.variables
        guard !variables.isEmpty else { return LaunchChoice(variables: [:], line: decision.line) }
        if failedKeys.contains(decision.key) && !decision.forced {
            return LaunchChoice(variables: [:], line: "default (the discrete GPU failed on this machine before; set \"Use discrete GPU\" to On to retry)")
        }
        launchedWithGPU.insert(instanceId)
        return LaunchChoice(variables: variables, line: decision.line)
    }

    /// True when the game could not create its OpenGL context on the discrete GPU. The caller should start it again:
    /// the next `choice` has no variables. Later launches skip that GPU too, unless the decision is `forced`.
    func gameEnded(instanceId: UUID, exitCode: Int32, wasManuallyStopped: Bool, startedAt: Date, endedAt: Date,
                   output: String) -> Bool {
        guard launchedWithGPU.remove(instanceId) != nil, exitCode != 0, !wasManuallyStopped,
              endedAt.timeIntervalSince(startedAt) <= Self.failureWindow,
              Self.showsGLContextFailure(output), let key = decision?.key else { return false }
        failedKeys.insert(key)
        saveFailedKeys()
        withoutGPU.insert(instanceId)
        Self.logger.error("The game could not create its OpenGL context on the discrete GPU; relaunching without it")
        return true
    }

    /// What GLFW and LWJGL print when there is no GL context. Usual causes: a Flatpak without the matching
    /// `org.freedesktop.Platform.GL.nvidia-*`, an old NVIDIA driver, a broken PRIME setup.
    nonisolated static func showsGLContextFailure(_ output: String) -> Bool {
        let markers = [
            "Failed to create the OpenGL context",
            "Failed to create the GLFW window",
            "No GLXFBConfigs returned",
            "GLXBadFBConfig",
            "Pixel format not accelerated",
            "GLFW error 65542",
            "GLFW error 65543",
            "GLFW error: 65542",
            "GLFW error: 65543",
        ]
        return markers.contains { output.containsBytes($0) }
    }

    // MARK: - Memory

    private struct Memory: Codable {
        var failedKeys: [String]
    }

    private static func loadFailedKeys(_ file: URL?) -> Set<String> {
        guard let file, FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) else { return [] }
        do {
            return Set(try JSONDecoder().decode(Memory.self, from: Data(contentsOf: file)).failedKeys)
        } catch {
            logger.error("Could not read \(file.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    private func saveFailedKeys() {
        guard let memoryFile else { return }
        do {
            let data = try JSONEncoder().encode(Memory(failedKeys: failedKeys.sorted()))
            try data.write(to: memoryFile, options: .atomic)
        } catch {
            Self.logger.error("Could not save \(memoryFile.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
