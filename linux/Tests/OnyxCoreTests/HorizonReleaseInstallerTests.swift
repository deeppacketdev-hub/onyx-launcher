#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import OnyxCore

final class HorizonReleaseInstallerTests: XCTestCase {

    // The real SHA256SUMS and SHA256SUMS.sig of Horizon v0.2.94
    private let sums = Data((
        "5aa9ffa1a90335ab1d3e7ba871c43b29db34d20428f90b12bc99e37d4707056f  horizon-linux-x86_64.tar.gz\n" +
        "a258d2a2931acb620cadbb756d4e0f1152ea37d651ee86757699ab59f242a572  horizon-windows-x64.zip\n" +
        "948e07ae6d87e58df63b8226a6df766a0c16c6e91efd5a43f6210446279a13d1  horizon-macos-arm64.zip\n" +
        "39beb6279be35bb135b554fef5135fee616dcefcd4d90ac9170e1c55b29b9dee  horizon-server-linux-x86_64.tar.gz\n"
    ).utf8)

    private let signature = Data(
        "gaVfregbOTJK5c5D/+Z597V09qkl4eMG1ykH4P8YOyUddd5VhyXOgjekolOmLGIa0wPP/HuewWjyu1eS9W5qCw==\n".utf8
    )

    // The real SHA256SUMS and signatures of the Nightly of 2026-11-22, commit f1bb66f
    private let nightlyVersion = "nightly-2026-11-22-f1bb66f"

    private let nightlySums = Data([
        "55b17afb54469b2075951b6085d99e8410319af52eb7426c141decb8d168cf7b  horizon-linux-x86_64.tar.gz\n",
        "479c3b70c2a7f2b83b86489d6686d6ce5a9dad7334ac3349eb383c6d637adfe5  horizon-windows-x64.zip\n",
        "2083db3d1c0e7589521e949f0360f9d5a34bf82a5f66bfc69c6fa3f58d880a02  horizon-windows-arm64.zip\n",
        "948dcbf83d45fe44970b557f253f90899d8748b27e0cdde77c745249a6b2f6a5  horizon-linux-musl-x86_64.tar.gz\n",
        "654784fb2bf234d8c1889fc06fae6ce8792b6476d726ca5acc36e66023fb12c3  horizon-macos-arm64.zip\n",
        "9d18bb5e42b4e563d6b3782217a10b06b05bbfa5e9d914adf26986bcd1ac6668  horizon-macos-x64.zip\n",
        "bb09073e56eea47936c796680e7743d804ca64add5355c61721fd9579b4bfa1d  horizon-server-linux-x86_64.tar.gz\n",
        "6df3e9ee34c4e651568be7d2cb2df193122b19b4083fcda391fe5ab7d5f0b719  horizon-source.tar.gz\n",
        "b3ba960024ca0961a1b288d8437507957336bc78afc74dbff5c0eb99b468bb09  sdk.json\n",
    ].joined().utf8)

    /// SHA256SUMS.v2.sig, signed for the build's own version.
    private let nightlyV2Signature = Data(
        "JcQxREdQxl8fkQEaai09rfc7EfSewDzUp+yUjHjSPQcHGHDSdEfk17VuZnzT0mSQyoGzRRhKmJARXkm/DJllCg==\n".utf8
    )

    /// SHA256SUMS.sig, signed only for the channel ("nightly").
    private let nightlyChannelSignature = Data(
        "3OXJqDR8NjKNrzbDdC1zlpeD8BklokGRdjKaPeEtyti4ajLIlP14JDHrXS1xXezk/FASm54oGyNKRfzm3gf3Dw==\n".utf8
    )

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxHorizonTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, FileManager.default.fileExists(atPath: root.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    // MARK: - Signature

    func testFixtureIsByteExact() {
        XCTAssertEqual(sums.count, 375)
    }

    func testValidSignatureForItsTag() {
        XCTAssertTrue(HorizonReleaseInstaller.verifySignature(checksums: sums, signatures: signature, tag: "v0.2.94"))
    }

    func testSignatureIsBoundToTheTag() {
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: sums, signatures: signature, tag: "v0.2.93"))
    }

    func testNightlyFixtureIsByteExact() {
        XCTAssertEqual(nightlySums.count, 817)
    }

    func testNightlyV2SignatureIsForItsOwnVersion() {
        XCTAssertTrue(HorizonReleaseInstaller.verifySignature(checksums: nightlySums, signatures: nightlyV2Signature, tag: nightlyVersion))
        // Not for the channel, nor for another build of the same day
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: nightlySums, signatures: nightlyV2Signature, tag: "nightly"))
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: nightlySums, signatures: nightlyV2Signature, tag: "nightly-2026-11-22-2b77287"))
    }

    func testNightlyChannelSignatureDoesNotPassForAVersion() {
        // Accepting the channel's signature would let an older Nightly pass for a newer one
        XCTAssertTrue(HorizonReleaseInstaller.verifySignature(checksums: nightlySums, signatures: nightlyChannelSignature, tag: "nightly"))
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: nightlySums, signatures: nightlyChannelSignature, tag: nightlyVersion))
    }

    func testTamperedChecksumsFail() {
        var tampered = sums
        tampered[0] = UInt8(ascii: "6")
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: tampered, signatures: signature, tag: "v0.2.94"))
    }

    func testAnyValidLineIsEnough() {
        let withJunk = Data("not-base64!!\n\n".utf8) + signature
        XCTAssertTrue(HorizonReleaseInstaller.verifySignature(checksums: sums, signatures: withJunk, tag: "v0.2.94"))
        XCTAssertFalse(HorizonReleaseInstaller.verifySignature(checksums: sums, signatures: Data(), tag: "v0.2.94"))
    }

    /// `verifySignature` skips a key that doesn't decode, so a typo would only show once a release is refused.
    func testEveryBuiltInKeyIsAnEd25519PublicKey() throws {
        XCTAssertEqual(HorizonReleaseInstaller.releasePublicKeys.count, 2)
        for encoded in HorizonReleaseInstaller.releasePublicKeys {
            let raw = try XCTUnwrap(Data(base64Encoded: encoded), encoded)
            XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw), encoded)
        }
    }

    // MARK: - Checksums

    func testExpectedSHA256FindsTheMacArchive() {
        XCTAssertEqual(
            HorizonReleaseInstaller.expectedSHA256(in: sums, for: "horizon-macos-arm64.zip"),
            "948e07ae6d87e58df63b8226a6df766a0c16c6e91efd5a43f6210446279a13d1"
        )
        XCTAssertNil(HorizonReleaseInstaller.expectedSHA256(in: sums, for: "horizon-macos-x86_64.zip"))
    }

    func testExpectedSHA256AcceptsBinaryMarker() {
        let binary = Data("ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef0123456789 *file.zip\n".utf8)
        XCTAssertEqual(
            HorizonReleaseInstaller.expectedSHA256(in: binary, for: "file.zip"),
            "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        )
    }

    func testSHA256OfFile() throws {
        let file = root.appendingPathComponent("abc.txt")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(
            try HorizonReleaseInstaller.sha256(ofFile: file),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    // MARK: - Nightly

    // The archive this platform doesn't use. A release always has it too.
    private static let otherArchive = HorizonReleaseInstaller.archiveName == "horizon-macos-arm64.zip"
        ? "horizon-linux-x86_64.tar.gz" : "horizon-macos-arm64.zip"

    private func asset(_ name: String) -> String {
        """
        {"name": "\(name)", "size": 100, "browser_download_url": "https://github.com/horizon-rust/horizon/releases/download/nightly/\(name)"}
        """
    }

    private func nightly(
        tag: String = "nightly",
        title: String = "Nightly 2026-11-22 · f1bb66f",
        draft: Bool = false,
        files: [String] = ["SHA256SUMS", "SHA256SUMS.sig", "SHA256SUMS.v2.sig", HorizonReleaseInstallerTests.otherArchive, HorizonReleaseInstaller.archiveName]
    ) -> Data {
        Data("""
        {"tag_name": "\(tag)", "name": "\(title)", "draft": \(draft), "prerelease": true,
         "published_at": "2026-11-22T21:01:10Z", "assets": [\(files.map(asset).joined(separator: ","))]}
        """.utf8)
    }

    func testParseNightlyInstallsAsTheVersionItsTitleNames() throws {
        let latest = try HorizonReleaseInstaller.parseNightly(nightly())
        XCTAssertEqual(latest.tag, nightlyVersion)
        XCTAssertEqual(latest.title, "Nightly 2026-11-22 · f1bb66f")
        XCTAssertEqual(latest.archiveName, HorizonReleaseInstaller.archiveName)
        XCTAssertEqual(latest.archiveSize, 100)
        XCTAssertEqual(latest.archiveURL.lastPathComponent, HorizonReleaseInstaller.archiveName)
        XCTAssertEqual(latest.checksumsURL.lastPathComponent, "SHA256SUMS")
        XCTAssertEqual(latest.signatureURL.lastPathComponent, "SHA256SUMS.v2.sig")
        XCTAssertNotNil(latest.publishedAt)
        XCTAssertTrue(HorizonReleaseInstaller.isSafeTag(latest.tag))
    }

    func testParseNightlyWithoutMacArchiveThrows() {
        let data = nightly(files: ["SHA256SUMS", "SHA256SUMS.v2.sig", Self.otherArchive])
        XCTAssertThrowsError(try HorizonReleaseInstaller.parseNightly(data)) { error in
            XCTAssertEqual(error as? HorizonError, .noMacRelease)
        }
    }

    func testParseNightlyNeedsTheVersionSignature() {
        // Nightlies from before v2 only have the channel's signature, which says nothing about the version
        let data = nightly(files: ["SHA256SUMS", "SHA256SUMS.sig", HorizonReleaseInstaller.archiveName])
        XCTAssertThrowsError(try HorizonReleaseInstaller.parseNightly(data)) { error in
            XCTAssertEqual(error as? HorizonError, .noMacRelease)
        }
    }

    func testParseNightlyRefusesATitleWithoutVersion() {
        for title in ["Nightly", "Horizon v0.2.97", "Snapshot 2026-11-13 · 0c02067"] {
            XCTAssertThrowsError(try HorizonReleaseInstaller.parseNightly(nightly(title: title)), title) { error in
                XCTAssertEqual(error as? HorizonError, .signatureInvalid)
            }
        }
    }

    func testParseNightlyRefusesAnotherReleaseOrGarbage() {
        let answers = [
            nightly(tag: "v0.2.97"),
            nightly(draft: true),
            Data("{\"message\": \"rate limited\"}".utf8),
            Data("[]".utf8),
        ]
        for data in answers {
            XCTAssertThrowsError(try HorizonReleaseInstaller.parseNightly(data)) { error in
                guard case .network = error as? HorizonError else { return XCTFail("expected .network, got \(error)") }
            }
        }
    }

    func testNightlyVersionFromTitle() {
        XCTAssertEqual(HorizonReleaseInstaller.nightlyVersion(fromTitle: "Nightly 2026-11-22 · f1bb66f"), nightlyVersion)
        XCTAssertEqual(
            HorizonReleaseInstaller.nightlyVersion(fromTitle: "Nightly 2026-11-22 · f1bb66f353cf67f2aa4665293fc75c8d91186fc7"),
            "nightly-2026-11-22-f1bb66f353cf67f2aa4665293fc75c8d91186fc7"
        )
        for title in [
            "Nightly 2026-11-22 · F1BB66F",          // uppercase
            "Nightly 2026-11-22 · f1bb66",           // too short
            "Nightly 2026-1-22 · f1bb66f",           // not a date
            "Nightly 2026-11-22 · f1bb66f (rebuilt)",
            "Nightly 2026-11-22 · ../../etc",
            "Nightly 2026-11-22 - f1bb66f",
            "nightly 2026-11-22 · f1bb66f",
            "Nightly · f1bb66f",                     // the separator overlaps the prefix
            "Nightly  · f1bb66f",
            "Nightly ",
        ] {
            XCTAssertNil(HorizonReleaseInstaller.nightlyVersion(fromTitle: title), title)
        }
    }

    func testUnsafeTagsAreRejected() {
        XCTAssertTrue(HorizonReleaseInstaller.isSafeTag("v0.2.94"))
        XCTAssertTrue(HorizonReleaseInstaller.isSafeTag("nightly-2026-11-22-f1bb66f"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("v../../etc"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("v0/2"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("launcher@0.2.21"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("v"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("nightly"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("nightly-"))
        XCTAssertFalse(HorizonReleaseInstaller.isSafeTag("nightly-../x"))
    }

    // MARK: - Installed releases

    private func makeRelease(_ installer: HorizonReleaseInstaller, _ tag: String, complete: Bool) throws {
        let dir = installer.paths.release(tag)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if complete {
            try Data().write(to: dir.appendingPathComponent(HorizonReleaseInstaller.completeMarkerName))
        }
    }

    func testInstalledTagsWithoutReleasesFolder() throws {
        let installer = HorizonReleaseInstaller(paths: HorizonPaths(baseDirectory: root))
        XCTAssertEqual(try installer.installedTags(), [])
    }

    func testInstalledTagsOnlyListsCompleteReleases() throws {
        let installer = HorizonReleaseInstaller(paths: HorizonPaths(baseDirectory: root))
        try makeRelease(installer, "v0.2.93", complete: true)
        try makeRelease(installer, "v0.2.94", complete: true)
        try makeRelease(installer, "v0.2.95", complete: false)
        XCTAssertEqual(try installer.installedTags(), ["v0.2.93", "v0.2.94"])
    }

    func testPruneKeepsOnlyRequestedReleases() throws {
        let installer = HorizonReleaseInstaller(paths: HorizonPaths(baseDirectory: root))
        try makeRelease(installer, "v0.2.92", complete: true)
        try makeRelease(installer, "v0.2.93", complete: true)
        try makeRelease(installer, "v0.2.94", complete: true)
        try makeRelease(installer, "v0.2.95", complete: false)

        try installer.prune(keeping: ["v0.2.93", "v0.2.94"])

        let left = try FileManager.default.contentsOfDirectory(atPath: installer.paths.releases.path(percentEncoded: false))
        XCTAssertEqual(left.sorted(), ["v0.2.93", "v0.2.94"])
    }

    func testPruneWithoutReleasesFolderDoesNothing() throws {
        let installer = HorizonReleaseInstaller(paths: HorizonPaths(baseDirectory: root))
        XCTAssertNoThrow(try installer.prune(keeping: []))
    }

    // MARK: - Linux

    func testTheLinuxArchiveIsTheX86Tarball() {
        #if os(Linux)
        XCTAssertEqual(HorizonReleaseInstaller.archiveName, "horizon-linux-x86_64.tar.gz")
        XCTAssertEqual(HorizonReleaseInstaller.archiveFolder, "horizon-linux-x86_64")
        #else
        XCTAssertEqual(HorizonReleaseInstaller.archiveName, "horizon-macos-arm64.zip")
        #endif
    }

    func testRecognizesTheLoadersMessages() {
        let missing = "./horizon-client: error while loading shared libraries: libasound.so.2: cannot open shared object file: No such file or directory"
        XCTAssertEqual(HorizonError.fromLoaderOutput(missing), .missingSystemLibrary("libasound.so.2"))
        XCTAssertEqual(HorizonError.fromLoaderOutput("noise\n" + missing + "\n"), .missingSystemLibrary("libasound.so.2"))
        let glibc = "./horizon-client: /lib/x86_64-linux-gnu/libc.so.6: version `GLIBC_2.39' not found (required by ./horizon-client)"
        XCTAssertEqual(HorizonError.fromLoaderOutput(glibc), .incompatibleClient)
        XCTAssertNil(HorizonError.fromLoaderOutput("Usage: horizon-client [OPTIONS]"))
        XCTAssertEqual(HorizonError.missingSystemLibrary("libudev.so.1").localizationKey, "linux.horizon_error_missing_library")
        XCTAssertEqual(HorizonError.missingSystemLibrary("libudev.so.1").detail, "libudev.so.1")
    }

    /// The real current Nightly end to end: signature, checksum, unpacking and the client's `--help`
    /// (it must list `--session-file`). Opt-in (`ONYX_NETWORK_TESTS=1`, ~33 MB), and only where Horizon runs.
    func testInstallsTheLatestRealRelease() async throws {
        guard ProcessInfo.processInfo.environment["ONYX_NETWORK_TESTS"] == "1" else {
            throw XCTSkip("Set ONYX_NETWORK_TESTS=1 to download a real Horizon release")
        }
        guard await HorizonService.isSupported else { throw XCTSkip("Horizon has no build for this platform") }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxHorizonNet_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let installer = HorizonReleaseInstaller(paths: HorizonPaths(baseDirectory: base))
        let release = try await installer.latestRelease()
        // For a system without libasound2 or libudev1: the loader's message must become the error
        if ProcessInfo.processInfo.environment["ONYX_HORIZON_EXPECT_MISSING_LIBRARY"] == "1" {
            do {
                _ = try await installer.install(release) { _ in }
                XCTFail("installed although the game's libraries are missing")
            } catch HorizonError.missingSystemLibrary(let library) {
                print("[horizon-net] \(release.tag): missing \(library), as expected")
                XCTAssertTrue(library.hasPrefix("lib") && library.contains(".so"), library)
                XCTAssertEqual(try installer.installedTags(), [], "a release that cannot start is not installed")
            }
            return
        }
        let folder = try await installer.install(release) { _ in }
        print("[horizon-net] installed \(release.tag) (\(release.archiveName)) at \(folder.path(percentEncoded: false))")
        XCTAssertEqual(try installer.installedTags(), [release.tag])
        for tool in ["horizon-client", "horizon-prepare", "research-lock.json"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(tool).path(percentEncoded: false)), tool)
        }
    }
}
