import XCTest
@testable import Onyx

final class ModDependencyIndexTests: XCTestCase {

    private func index(files: [String], modIds: Set<String> = [], modrinth: Set<String> = [], cf: Set<String> = []) -> InstalledModIndex {
        var index = InstalledModIndex()
        for file in files { index.insert(fileName: file) }
        index.insert(modIds: modIds)
        index.modrinthProjectIds = modrinth
        index.curseForgeKeys = cf
        return index
    }

    func testSodiumIsNotInstalledWhenOnlySodiumExtraIs() {
        let installed = index(files: ["sodium-extra-fabric-0.5.4+mc1.20.1.jar"], modIds: ["sodium-extra"])
        XCTAssertFalse(installed.containsModrinth(projectId: "AANobbMI", slug: "sodium", title: "Sodium"),
                       "substring matches must not hide a missing required dependency")
        XCTAssertTrue(installed.containsModrinth(projectId: nil, slug: "sodium-extra", title: "Sodium Extra"))
    }

    func testMatchesByProjectIdModIdAndBaseName() {
        let installed = index(
            files: ["fabric-api-0.92.0+1.20.1.jar", "appleskin-fabric-mc1.20.1-2.5.1.jar.disabled"],
            modIds: ["cloth_config"],
            modrinth: ["P7dR8mSH"],
            cf: ["cf-306612"]
        )
        XCTAssertTrue(installed.containsModrinth(projectId: "P7dR8mSH", slug: nil, title: nil))
        XCTAssertTrue(installed.containsModrinth(projectId: "other", slug: "fabric-api", title: nil), "base name of the file")
        XCTAssertTrue(installed.containsModrinth(projectId: "x", slug: "appleskin", title: nil), "disabled mods count as installed")
        XCTAssertTrue(installed.containsModrinth(projectId: "x", slug: "cloth-config", title: nil), "jar mod id, '_' == '-'")
        XCTAssertTrue(installed.containsCurseForge(modId: 306612, slug: nil, title: nil))
        XCTAssertFalse(installed.containsCurseForge(modId: 1, slug: "jei", title: "Just Enough Items"))
        XCTAssertTrue(installed.containsFile(named: "appleskin-fabric-mc1.20.1-2.5.1.jar"))
    }

    func testQuiltedFabricApiProvidesFabricApi() {
        let installed = index(files: ["qfapi-7.0.jar"], modIds: ["quilted_fabric_api"])
        XCTAssertTrue(installed.containsModrinth(projectId: "P7dR8mSH", slug: "fabric-api", title: "Fabric API"))
    }

    func testBaseNameAndSlugCandidate() {
        XCTAssertEqual(InstalledModIndex.baseName(fromFileName: "fabric-api-0.92.0+1.20.1.jar"), "fabricapi")
        XCTAssertEqual(InstalledModIndex.baseName(fromFileName: "Xaeros_Minimap_23.9.7_Fabric_1.20.jar"), "xaerosminimap")
        XCTAssertEqual(InstalledModIndex.baseName(fromFileName: "sodium-fabric-0.5.8+mc1.20.1.jar.disabled"), "sodium")
        XCTAssertEqual(InstalledModIndex.slugCandidate(fromFileName: "fabric-api-0.92.0+1.20.1.jar"), "fabric-api")
        XCTAssertEqual(InstalledModIndex.slugCandidate(fromFileName: "lithium-fabric-mc1.20.1-0.11.2.jar"), "lithium-fabric")
        XCTAssertEqual(InstalledModIndex.normalizedName("Sodium (Fabric)"), "sodium")
    }

    func testFabricModIds() {
        let json = """
        { "schemaVersion": 1, "id": "cloth-config", "provides": ["cloth_config2"], // comment
          "depends": { "minecraft": "~1.20" } }
        """
        XCTAssertEqual(ModJarMetadataExtractor.parseFabricModIds(Data(json.utf8)), ["cloth-config", "cloth-config2"])
    }

    func testQuiltModIds() {
        let json = """
        { "quilt_loader": { "id": "quilted_fabric_api", "provides": ["fabric-api", { "id": "fabric", "version": "1" }] } }
        """
        XCTAssertEqual(ModJarMetadataExtractor.parseQuiltModIds(Data(json.utf8)), ["quilted-fabric-api", "fabric-api", "fabric"])
    }

    func testModsTomlOnlyReadsModsTables() {
        let toml = """
        modLoader="javafml"
        [[mods]]
        modId="create" # main mod
        version="0.5.1"
        [[mods]]
          modId = 'flywheel'
        [[dependencies.create]]
            modId="minecraft"
            mandatory=true
        """
        XCTAssertEqual(ModJarMetadataExtractor.parseModsTomlIds(toml), ["create", "flywheel"])
    }

    func testMcmodInfo() {
        XCTAssertEqual(ModJarMetadataExtractor.parseMcmodInfoIds(Data(#"[{"modid":"jei"}]"#.utf8)), ["jei"])
        XCTAssertEqual(ModJarMetadataExtractor.parseMcmodInfoIds(Data(#"{"modList":[{"modid":"Baubles"}]}"#.utf8)), ["baubles"])
    }

    func testResolvedDependenciesDedupeByProject() {
        let a = ResolvedDependency(projectId: "P7dR8mSH", source: .modrinth, name: "Fabric API", fileUrl: "u1", fileName: "a.jar")
        let b = ResolvedDependency(projectId: "P7dR8mSH", source: .modrinth, name: "Fabric API", fileUrl: "u2", fileName: "b.jar", requiredBy: "Other")
        XCTAssertEqual(Set([a, b]).count, 1, "two mods needing the same dependency install it once")
    }
}
