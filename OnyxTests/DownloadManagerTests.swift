import XCTest
@testable import Onyx

final class DownloadManagerTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxDownloadTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private let expected = Data("{\"objects\": {\"a\": 1}}".utf8)

    private func item(writing contents: Data?, verifyExistingSHA1: Bool, size: Int? = nil) throws -> DownloadItem {
        let destination = directory.appendingPathComponent("34.json")
        if let contents {
            try contents.write(to: destination)
        }
        return DownloadItem(
            url: URL(filePath: "/dev/null"),
            destination: destination,
            expectedSHA1: DownloadManager.sha1Hash(data: expected),
            expectedSize: size ?? expected.count,
            label: "Asset Index 34",
            verifyExistingSHA1: verifyExistingSHA1
        )
    }

    /// Same size, different bytes, like an asset index that Mojang republished under the same id
    private var stale: Data { Data("{\"objects\": {\"b\": 2}}".utf8) }

    func testMissingFileIsNotValid() throws {
        XCTAssertFalse(DownloadManager.existingFileIsValid(try item(writing: nil, verifyExistingSHA1: true)))
    }

    func testSizeMatchIsEnoughByDefault() throws {
        XCTAssertEqual(stale.count, expected.count)
        XCTAssertTrue(DownloadManager.existingFileIsValid(try item(writing: stale, verifyExistingSHA1: false)))
    }

    func testStaleFileWithSameSizeIsRedownloadedWhenVerified() throws {
        XCTAssertFalse(DownloadManager.existingFileIsValid(try item(writing: stale, verifyExistingSHA1: true)))
    }

    func testCurrentFileIsKeptWhenVerified() throws {
        XCTAssertTrue(DownloadManager.existingFileIsValid(try item(writing: expected, verifyExistingSHA1: true)))
    }

    func testSizeMismatchIsNotValid() throws {
        XCTAssertFalse(DownloadManager.existingFileIsValid(try item(writing: expected, verifyExistingSHA1: false, size: 1)))
    }
}
