import XCTest
@testable import OnyxCore

final class HorizonModsTests: XCTestCase {

    // MARK: - Index

    private static let sampleIndex = """
    {
      "schema": 1,
      "generated": "2026-10-28T18:00:00Z",
      "projects": [
        {"id": "zoom", "kind": "mod", "name": "Zoom", "summary": "Zoom in.", "authors": ["Horizon"],
         "license": "MIT", "source": "https://github.com/horizon-rust/horizon", "downloads": 12, "future_field": true,
         "versions": [
           {"version": "1.1.0", "game": "26.4", "api_level": 0, "capabilities": ["render"],
            "file": {"name": "zoom-1.1.0.hmod", "url": "https://example.com/zoom-1.1.0.hmod", "size": 10,
                     "sha256": "1111111111111111111111111111111111111111111111111111111111111111"}},
           {"version": "1.0.0", "game": "26.3", "api_level": 6, "capabilities": ["render", "input"],
            "file": {"name": "zoom-1.0.0.hmod", "url": "https://example.com/zoom-1.0.0.hmod", "size": 10,
                     "sha256": "2222222222222222222222222222222222222222222222222222222222222222"}},
           {"version": "0.9.0", "game": "26.3", "api_level": 2,
            "file": {"name": "zoom-0.9.0.hmod", "url": "https://example.com/zoom-0.9.0.hmod", "size": 10,
                     "sha256": "3333333333333333333333333333333333333333333333333333333333333333"}},
           {"version": "0.8.0", "game": "26.3",
            "file": {"name": "zoom-0.8.0.hmod", "url": "https://example.com/zoom-0.8.0.hmod", "size": 10,
                     "sha256": "4444444444444444444444444444444444444444444444444444444444444444"}}
         ]},
        {"id": "cozy", "kind": "modpack", "name": "Cozy", "license": "MIT", "source": "https://example.com",
         "versions": [{"version": "1.0.0", "game": "26.3",
            "file": {"name": "cozy-1.0.0.hpack", "url": "https://example.com/cozy.hpack", "size": 5,
                     "sha256": "5555555555555555555555555555555555555555555555555555555555555555"}}]},
        {"id": "veinminer", "kind": "native-mod", "name": "Veinminer", "license": "MIT", "source": "https://example.com",
         "versions": [{"version": "0.3.0", "game": "26.3",
            "file": {"name": "veinminer-0.3.0.hnmod", "url": "https://example.com/v.hnmod", "size": 5,
                     "sha256": "6666666666666666666666666666666666666666666666666666666666666666"}}]},
        {"id": "worlds", "kind": "world", "name": "A world", "license": "MIT", "source": "https://example.com",
         "versions": [{"version": "1", "game": "26.3",
            "file": {"name": "w.zip", "url": "https://example.com/w.zip", "size": 5,
                     "sha256": "7777777777777777777777777777777777777777777777777777777777777777"}}]},
        {"id": "glow", "kind": "shader", "name": "Glow", "license": "MIT", "source": "https://example.com",
         "versions": [{"version": "1.0.0", "game": "26.3",
            "file": {"name": "glow-1.0.0.hshader", "url": "https://example.com/glow.hshader", "size": 5,
                     "sha256": "8888888888888888888888888888888888888888888888888888888888888888"}}]},
        {"id": "Bad-Id", "kind": "mod", "name": "Bad", "license": "MIT", "source": "https://example.com",
         "versions": [{"version": "1", "game": "26.3",
            "file": {"name": "bad.hmod", "url": "https://example.com/bad.hmod", "size": 5,
                     "sha256": "9999999999999999999999999999999999999999999999999999999999999999"}}]}
      ],
      "revoked": []
    }
    """

    private func sample(revoked: String = "[]") throws -> HorizonModIndex {
        let text = Self.sampleIndex.replacingOccurrences(of: "\"revoked\": []", with: "\"revoked\": \(revoked)")
        return try HorizonModIndex.parse(Data(text.utf8))
    }

    func testParsesTheIndexKeepingUnknownKindsButOfferingOnlyInstallableOnes() throws {
        let index = try sample()
        XCTAssertEqual(index.projects.map(\.id), ["zoom", "cozy", "veinminer", "worlds", "glow", "Bad-Id"])
        XCTAssertEqual(index.offered.map(\.id), ["zoom", "glow"])
        XCTAssertEqual(index.project("zoom")?.versions.first?.capabilities, ["render"])
        XCTAssertNil(index.project("zoom")?.versions.last?.apiLevel)
        XCTAssertEqual(index.project("zoom")?.isOfficial, true)
        XCTAssertEqual(index.project("glow")?.offeredKind, .shader)
    }

    func testRefusesANewerSchema() {
        XCTAssertThrowsError(try HorizonModIndex.parse(Data(#"{"schema": 2, "projects": {"new": "shape"}}"#.utf8))) { error in
            XCTAssertEqual(error as? HorizonModsError, .unsupportedSchema(2))
        }
        XCTAssertThrowsError(try HorizonModIndex.parse(Data("not json".utf8))) { error in
            guard case .badIndex = error as? HorizonModsError else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Version choice

    func testPicksTheNewestVersionForTheGameTheInstalledHorizonRuns() throws {
        let index = try sample()
        let zoom = try XCTUnwrap(index.project("zoom"))
        XCTAssertEqual(index.availability(of: zoom, game: "26.3", level: 7), .installable(zoom.versions[1]))
        XCTAssertEqual(index.availability(of: zoom, game: "26.3", level: 5), .installable(zoom.versions[2]))
        // No api_level: content only, any game runs it
        XCTAssertEqual(index.availability(of: zoom, game: "26.3", level: 0), .installable(zoom.versions[3]))
        XCTAssertEqual(index.availability(of: zoom, game: "26.4", level: 0), .installable(zoom.versions[0]))
        XCTAssertEqual(index.availability(of: zoom, game: "26.2", level: 9), .noVersionForGame)
    }

    func testSaysWhenOnlyANewerHorizonRunsIt() throws {
        let index = try sample(revoked: #"[{"id": "zoom", "sha256": "4444444444444444444444444444444444444444444444444444444444444444", "reason": "bad"}]"#)
        let zoom = try XCTUnwrap(index.project("zoom"))
        XCTAssertEqual(index.availability(of: zoom, game: "26.3", level: 1), .needsNewerHorizon)
    }

    // MARK: - Revoked

    func testMatchesTakedownsByHashOrEveryVersionOfAnID() throws {
        let index = try sample(revoked: """
        [{"id": "zoom", "sha256": "2222222222222222222222222222222222222222222222222222222222222222", "reason": "Sent chat it didn't declare."},
         {"id": "glow", "reason": "Every version."}]
        """)
        XCTAssertEqual(index.revoked(id: "zoom", sha256: String(repeating: "2", count: 64))?.reason, "Sent chat it didn't declare.")
        XCTAssertNotNil(index.revoked(id: "zoom", sha256: String(repeating: "2", count: 64).uppercased()))
        XCTAssertNil(index.revoked(id: "zoom", sha256: String(repeating: "3", count: 64)))
        XCTAssertEqual(index.revoked(id: "glow", sha256: "anything")?.reason, "Every version.")

        let zoom = try XCTUnwrap(index.project("zoom"))
        // 1.0.0 was taken down, so the next one the game runs is picked
        XCTAssertEqual(index.availability(of: zoom, game: "26.3", level: 7), .installable(zoom.versions[2]))
        let glow = try XCTUnwrap(index.project("glow"))
        XCTAssertEqual(index.availability(of: glow, game: "26.3", level: 7), .takenDown(reason: "Every version."))
    }

    // MARK: - horizon-mods.txt

    func testTurnsModsOnAndOffKeepingTheOtherLines() {
        let original = "key.zoom.zoom:key.keyboard.c\nmod.minimap:true\nmod.zoom:false\n"
        let on = HorizonModList.setting(original, id: "zoom", on: true)
        XCTAssertEqual(on, "key.zoom.zoom:key.keyboard.c\nmod.minimap:true\nmod.zoom:true\n")
        XCTAssertTrue(HorizonModList.isEnabled(on, id: "zoom"))
        XCTAssertEqual(HorizonModList.setting(on, id: "zoom", on: true), on)

        let off = HorizonModList.setting(on, id: "zoom", on: false)
        XCTAssertEqual(off, "key.zoom.zoom:key.keyboard.c\nmod.minimap:true\n")
        XCTAssertFalse(HorizonModList.isEnabled(off, id: "zoom"))
        XCTAssertEqual(HorizonModList.enabledIDs(off), ["minimap"])
        XCTAssertEqual(HorizonModList.setting("", id: "zoom", on: false), "")
        XCTAssertEqual(HorizonModList.setting("", id: "zoom", on: true), "mod.zoom:true\n")
        // Another mod whose id only starts the same
        XCTAssertFalse(HorizonModList.isEnabled("mod.zoom_plus:true\n", id: "zoom"))
    }

    // MARK: - API level mark

    func testReadsTheModAPILevelFromTheGameProgram() {
        var program = Data("\u{0}\u{7F}ELF horizon-mod-api-level: horizon-mod-api-level:".utf8)
        program.append(Data("horizon-mod-api-level:0007;".utf8))
        program.append(Data("\u{0}rest".utf8))
        XCTAssertEqual(HorizonModChecks.apiLevel(inProgram: program), 7)
        XCTAssertEqual(HorizonModChecks.apiLevel(inProgram: Data("horizon-mod-api-level:0012;".utf8)), 12)
        XCTAssertNil(HorizonModChecks.apiLevel(inProgram: Data("horizon-mod-api-level:12;".utf8)))
        XCTAssertNil(HorizonModChecks.apiLevel(inProgram: Data("no mark".utf8)))
        XCTAssertNil(HorizonModChecks.apiLevel(inProgram: Data("horizon-mod-api-level:00".utf8)))
    }

    // MARK: - Names and files

    func testValidatesIDsAndFileNames() {
        XCTAssertTrue(HorizonModChecks.isValidID("coords_hud"))
        XCTAssertTrue(HorizonModChecks.isValidID(String(repeating: "a", count: 64)))
        XCTAssertFalse(HorizonModChecks.isValidID(String(repeating: "a", count: 65)))
        XCTAssertFalse(HorizonModChecks.isValidID(""))
        XCTAssertFalse(HorizonModChecks.isValidID("Bad-Id"))
        XCTAssertFalse(HorizonModChecks.isValidID("../x"))

        XCTAssertTrue(HorizonModChecks.isPlainName("zoom-1.0.0+b.hmod"))
        XCTAssertFalse(HorizonModChecks.isPlainName(".hidden.hmod"))
        XCTAssertFalse(HorizonModChecks.isPlainName("a/b.hmod"))
        XCTAssertFalse(HorizonModChecks.isPlainName("../b.hmod"))
        XCTAssertFalse(HorizonModChecks.isPlainName("a b.hmod"))
        XCTAssertFalse(HorizonModChecks.isPlainName(""))
    }

    private func file(name: String = "zoom-1.0.0.hmod", url: String = "https://example.com/zoom.hmod",
                      size: Int64 = 3, sha256: String = String(repeating: "a", count: 64), signature: String? = nil) throws -> HorizonModIndex.File {
        var fields: [String: Any] = ["name": name, "url": url, "size": size, "sha256": sha256]
        if let signature { fields["signature"] = signature }
        return try JSONDecoder().decode(HorizonModIndex.File.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func testValidatesAFileBeforeDownloadingIt() throws {
        XCTAssertNoThrow(try HorizonModChecks.validate(file: file(), kind: .mod, projectID: "zoom", key: nil))
        XCTAssertThrowsError(try HorizonModChecks.validate(file: file(url: "http://example.com/zoom.hmod"), kind: .mod, projectID: "zoom", key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .notHTTPS)
        }
        XCTAssertThrowsError(try HorizonModChecks.validate(file: file(name: "zoom.zip"), kind: .mod, projectID: "zoom", key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .invalidName)
        }
        XCTAssertThrowsError(try HorizonModChecks.validate(file: file(), kind: .mod, projectID: "Zoom", key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .invalidName)
        }
        XCTAssertThrowsError(try HorizonModChecks.validate(file: file(size: (64 << 20) + 1), kind: .mod, projectID: "zoom", key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .tooLarge)
        }
        XCTAssertThrowsError(try HorizonModChecks.validate(file: file(), kind: .mod, projectID: "zoom", key: Self.sampleKey)) {
            XCTAssertEqual($0 as? HorizonModsError, .badSignature)
        }
    }

    func testChecksADownloadAgainstItsSizeAndChecksum() throws {
        let data = Data("abc".utf8)
        let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        XCTAssertEqual(HorizonModChecks.sha256Hex(data), sha)
        XCTAssertNoThrow(try HorizonModChecks.check(data, file: file(size: 3, sha256: sha), key: nil))
        XCTAssertThrowsError(try HorizonModChecks.check(data, file: file(size: 4, sha256: sha), key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .sizeMismatch)
        }
        XCTAssertThrowsError(try HorizonModChecks.check(data, file: file(size: 3), key: nil)) {
            XCTAssertEqual($0 as? HorizonModsError, .checksumMismatch)
        }
    }

    // MARK: - Signatures

    // Horizon's own sample from crates/horizon-mod-package/tests/index, signed with minisign 0.12
    private static let sampleKey = "RWTVtuGb/GRXcBf3Re5hzM07EzoStr2sLTJjghJia0xX15ULoZRFFZDb"
    private static let otherKey = "RWSe8ZD+cTOAqNd/jnXTmDtoKp0c0HxkGMrBBWcWQeEkPmcHB+XkaE9S"
    private static let sampleSignature = """
    untrusted comment: signature from minisign secret key
    RUTVtuGb/GRXcIa5yCyCHFGFt55tj3T/FLUDv3ecNLVNNiQqQu7xyBrfc3wsvMHmudsEq6yr+QF21XN3+hnr/Ged3ULr5rv3zgE=
    trusted comment: coords_hud 0.1.0
    IESQkJdTzLOvWegcGFxOMrQbnwJp2OKSSxoCKAxdfwyRb+9atdF+Q5/OpbdYurMnrNN1X1ybb43AszPVecdiCw==

    """
    private static let sampleFile = "UEsDBBQAAAAIAAAAIQAyocUTzgAAAC8BAAAQAAAAaG9yaXpvbi1tb2QudG9tbEWQQW4CMQxF9zmF5fV0oAdgRRdcoIuqqiqTGGJpsCMnU9SevgkgsYr0/P/3jyXBDjCaearfeU0YlC482H4wUWpc4fD+huGHvYrpmG3n13mLIXGNLqU96IetDvFpm+BEUfQMpAlaZmjSo+0EiX5BFKiLXdkHGuMexqwzbK6ZnaGsrQ5+GdqYqU2wuReFLH01mEPNdr2JoJDyMmOgtWXz2vt84sFc/kzxK1CRR28MtZtvn16EtWGIVOgoizThu+3cL/DiTAknwHGT/oz9PecfUEsDBBQAAAAIAAAAIQDOM0scCgAAAAgAAAAIAAAAbW9kLndhc21jSCzOZWRgYAAAUEsBAhQDFAAAAAgAAAAhADKhxRPOAAAALwEAABAAAAAAAAAAAAAAAIABAAAAAGhvcml6b24tbW9kLnRvbWxQSwECFAMUAAAACAAAACEAzjNLHAoAAAAIAAAACAAAAAAAAAAAAAAAgAH8AAAAbW9kLndhc21QSwUGAAAAAAIAAgB0AAAALAEAAAAA"

    func testVerifiesAMinisignSignature() throws {
        let data = try XCTUnwrap(Data(base64Encoded: Self.sampleFile))
        XCTAssertEqual(data.count, 438)
        XCTAssertEqual(HorizonModChecks.sha256Hex(data), "e1135345692f6dd8fd4c51920151944b82333e17049c9bb7d756f27b8deefc53")
        XCTAssertTrue(Minisign.verify(publicKey: Self.sampleKey, signature: Self.sampleSignature, data: data))

        var tampered = data
        tampered[100] ^= 0x01
        XCTAssertFalse(Minisign.verify(publicKey: Self.sampleKey, signature: Self.sampleSignature, data: tampered))
        XCTAssertFalse(Minisign.verify(publicKey: Self.otherKey, signature: Self.sampleSignature, data: data))
        let otherComment = Self.sampleSignature.replacingOccurrences(of: "coords_hud 0.1.0", with: "coords_hud 9.9.9")
        XCTAssertFalse(Minisign.verify(publicKey: Self.sampleKey, signature: otherComment, data: data))
        XCTAssertFalse(Minisign.verify(publicKey: Self.sampleKey, signature: "garbage", data: data))

        let signed = try file(name: "coords_hud-0.1.0.hmod", size: 438,
                              sha256: "e1135345692f6dd8fd4c51920151944b82333e17049c9bb7d756f27b8deefc53",
                              signature: Self.sampleSignature)
        XCTAssertNoThrow(try HorizonModChecks.check(data, file: signed, key: Self.sampleKey))
        XCTAssertThrowsError(try HorizonModChecks.check(data, file: signed, key: Self.otherKey)) {
            XCTAssertEqual($0 as? HorizonModsError, .badSignature)
        }
    }

    func testBLAKE2bMatchesTheReferenceVectors() {
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(BLAKE2b.hash512(Data())),
                       "786a02f742015903c6c6fd852552d272912f4740e15847618a86e217f71f5419d25e1031afee585313896444934eb04b903a685b1448b755d56f701afe9be2ce")
        XCTAssertEqual(hex(BLAKE2b.hash512(Data("abc".utf8))),
                       "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923")
        // Exactly one block, and several blocks
        XCTAssertEqual(hex(BLAKE2b.hash512(Data((0..<128).map { UInt8($0) }))),
                       "2319e3789c47e2daa5fe807f61bec2a1a6537fa03f19ff32e87eecbfd64b7e0e8ccff439ac333b040f19b0c4ddd11a61e24ac1fe0f10a039806c5dcc0da3d115")
        XCTAssertEqual(hex(BLAKE2b.hash512(Data((0..<300).map { UInt8($0 % 256) }))),
                       "d9cf5983dc6b34c0fa1f0226926855ad3eccd2bcdcd8f8053b9a80664d33b5afcc32fd21c70ea14f4ef50ca97c3203c4d1803159f0e01bb6cb1d1c83db52b63c")
    }

    // MARK: - Install paths

    func testInstallPathsPerKind() {
        XCTAssertEqual(HorizonModKind.mod.relativePath(id: "zoom", fileName: "zoom-1.0.0.hmod"), "horizon-mods/zoom.hmod")
        XCTAssertEqual(HorizonModKind.resourcepack.relativePath(id: "x", fileName: "pack.zip"), "resourcepacks/pack.zip")
        XCTAssertEqual(HorizonModKind.shader.relativePath(id: "glow", fileName: "glow-1.0.0.hshader"), "shaderpacks/glow-1.0.0.hshader")
    }
}
