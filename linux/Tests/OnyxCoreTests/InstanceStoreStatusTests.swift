import XCTest
@testable import OnyxCore

@MainActor
final class InstanceStoreStatusTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-instance-store-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let root, FileManager.default.fileExists(atPath: root.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: root)
        }
    }

    func testStaleRunningStatusOnDiskIsResetOnLoad() throws {
        let store = InstanceStore()
        store.createInstance(Instance(name: "Crashed", minecraftVersion: "1.20.1", status: .running), at: root)

        // A new store is like a restarted launcher: it must not believe that the game still runs
        let reloaded = InstanceStore()
        reloaded.loadInstances(from: root)
        XCTAssertEqual(reloaded.instances.count, 1)
        XCTAssertEqual(reloaded.instances.first?.status, .ready)
    }

    func testReloadKeepsLiveRunningAndStoppingStatus() throws {
        let store = InstanceStore()
        store.createInstance(Instance(name: "Running", minecraftVersion: "1.20.1"), at: root)
        store.createInstance(Instance(name: "Stopping", minecraftVersion: "1.20.1"), at: root)
        store.createInstance(Instance(name: "Idle", minecraftVersion: "1.20.1"), at: root)
        XCTAssertEqual(store.instances.count, 3)

        let runningIndex = try XCTUnwrap(store.instances.firstIndex { $0.name == "Running" })
        var running = store.instances[runningIndex]
        running.status = .running
        store.saveInstance(running)
        let stoppingIndex = try XCTUnwrap(store.instances.firstIndex { $0.name == "Stopping" })
        store.instances[stoppingIndex].status = .stopping

        // This reloads everything from disk
        store.createInstance(Instance(name: "New", minecraftVersion: "1.21"), at: root)

        XCTAssertEqual(store.instances.count, 4)
        XCTAssertEqual(store.instances.first { $0.name == "Running" }?.status, .running)
        XCTAssertEqual(store.instances.first { $0.name == "Stopping" }?.status, .stopping)
        XCTAssertEqual(store.instances.first { $0.name == "Idle" }?.status, .ready)
        XCTAssertEqual(store.instances.first { $0.name == "New" }?.status, .ready)
    }

    func testInstanceJSONIsValidAfterSave() throws {
        let store = InstanceStore()
        store.createInstance(Instance(name: "Saved", minecraftVersion: "1.20.1"), at: root)
        var instance = try XCTUnwrap(store.instances.first)
        instance.ramMB = 6144
        store.saveInstance(instance)

        let file = root.appendingPathComponent(instance.directoryName).appendingPathComponent("instance.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Instance.self, from: Data(contentsOf: file))
        XCTAssertEqual(decoded.ramMB, 6144)
    }

    /// A folder copied in a file manager or restored from a backup has the same instance.json as its source, id included.
    func testCopiedFolderBecomesItsOwnInstance() throws {
        let store = InstanceStore()
        store.createInstance(Instance(name: "Cosmoplex", minecraftVersion: "1.21.8"), at: root)
        let original = try XCTUnwrap(store.instances.first)
        let fm = FileManager.default
        let copyFolder = "\(original.directoryName) copy"
        try fm.copyItem(at: root.appendingPathComponent(original.directoryName), to: root.appendingPathComponent(copyFolder))

        // The copy was played last, so it keeps the id and the original folder gets a new one
        var played = original
        played.folderName = copyFolder
        played.lastPlayedAt = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var json = try JSONSerialization.jsonObject(with: encoder.encode(played)) as? [String: Any] ?? [:]
        json["folderName"] = original.directoryName // a copied file still names the source folder
        try JSONSerialization.data(withJSONObject: json).write(to: root.appendingPathComponent(copyFolder).appendingPathComponent("instance.json"))

        let reloaded = InstanceStore()
        reloaded.loadInstances(from: root)
        XCTAssertEqual(reloaded.instances.count, 2)
        XCTAssertEqual(Set(reloaded.instances.map(\.id)).count, 2, "one id per folder")
        XCTAssertEqual(Set(reloaded.instances.map(\.directoryName)), [original.directoryName, copyFolder], "each points at its own folder")
        XCTAssertEqual(reloaded.instances.first { $0.directoryName == copyFolder }?.id, original.id, "the most recently played keeps the id")

        // The new id is saved, so the next start sees the same ones
        let again = InstanceStore()
        again.loadInstances(from: root)
        XCTAssertEqual(Set(again.instances.map(\.id)), Set(reloaded.instances.map(\.id)))
    }

    func testDuplicateKeepsEverythingButTheHistory() async throws {
        let store = InstanceStore()
        var source = Instance(name: "Cosmoplex", minecraftVersion: "1.20.1", modLoader: .forge, modLoaderVersion: "47.4.0",
                              ramMB: 6144, lastPlayedAt: Date(timeIntervalSince1970: 1_750_000_000), totalPlayTime: 600,
                              lastSessionTime: 60)
        source.installedModrinthFiles = ["AANobbMI": "sodium.jar"]
        source.installedCFMeta = ["cf-238222": ["jei.jar", "Just Enough Items", "jei.png"]]
        source.installedModpacks = [InstalledModpackMeta(
            id: "cf-1", name: "Cosmoplex", versionName: "1.2", iconUrl: "pack.png", source: "CurseForge",
            installedAt: Date(timeIntervalSince1970: 1_750_000_000), fileCount: 1, summary: "A pack", files: ["mods/jei.jar"]
        )]
        source.javaPath = "/usr/bin/java"
        source.javaMajorVersion = 17
        source.jvmArguments = ["-Xss2m"]
        source.gameWidth = 1280
        source.gameHeight = 720
        source.fullscreen = true
        source.autoJoinServer = "localhost"
        source.autoJoinPort = 25566
        source.forceRosetta = true
        source.skipsMemoryWarning = true
        store.createInstance(source, at: root)
        let original = try XCTUnwrap(store.instances.first)

        let newId = await store.duplicateInstance(original)
        let copy = try XCTUnwrap(store.instances.first { $0.id == newId })
        XCTAssertEqual(copy.installedCFMeta, source.installedCFMeta)
        XCTAssertEqual(copy.installedModpacks, source.installedModpacks)
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertNotEqual(copy.directoryName, original.directoryName)

        // A field left at its default above would pass even if the copy lost it
        var expected = original
        expected.id = copy.id
        expected.name = "Cosmoplex (Copy)"
        expected.folderName = copy.folderName
        expected.createdAt = copy.createdAt
        expected.lastPlayedAt = nil
        expected.totalPlayTime = 0
        expected.lastSessionTime = 0
        XCTAssertEqual(copy, expected)
    }

    func testDuplicateHasItsOwnIcon() async throws {
        let store = InstanceStore()
        store.createInstance(Instance(name: "Icon", minecraftVersion: "1.20.1"), at: root)
        var original = try XCTUnwrap(store.instances.first)
        let icon = root.appendingPathComponent(original.directoryName).appendingPathComponent("icon.png")
        try Data("icon".utf8).write(to: icon)
        original.customIconPath = icon.path(percentEncoded: false)
        store.saveInstance(original)

        let newId = await store.duplicateInstance(original)
        let copy = try XCTUnwrap(store.instances.first { $0.id == newId })
        try FileManager.default.removeItem(at: root.appendingPathComponent(original.directoryName))
        let copiedIcon = try XCTUnwrap(copy.customIconPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copiedIcon)), Data("icon".utf8))
    }
}
