import XCTest
@testable import OnyxCore

/// This code runs for every line a game prints, so it has to stay fast.
final class GameOutputPipelineTests: XCTestCase {

    func testProcessorMasksSecretsAndGuessesStderrType() {
        let processor = GameOutputProcessor(secrets: ["supersecrettoken"], isStderr: true)
        let lines = processor.process([
            "Session ID is token:supersecrettoken",
            "[12:00:00] [main/ERROR]: boom",
            "[12:00:00] [main/WARN]: careful",
            "plain"
        ])
        XCTAssertEqual(lines.map(\.text), [
            "Session ID is token:********",
            "[12:00:00] [main/ERROR]: boom",
            "[12:00:00] [main/WARN]: careful",
            "plain"
        ])
        XCTAssertEqual(lines.map(\.type), [.game, .error, .warning, .game])
    }

    @MainActor
    func testProcessorHandsMaskedLinesToTheHooks() {
        final class Hooks: LaunchHooks {
            nonisolated func scanOutput(_ line: String) -> (any Sendable)? {
                line.contains("token") ? line : nil
            }
        }
        let processor = GameOutputProcessor(secrets: ["supersecrettoken"], isStderr: false, hooks: Hooks())
        XCTAssertEqual(processor.process("token:supersecrettoken").finding as? String, "token:********")
        XCTAssertNil(processor.process("plain").finding)
        XCTAssertNil(GameOutputProcessor(secrets: [], isStderr: false).process("token").finding)
    }

    func testCaptureKeepsHeadAndTail() {
        var capture = GameOutputCapture(startedAt: Date())
        let total = GameOutputCapture.headLimit + GameOutputCapture.tailLimit * 3
        for index in 0..<total {
            capture.append("line \(index)")
        }
        let lines = capture.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "line 0")
        XCTAssertEqual(lines.last, "line \(total - 1)")
        XCTAssertTrue(lines.contains("[…]"))
        XCTAssertEqual(lines.count, GameOutputCapture.headLimit + 1 + GameOutputCapture.tailLimit)
    }

    /// Masking and capture together, the work done for each line.
    func testPerformanceOf10kLines() {
        let lines = Self.sampleLines(count: 10_000)
        let processor = GameOutputProcessor(secrets: ["supersecrettoken"], isStderr: false)
        measure {
            var capture = GameOutputCapture(startedAt: Date())
            for line in processor.process(lines) {
                capture.append(line.text)
            }
            XCTAssertFalse(capture.text.isEmpty)
        }
    }

    static func sampleLines(count: Int) -> [String] {
        let templates = [
            "[12:34:56] [Render thread/INFO]: Loaded 1234 recipes",
            "[12:34:56] [Worker-Main-12/INFO]: Preparing spawn area: 42%",
            "[12:34:57] [Server thread/INFO]: Steve joined the game",
            "[12:34:57] [Render thread/WARN]: Missing sound for event: minecraft:item.goat_horn.play",
            "[12:34:58] [modloading-worker-0/INFO]: Forge mod loading, version 40.2.0, for MC 1.18.2 with MCP 20220404.173914",
            "[12:34:58] [Render thread/INFO]: [CHAT] <Alex> meet me at 1200 64 -3400",
            "[12:34:59] [Render thread/INFO]: Сервер: Гравець Стів увійшов у гру",
            "[12:35:00] [Render thread/INFO]: Reloading ResourceManager: Default, Mod Resources"
        ]
        return (0..<count).map { templates[$0 % templates.count] }
    }
}
