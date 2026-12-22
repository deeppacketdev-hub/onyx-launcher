import XCTest
@testable import OnyxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@MainActor
final class ElyAccountTests: XCTestCase {

    private var tempDir: URL?
    private var previousKeyring: String?
    private var appDataManager: AppDataManager?
    private var accountManager: AccountManager?

    override func setUp() async throws {
        // No `super.setUp()`: in swift-corelibs-xctest it is empty and not @MainActor, so calling it from this class is
        // an error in Swift 6. The same goes for `super.tearDown()`
        let createdDir = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxElyTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: createdDir, withIntermediateDirectories: true)
        self.tempDir = createdDir
        setenv("ONYX_DIR_NAME", createdDir.lastPathComponent, 1)
        // Keeps the test away from the real keyring of the person who runs it
        previousKeyring = ProcessInfo.processInfo.environment["ONYX_KEYRING"]
        setenv("ONYX_KEYRING", "file", 1)
        let appData = AppDataManager()
        self.appDataManager = appData
        self.accountManager = AccountManager(appData: appData)
    }

    override func tearDown() async throws {
        // ONYX_DIR_NAME is a folder in the real data directory of the user, not in the temp directory
        if let appDataDirectory = appDataManager?.baseDirectory {
            do {
                try FileManager.default.removeItem(at: appDataDirectory)
            } catch CocoaError.fileNoSuchFile {
                // nothing was created
            } catch {
                XCTFail("could not remove \(appDataDirectory.path): \(error)")
            }
        }
        unsetenv("ONYX_DIR_NAME")
        if let previousKeyring { setenv("ONYX_KEYRING", previousKeyring, 1) } else { unsetenv("ONYX_KEYRING") }
        if let dir = tempDir, FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                // a leftover temp directory does no harm
            }
        }
        accountManager = nil
        appDataManager = nil
        tempDir = nil
    }

    func testElyAuthURLStructure() {
        guard let accountManager else {
            XCTFail("AccountManager must be initialized")
            return
        }

        guard let authURL = accountManager.getElyAuthURL() else {
            XCTFail("getElyAuthURL() must not return nil")
            return
        }

        XCTAssertEqual(authURL.scheme, "https")
        XCTAssertEqual(authURL.host, "account.ely.by")
        XCTAssertEqual(authURL.path, "/oauth2/v1")

        guard let components = URLComponents(url: authURL, resolvingAgainstBaseURL: false) else {
            XCTFail("Invalid URL components")
            return
        }

        let queryItems = components.queryItems ?? []
        let clientId = queryItems.first(where: { $0.name == "client_id" })?.value
        let responseType = queryItems.first(where: { $0.name == "response_type" })?.value
        let redirectUri = queryItems.first(where: { $0.name == "redirect_uri" })?.value
        let scope = queryItems.first(where: { $0.name == "scope" })?.value
        let prompt = queryItems.first(where: { $0.name == "prompt" })?.value
        let codeChallenge = queryItems.first(where: { $0.name == "code_challenge" })?.value
        let codeChallengeMethod = queryItems.first(where: { $0.name == "code_challenge_method" })?.value

        XCTAssertEqual(clientId, ServiceKeys.elyClientId)
        XCTAssertEqual(responseType, "code")
        XCTAssertEqual(redirectUri, "http://localhost:25585")
        XCTAssertEqual(scope, "account_info minecraft_server_session offline_access")
        XCTAssertEqual(prompt, "select_account")
        XCTAssertNotNil(codeChallenge)
        XCTAssertFalse(codeChallenge?.isEmpty ?? true)
        XCTAssertEqual(codeChallengeMethod, "S256")
    }

    func testGetElyAuthURLDoesNotMutateState() {
        guard let accountManager else {
            XCTFail("AccountManager must be initialized")
            return
        }

        accountManager.authError = "Existing error"
        accountManager.isAuthenticating = true

        _ = accountManager.getElyAuthURL()

        // Asking for the URL again must not clear an error the player has not seen yet
        XCTAssertEqual(accountManager.authError, "Existing error")
        XCTAssertTrue(accountManager.isAuthenticating)
    }

    func testCancelElyAuthResetsState() {
        guard let accountManager else {
            XCTFail("AccountManager must be initialized")
            return
        }

        accountManager.isAuthenticating = true
        accountManager.authError = "Some error"

        accountManager.cancelElyAuth()

        XCTAssertFalse(accountManager.isAuthenticating)
        XCTAssertNil(accountManager.authError)
    }

    func testAccountTypeElyProperties() {
        let elyAccount = Account(
            type: .ely,
            username: "EnderPlayer",
            uuid: "00000000-0000-0000-0000-000000000001",
            accessToken: "ely_access_token",
            refreshToken: "ely_refresh_token"
        )

        XCTAssertEqual(elyAccount.type, .ely)
        XCTAssertEqual(elyAccount.username, "EnderPlayer")
        XCTAssertEqual(elyAccount.uuid, "00000000-0000-0000-0000-000000000001")
        XCTAssertEqual(elyAccount.accessToken, "ely_access_token")
        XCTAssertEqual(elyAccount.refreshToken, "ely_refresh_token")
    }

    func testRemovingAnAccountTellsTheHooks() throws {
        final class Hooks: AccountHooks {
            var removed: [UUID] = []
            func accountRemoved(_ account: Account) { removed.append(account.id) }
        }
        let accountManager = try XCTUnwrap(accountManager)
        try XCTUnwrap(appDataManager).initializeDirectories()
        let hooks = Hooks()
        accountManager.hooks = hooks
        try accountManager.addOfflineAccount(username: "First_1")
        try accountManager.addOfflineAccount(username: "Second_2")
        let first = accountManager.accounts[0]

        accountManager.removeAccount(first)

        XCTAssertEqual(hooks.removed, [first.id])
        XCTAssertEqual(accountManager.activeAccount?.username, "Second_2")
    }
}
