import XCTest
@testable import OnyxCore

@MainActor
final class GameGPUTests: XCTestCase {

    private var memoryFile: URL?

    override func setUp() async throws {
        memoryFile = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-game-gpu-\(UUID().uuidString).json")
    }

    override func tearDown() async throws {
        if let memoryFile, FileManager.default.fileExists(atPath: memoryFile.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: memoryFile)
        }
    }

    /// What `ONYX_GAME_GPU` looks like.
    private static let nvidiaJSON = #"""
    {"env":[["__GLX_VENDOR_LIBRARY_NAME","nvidia"],["__NV_PRIME_RENDER_OFFLOAD","1"],["__VK_LAYER_NV_optimus","NVIDIA_only"]],"line":"GM108M [GeForce 930MX] (discrete, from switcheroo-control)","reason":"switcheroo","key":"GM108M [GeForce 930MX]|Intel® UHD Graphics 620 (Kabylake GT2)","forced":false}
    """#

    private func decision(forced: Bool = false) throws -> GameGPUDecision {
        var decision = try XCTUnwrap(GameGPU.decision(fromEnvironment: [GameGPU.environmentKey: Self.nvidiaJSON]))
        decision.forced = forced
        return decision
    }

    private let glFailure = """
    [12:00:01] [Render thread/INFO]: Backend library: LWJGL version 3.3.3 build 5
    [12:00:01] [Render thread/ERROR]: GLFW error 65543: GLX: Failed to create context: GLXBadFBConfig
    java.lang.IllegalStateException: GLFW error before init: [0x10008]Failed to create the OpenGL context
    """

    func testDecisionFromTheEnvironment() throws {
        let decision = try decision()
        XCTAssertEqual(decision.variables, ["__GLX_VENDOR_LIBRARY_NAME": "nvidia", "__NV_PRIME_RENDER_OFFLOAD": "1",
                                            "__VK_LAYER_NV_optimus": "NVIDIA_only"])
        XCTAssertNil(GameGPU.decision(fromEnvironment: [:]))
        // Only names that select a GPU may reach java
        var hostile = decision
        hostile.env.append(["LD_PRELOAD", "/tmp/evil.so"])
        hostile.env.append(["DRI_PRIME", "1"])
        XCTAssertNil(hostile.variables["LD_PRELOAD"])
        XCTAssertEqual(hostile.variables["DRI_PRIME"], "1")
        XCTAssertNil(GameGPU.decision(fromEnvironment: [GameGPU.environmentKey: "not json"]))
    }

    func testLaunchGetsTheVariablesAndTheLine() throws {
        let gpu = GameGPU(decision: try decision(), memoryFile: memoryFile)
        let choice = gpu.choice(forLaunchOf: UUID())
        XCTAssertEqual(choice.variables.count, 3)
        XCTAssertEqual(choice.line, "GM108M [GeForce 930MX] (discrete, from switcheroo-control)")

        let none = GameGPU(decision: nil, memoryFile: memoryFile).choice(forLaunchOf: UUID())
        XCTAssertTrue(none.variables.isEmpty)
        XCTAssertEqual(none.line, "default (GPUs unknown)")
    }

    func testGLContextFailureRelaunchesOnceWithoutTheVariablesAndIsRemembered() throws {
        let gpu = GameGPU(decision: try decision(), memoryFile: memoryFile)
        let id = UUID()
        let start = Date()
        _ = gpu.choice(forLaunchOf: id)
        XCTAssertTrue(gpu.gameEnded(instanceId: id, exitCode: 1, wasManuallyStopped: false, startedAt: start,
                                    endedAt: start.addingTimeInterval(6), output: glFailure))
        let relaunch = gpu.choice(forLaunchOf: id)
        XCTAssertTrue(relaunch.variables.isEmpty)
        XCTAssertTrue(relaunch.line.contains("without the discrete GPU"))
        // This launch had no variables, so its failure has another cause
        XCTAssertFalse(gpu.gameEnded(instanceId: id, exitCode: 1, wasManuallyStopped: false, startedAt: start,
                                     endedAt: start.addingTimeInterval(6), output: glFailure))

        // The failure is read back from the file
        let restarted = GameGPU(decision: try decision(), memoryFile: memoryFile)
        XCTAssertTrue(restarted.choice(forLaunchOf: UUID()).variables.isEmpty)
        // `forced` tries again anyway, and other hardware or another driver is a new key
        XCTAssertFalse(GameGPU(decision: try decision(forced: true), memoryFile: memoryFile)
            .choice(forLaunchOf: UUID()).variables.isEmpty)
        var other = try decision()
        other.key = "Navi 23|Renoir"
        XCTAssertFalse(GameGPU(decision: other, memoryFile: memoryFile).choice(forLaunchOf: UUID()).variables.isEmpty)
    }

    func testOtherEndsAreNotTheGPU() throws {
        let gpu = GameGPU(decision: try decision(), memoryFile: memoryFile)
        let start = Date()
        for (code, stopped, seconds, output) in [
            (Int32(0), false, 5.0, glFailure),                  // normal exit
            (Int32(1), true, 5.0, glFailure),                   // stopped by the user
            (Int32(1), false, 120.0, glFailure),                // late: not the GPU choice
            (Int32(1), false, 5.0, "java.lang.NullPointerException"), // another crash
        ] {
            let id = UUID()
            _ = gpu.choice(forLaunchOf: id)
            XCTAssertFalse(gpu.gameEnded(instanceId: id, exitCode: code, wasManuallyStopped: stopped, startedAt: start,
                                         endedAt: start.addingTimeInterval(seconds), output: output))
        }
        // A launch without variables is never relaunched
        let plain = GameGPU(decision: nil, memoryFile: memoryFile)
        let id = UUID()
        _ = plain.choice(forLaunchOf: id)
        XCTAssertFalse(plain.gameEnded(instanceId: id, exitCode: 1, wasManuallyStopped: false, startedAt: start,
                                       endedAt: start.addingTimeInterval(5), output: glFailure))
    }

    func testGLContextFailureLines() {
        for line in [
            "[Render thread/ERROR]: GLFW error 65542: GLX: No GLXFBConfigs returned",
            "GLFW error 65543: GLX: Failed to create context: GLXBadFBConfig",
            "java.lang.IllegalStateException: Failed to create the GLFW window",
            "GLFW error before init: [0x10008]Failed to create the OpenGL context",
            "WGL: Pixel format not accelerated",
        ] {
            XCTAssertTrue(GameGPU.showsGLContextFailure(line), line)
        }
        for line in ["[Render thread/INFO]: Backend library: LWJGL version 3.3.3", "Stopping!", "GLFW error 65544: X11"] {
            XCTAssertFalse(GameGPU.showsGLContextFailure(line), line)
        }
    }
}
