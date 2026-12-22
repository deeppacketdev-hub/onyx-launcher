import XCTest
import ZIPFoundation
@testable import OnyxCore

final class ZipCompatTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: tmp)
    }

    private struct Item {
        let path: String
        let data: Data
        var type: Entry.EntryType = .file
        var permissions: UInt16 = 0o644
    }

    /// ZIPFoundation does not check the paths here, so a test can add an entry like `../evil.txt`.
    private func makeZip(_ items: [Item], name: String = "test.zip") throws -> URL {
        let url = tmp.appendingPathComponent(name)
        let archive = try Archive(url: url, accessMode: .create)
        for item in items {
            try archive.addEntry(
                with: item.path,
                type: item.type,
                uncompressedSize: Int64(item.data.count),
                permissions: item.permissions,
                compressionMethod: .deflate
            ) { position, size in
                item.data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return url
    }

    private func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    func testListEntriesAndReadEntry() throws {
        let zip = try makeZip([
            Item(path: "META-INF/", data: Data(), type: .directory, permissions: 0o755),
            Item(path: "META-INF/mods.toml", data: Data("modLoader=\"javafml\"".utf8)),
            Item(path: "pack.png", data: Data([1, 2, 3])),
        ])
        XCTAssertEqual(try ZipCompat.listEntries(in: zip), ["META-INF/", "META-INF/mods.toml", "pack.png"])
        XCTAssertEqual(try ZipCompat.readEntry("META-INF/mods.toml", in: zip), Data("modLoader=\"javafml\"".utf8))
        XCTAssertEqual(try ZipCompat.readEntry("pack.png", in: zip), Data([1, 2, 3]))
        XCTAssertNil(try ZipCompat.readEntry("missing.txt", in: zip))
        XCTAssertNil(try ZipCompat.readEntry("META-INF/", in: zip))
    }

    func testUnzipExtractsTreeOverwritesAndKeepsPermissions() throws {
        let zip = try makeZip([
            Item(path: "a/b/c.txt", data: Data("new".utf8)),
            Item(path: "run.sh", data: Data("#!/bin/sh\n".utf8), permissions: 0o755),
            Item(path: "empty/", data: Data(), type: .directory, permissions: 0o755),
        ])
        let out = tmp.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try "old".write(to: out.appendingPathComponent("a/b/c.txt"), atomically: true, encoding: .utf8)

        try ZipCompat.unzip(zip, to: out)

        XCTAssertEqual(try read(out.appendingPathComponent("a/b/c.txt")), "new")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: out.appendingPathComponent("empty").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        let attrs = try FileManager.default.attributesOfItem(atPath: out.appendingPathComponent("run.sh").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.uint16Value, 0o755)
    }

    func testZipSlipEntriesAreRejected() throws {
        for evil in ["../evil.txt", "a/../../evil.txt", "/abs/evil.txt"] {
            let zip = try makeZip([Item(path: evil, data: Data("x".utf8))], name: "evil.zip")
            let out = tmp.appendingPathComponent("out-\(UUID().uuidString)", isDirectory: true)
            XCTAssertThrowsError(try ZipCompat.unzip(zip, to: out), evil) { error in
                XCTAssertEqual(error as? ZipCompatError, .unsafeEntryPath(evil))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("evil.txt").path))
            try FileManager.default.removeItem(at: zip)
        }
    }

    func testSymlinkEntriesAreSkipped() throws {
        let zip = try makeZip([
            Item(path: "link", data: Data("/etc".utf8), type: .symlink, permissions: 0o777),
            Item(path: "ok.txt", data: Data("ok".utf8)),
        ])
        let out = tmp.appendingPathComponent("out", isDirectory: true)
        try ZipCompat.unzip(zip, to: out)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: out.appendingPathComponent("link").path))
        XCTAssertEqual(try read(out.appendingPathComponent("ok.txt")), "ok")
    }

    func testExtractEntriesMatchingAndFlatten() throws {
        let zip = try makeZip([
            Item(path: "linux/x64/liblwjgl.so", data: Data("so1".utf8)),
            Item(path: "linux/x64/libopenal.so", data: Data("so2".utf8)),
            Item(path: "macos/liblwjgl.dylib", data: Data("dy".utf8)),
            Item(path: "META-INF/MANIFEST.MF", data: Data("m".utf8)),
        ])
        let flat = tmp.appendingPathComponent("flat", isDirectory: true)
        let count = try ZipCompat.extractEntries(from: zip, matching: ["*.so", "*.jnilib"], to: flat, flatten: true)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: flat.path).sorted(),
            ["libopenal.so", "liblwjgl.so"].sorted()
        )
        XCTAssertEqual(try read(flat.appendingPathComponent("liblwjgl.so")), "so1")

        let tree = tmp.appendingPathComponent("tree", isDirectory: true)
        XCTAssertEqual(try ZipCompat.extractEntries(from: zip, matching: ["linux/*"], to: tree, flatten: false), 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.appendingPathComponent("linux/x64/liblwjgl.so").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.appendingPathComponent("macos").path))

        XCTAssertEqual(try ZipCompat.extractEntries(from: zip, matching: ["*.nothing"], to: tmp.appendingPathComponent("none"), flatten: true), 0)
    }

    func testZipDirectoryRoundTripHasNoTopLevelFolder() throws {
        let src = tmp.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("saves/w1"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("emptydir"), withIntermediateDirectories: true)
        try "A".write(to: src.appendingPathComponent("instance.json"), atomically: true, encoding: .utf8)
        try "B".write(to: src.appendingPathComponent("saves/w1/level.dat"), atomically: true, encoding: .utf8)
        try "C".write(to: src.appendingPathComponent(".hidden"), atomically: true, encoding: .utf8)

        let zip = tmp.appendingPathComponent("out.zip")
        try "stale".write(to: zip, atomically: true, encoding: .utf8)
        try ZipCompat.zipDirectory(src, to: zip)

        let entries = Set(try ZipCompat.listEntries(in: zip))
        XCTAssertTrue(entries.isSuperset(of: ["instance.json", "saves/w1/level.dat", ".hidden"]), "\(entries)")
        XCTAssertTrue(entries.contains { $0.hasPrefix("emptydir") })
        XCTAssertFalse(entries.contains { $0.hasPrefix("src/") })

        let back = tmp.appendingPathComponent("back", isDirectory: true)
        try ZipCompat.unzip(zip, to: back)
        XCTAssertEqual(try read(back.appendingPathComponent("saves/w1/level.dat")), "B")
        XCTAssertEqual(try read(back.appendingPathComponent(".hidden")), "C")
    }

    /// Otherwise an exported instance could carry files from outside its folder, like an SSH key.
    func testZipDirectoryStoresSymlinksAsLinksAndDoesNotFollowThem() throws {
        let secret = tmp.appendingPathComponent("secret", isDirectory: true)
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        try "key".write(to: secret.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)
        let src = tmp.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("saves"), withIntermediateDirectories: true)
        try "A".write(to: src.appendingPathComponent("instance.json"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: src.appendingPathComponent("saves/linkdir"), withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(
            at: src.appendingPathComponent("linkfile"), withDestinationURL: secret.appendingPathComponent("id_rsa"))

        let zip = tmp.appendingPathComponent("out.zip")
        try ZipCompat.zipDirectory(src, to: zip)

        let archive = try Archive(url: zip, accessMode: .read)
        let types = Dictionary(uniqueKeysWithValues: archive.map { ($0.path.trimmingCharacters(in: ["/"]), $0.type) })
        XCTAssertEqual(types["instance.json"], .file)
        XCTAssertEqual(types["saves/linkdir"], .symlink, "\(types)")
        XCTAssertEqual(types["linkfile"], .symlink, "\(types)")
        XCTAssertFalse(types.keys.contains { $0.contains("id_rsa") && $0 != "linkfile" }, "followed a link: \(types)")
    }

    func testNotAZipThrows() throws {
        let junk = tmp.appendingPathComponent("junk.zip")
        try Data("not a zip".utf8).write(to: junk)
        XCTAssertThrowsError(try ZipCompat.listEntries(in: junk))
        XCTAssertThrowsError(try ZipCompat.unzip(junk, to: tmp.appendingPathComponent("o")))
    }
}
