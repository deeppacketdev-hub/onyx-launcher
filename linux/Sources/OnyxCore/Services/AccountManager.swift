import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(Security)
import Security
#endif
#if canImport(OSLog)
import OSLog
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

private let logger = Logger(subsystem: "com.onyx.launcher", category: "AccountManager")

enum AccountError: LocalizedError {
    case invalidUsername
    case usernameTaken
    case authFailed(String)
    case noMinecraftLicense
    case noXboxAccount
    case tokenExpired
    case networkError(String)
    case keychainError(String)

    var errorDescription: String? {
        switch self {
        case .invalidUsername:
            return "Username must be 3-16 characters (a-z, A-Z, 0-9, _)"
        case .usernameTaken:
            return "An account with this username already exists"
        case .authFailed(let msg):
            return "Authentication failed: \(msg)"
        case .noMinecraftLicense:
            return "This Microsoft account does not have a Minecraft license"
        case .noXboxAccount:
            return "Microsoft account is not linked to Xbox Live"
        case .tokenExpired:
            return "Authorization expired. Please try again."
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .keychainError(let msg):
            return "Keychain error: \(msg)"
        }
    }
}

/// Lets an app built on this code react to account changes. Every method is optional.
@MainActor
protocol AccountHooks: AnyObject {
    /// The player signed in to a new account, or again to a known one.
    func accountSignedIn(_ account: Account)
    func accountRemoved(_ account: Account)
}

extension AccountHooks {
    func accountSignedIn(_ account: Account) {}
    func accountRemoved(_ account: Account) {}
}

@MainActor
@Observable
final class AccountManager {
    var accounts: [Account] = []
    var isAuthenticating = false
    var authError: String?
    /// Set when the keyring could not be read or written, so that the player can be asked to sign in again. The next
    /// save that works clears it.
    private(set) var keyringError: String?

    func recordKeyringFailure(_ message: String) {
        keyringError = message
    }

    func clearKeyringFailure() {
        if keyringError != nil { keyringError = nil }
    }
    var activeAccount: Account? {
        accounts.first { $0.isActive }
    }

    let appData: AppDataManager
    @ObservationIgnored var hooks: (any AccountHooks)?
    private let msClientId = "00000000402b5328"
    private let elyRedirectUri = "http://localhost:25585"
    private var currentElyCodeVerifier: String?

    private var accountsFile: URL {
        appData.accountsFile
    }

    /// Every request goes through it, so a test can pass a session with a stub `URLProtocol`.
    @ObservationIgnored let urlSession: URLSession

    init(appData: AppDataManager, urlSession: URLSession = .onyxSession) {
        self.appData = appData
        self.urlSession = urlSession
    }

    // MARK: - Persistence

    func loadAccounts() {
        var skippedUnreadable = false
        let fm = FileManager.default

        if fm.fileExists(atPath: accountsFile.path(percentEncoded: false)) {
            do {
                let data = try Data(contentsOf: accountsFile)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                // Entry by entry, so one account that is damaged or written by a newer build does not take the
                // others with it. The next save rewrites the file, so keep a copy first.
                let entries = try decoder.decode([LossyAccount].self, from: data)
                accounts = entries.compactMap(\.account)
                let skipped = entries.count - accounts.count
                if skipped > 0 {
                    skippedUnreadable = true
                    logger.error("[AccountManager] Skipped \(skipped) unreadable account(s)")
                    preserveUnreadableAccountsFile()
                }

                #if os(Linux)
                loadTokensFromKeyring(accountIds: accounts.map(\.id))
                #else
                for i in accounts.indices {
                    if let tokens = loadTokenFromKeychain(accountId: accounts[i].id) {
                        accounts[i].accessToken = tokens.accessToken
                        accounts[i].refreshToken = tokens.refreshToken
                    }
                }
                #endif
            } catch {
                logger.error("[AccountManager] Failed to load accounts: \(error.localizedDescription)")
                preserveUnreadableAccountsFile()
                accounts = []
            }
        }

        // Exactly one account must be active. None is left when the active one was unreadable or the file was edited
        // by hand. Fall back to the first one then.
        let activeCount = accounts.filter(\.isActive).count
        if !accounts.isEmpty && activeCount != 1 {
            let keep = accounts.firstIndex(where: \.isActive) ?? 0
            for i in accounts.indices {
                accounts[i].isActive = (i == keep)
            }
            logger.warning("[AccountManager] \(activeCount) active accounts after loading, made '\(self.accounts[keep].username)' the active one")
            // Saving now would drop a skipped entry from accounts.json, and a newer build could not read it back
            if !skippedUnreadable {
                saveAccounts()
            }
        }

        // A config from before accounts existed only has a nickname. Keep it as an offline account
        if accounts.isEmpty {
            let legacyNickname = appData.globalConfig.nickname
            if !legacyNickname.isEmpty && legacyNickname != "Player" {
                let migrated = Account(
                    type: .offline,
                    username: legacyNickname,
                    uuid: LaunchController.offlineUUID(for: legacyNickname),
                    accessToken: "0",
                    isActive: true,
                    addedAt: Date()
                )
                accounts = [migrated]
                saveAccounts()
                logger.info("[AccountManager] Migrated legacy nickname '\(legacyNickname)' to offline account")
            }
        }
    }

    /// Copies the file to `accounts.json.corrupt`. The next save would destroy the only record of the lost accounts,
    /// and their Keychain items can only be found by the ids in it.
    private func preserveUnreadableAccountsFile() {
        let backup = accountsFile.appendingPathExtension("corrupt")
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: backup.path(percentEncoded: false)) {
                try fm.removeItem(at: backup)
            }
            try fm.copyItem(at: accountsFile, to: backup)
        } catch {
            logger.error("[AccountManager] Failed to keep the unreadable accounts file: \(error.localizedDescription)")
        }
    }

    func saveAccounts() {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(accounts)
            try data.write(to: accountsFile, options: .atomic)
        } catch {
            logger.error("[AccountManager] Failed to save accounts: \(error.localizedDescription)")
        }
    }

    // MARK: - Accounts

    func addOfflineAccount(username: String) throws {
        // `CharacterSet.alphanumerics` also takes Cyrillic and accented letters. Servers kick such names as invalid
        let validChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        let trimmed = username.trimmingCharacters(in: .whitespaces)

        guard trimmed.count >= 3, trimmed.count <= 16,
              trimmed.unicodeScalars.allSatisfy({ validChars.contains($0) }) else {
            throw AccountError.invalidUsername
        }

        guard !accounts.contains(where: { $0.username.lowercased() == trimmed.lowercased() }) else {
            throw AccountError.usernameTaken
        }

        let account = Account(
            type: .offline,
            username: trimmed,
            uuid: LaunchController.offlineUUID(for: trimmed),
            accessToken: "0",
            isActive: accounts.isEmpty,
            addedAt: Date()
        )

        accounts.append(account)
        saveAccounts()
    }

    func setActiveAccount(_ account: Account) {
        var updated = accounts
        for i in updated.indices {
            updated[i].isActive = (updated[i].id == account.id)
        }
        accounts = updated
        saveAccounts()
    }


    func removeAccount(_ account: Account) {
        deleteTokenFromKeychain(accountId: account.id)

        hooks?.accountRemoved(account)

        var updated = accounts
        updated.removeAll { $0.id == account.id }

        if !updated.isEmpty && !updated.contains(where: { $0.isActive }) {
            updated[0].isActive = true
        }
        accounts = updated

        saveAccounts()
    }

    // MARK: - Ely.by OAuth

    /// The page to sign in on. Every call makes a new PKCE verifier, so only the code from the last URL works.
    func getElyAuthURL() -> URL? {
        guard let pkce = generatePKCE() else {
            logger.error("[AccountManager] Failed to generate PKCE pair for Ely.by authorization")
            return nil
        }
        currentElyCodeVerifier = pkce.verifier

        var components = URLComponents(string: "https://account.ely.by/oauth2/v1")
        components?.queryItems = [
            URLQueryItem(name: "client_id", value: ServiceKeys.elyClientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: elyRedirectUri),
            URLQueryItem(name: "scope", value: "account_info minecraft_server_session offline_access"),
            URLQueryItem(name: "prompt", value: "select_account"),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        return components?.url
    }

    func cancelElyAuth() {
        signInGeneration += 1
        isAuthenticating = false
        authError = nil
        currentElyCodeVerifier = nil
    }

    /// Goes up with every cancel, so a sign-in the player closed cannot add its account seconds later.
    @ObservationIgnored private var signInGeneration = 0

    private func ensureSignInStillWanted(_ generation: Int) throws {
        guard generation == signInGeneration else { throw CancellationError() }
    }

    /// Verifier and S256 challenge, see RFC 7636.
    private func generatePKCE() -> (verifier: String, challenge: String)? {
        #if os(Linux)
        let randomBytes = secureRandomBytes(count: 32)
        #else
        var randomBytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        guard status == errSecSuccess else {
            return nil
        }
        #endif

        let verifier = Data(randomBytes).base64URLEncodedString()
        let challengeData = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(challengeData).base64URLEncodedString()
        return (verifier, challenge)
    }

    /// `code` comes from the redirect to `elyRedirectUri`. A failure ends up in `authError`.
    func completeElyWebAuth(code: String) async {
        let generation = signInGeneration
        isAuthenticating = true
        authError = nil
        defer {
            currentElyCodeVerifier = nil
        }

        do {
            guard let tokenURL = URL(string: "https://account.ely.by/api/oauth2/v1/token") else {
                throw AccountError.authFailed("Invalid Ely.by token URL")
            }
            var request = URLRequest(url: tokenURL)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

            var bodyComponents = URLComponents()
            var queryItems = [
                URLQueryItem(name: "grant_type", value: "authorization_code"),
                URLQueryItem(name: "client_id", value: ServiceKeys.elyClientId),
                URLQueryItem(name: "code", value: code),
                URLQueryItem(name: "redirect_uri", value: elyRedirectUri)
            ]
            if let verifier = currentElyCodeVerifier {
                queryItems.append(URLQueryItem(name: "code_verifier", value: verifier))
            }
            bodyComponents.queryItems = queryItems
            request.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)

            let (tokenData, tokenResponse) = try await urlSession.data(for: request)
            guard let httpResp = tokenResponse as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
                let statusCode = (tokenResponse as? HTTPURLResponse)?.statusCode ?? 0
                do {
                    if let errJson = try JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
                       let desc = (errJson["error_description"] as? String) ?? (errJson["error"] as? String) {
                        throw AccountError.authFailed("\(desc) (HTTP \(statusCode))")
                    }
                } catch let err as AccountError {
                    throw err
                } catch {
                    logger.warning("[AccountManager] Could not parse Ely error JSON: \(error.localizedDescription)")
                }
                throw AccountError.authFailed("Ely.by code exchange failed (HTTP \(statusCode))")
            }

            guard let tokenJson = try JSONSerialization.jsonObject(with: tokenData) as? [String: Any],
                  let accessToken = tokenJson["access_token"] as? String else {
                throw AccountError.authFailed("Invalid token response from Ely.by")
            }

            let refreshToken = tokenJson["refresh_token"] as? String
            let expiresIn: Int
            if let num = tokenJson["expires_in"] as? NSNumber {
                expiresIn = num.intValue
            } else if let num = tokenJson["expires_in"] as? Int {
                expiresIn = num
            } else {
                expiresIn = 86400
            }

            guard let profileURL = URL(string: "https://account.ely.by/api/account/v1/info") else {
                throw AccountError.authFailed("Invalid Ely.by profile URL")
            }
            var profileRequest = URLRequest(url: profileURL)
            profileRequest.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

            let (profileData, profileResponse) = try await urlSession.data(for: profileRequest)
            guard let profileHttpResp = profileResponse as? HTTPURLResponse, profileHttpResp.statusCode == 200 else {
                throw AccountError.authFailed("Failed to fetch Ely.by profile")
            }

            guard let profileJson = try JSONSerialization.jsonObject(with: profileData) as? [String: Any],
                  let username = profileJson["username"] as? String else {
                throw AccountError.authFailed("Incomplete Ely.by profile data")
            }

            let rawUUID = (profileJson["uuid"] as? String) ?? LaunchController.offlineUUID(for: username)
            let formattedUUID = formatUUID(rawUUID)
            let elyProfileId = profileJson["id"] as? Int

            if let existingIndex = accounts.firstIndex(where: { $0.uuid == formattedUUID || ($0.username.lowercased() == username.lowercased() && $0.type == .ely) }) {
                var updated = accounts
                let resolvedRefreshToken = refreshToken ?? updated[existingIndex].refreshToken
                updated[existingIndex].username = username
                updated[existingIndex].uuid = formattedUUID
                updated[existingIndex].accessToken = accessToken
                updated[existingIndex].refreshToken = resolvedRefreshToken
                updated[existingIndex].tokenExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
                updated[existingIndex].elyProfileId = elyProfileId

                saveTokenToKeychain(accountId: updated[existingIndex].id, accessToken: accessToken, refreshToken: resolvedRefreshToken)

                for i in 0..<updated.count {
                    updated[i].isActive = (i == existingIndex)
                }
                try ensureSignInStillWanted(generation)
                accounts = updated
                saveAccounts()

                // A profile without a uuid can match the offline account of the same name. That one stays offline
                if accounts[existingIndex].type == .ely {
                    hooks?.accountSignedIn(accounts[existingIndex])
                }
            } else {
                let newAccount = Account(
                    type: .ely,
                    username: username,
                    uuid: formattedUUID,
                    accessToken: accessToken,
                    refreshToken: refreshToken,
                    tokenExpiresAt: Date().addingTimeInterval(TimeInterval(expiresIn)),
                    isActive: true,
                    addedAt: Date(),
                    elyProfileId: elyProfileId
                )

                var updated = accounts
                for i in 0..<updated.count {
                    updated[i].isActive = false
                }
                updated.append(newAccount)
                try ensureSignInStillWanted(generation)
                accounts = updated

                saveTokenToKeychain(accountId: newAccount.id, accessToken: accessToken, refreshToken: refreshToken)
                saveAccounts()

                hooks?.accountSignedIn(newAccount)
            }

            isAuthenticating = false

        } catch is CancellationError {
            logger.info("[AccountManager] Ely.by sign-in was cancelled")
        } catch {
            isAuthenticating = false
            logger.error("[AccountManager] Ely.by authentication failed: \(error.localizedDescription)")
            if let accountErr = error as? AccountError {
                authError = accountErr.errorDescription
            } else {
                authError = error.localizedDescription
            }
        }
    }

    /// Does nothing while the token is good for at least five more minutes.
    func refreshElyTokenIfNeeded(account: inout Account) async throws {
        guard account.type == .ely else { return }

        if let expiresAt = account.tokenExpiresAt, expiresAt > Date().addingTimeInterval(300),
           !account.accessToken.isEmpty, account.accessToken != "0" {
            return
        }

        guard let tokenOrClient = account.refreshToken, !tokenOrClient.isEmpty else {
            throw AccountError.tokenExpired
        }

        // The stored expiry can be our own guess (`elyValidatedTokenWindow`), so ask if the token still works
        if let validateURL = URL(string: "https://authserver.ely.by/auth/validate") {
            do {
                var validateReq = URLRequest(url: validateURL)
                validateReq.httpMethod = "POST"
                validateReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let valBody: [String: Any] = [
                    "accessToken": account.accessToken,
                    "clientToken": tokenOrClient
                ]
                let bodyData = try JSONSerialization.data(withJSONObject: valBody)
                validateReq.httpBody = bodyData
                let (_, valResp) = try await urlSession.data(for: validateReq)
                if let httpResp = valResp as? HTTPURLResponse, httpResp.statusCode == 204 {
                    // The answer does not say for how long the token is good, so trust it for a short time only
                    account.tokenExpiresAt = Date().addingTimeInterval(Self.elyValidatedTokenWindow)
                    applyTokenFields(from: account)
                    saveAccounts()
                    return
                }
            } catch {
                logger.warning("[AccountManager] Ely.by token validation request failed: \(error.localizedDescription)")
            }
        }

        if let refreshURL = URL(string: "https://authserver.ely.by/auth/refresh") {
            do {
                var refreshReq = URLRequest(url: refreshURL)
                refreshReq.httpMethod = "POST"
                refreshReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let refBody: [String: Any] = [
                    "accessToken": account.accessToken,
                    "clientToken": tokenOrClient,
                    "requestUser": true
                ]
                let bodyData = try JSONSerialization.data(withJSONObject: refBody)
                refreshReq.httpBody = bodyData
                let (refData, refResp) = try await urlSession.data(for: refreshReq)
                if let httpResp = refResp as? HTTPURLResponse, httpResp.statusCode == 200 {
                    let json = try JSONSerialization.jsonObject(with: refData) as? [String: Any]
                    if let newAccessToken = json?["accessToken"] as? String {
                        let newClientToken = (json?["clientToken"] as? String) ?? tokenOrClient
                        account.accessToken = newAccessToken
                        account.refreshToken = newClientToken
                        account.tokenExpiresAt = Date().addingTimeInterval(Self.elyValidatedTokenWindow)

                        applyTokenFields(from: account)
                        // An account removed while its refresh ran must not get its Keychain item back
                        if accounts.contains(where: { $0.id == account.id }) {
                            saveTokenToKeychain(accountId: account.id, accessToken: newAccessToken, refreshToken: newClientToken)
                        }
                        saveAccounts()
                        return
                    }
                }
            } catch {
                logger.warning("[AccountManager] Ely.by token refresh request failed: \(error.localizedDescription)")
            }
        }

        // The authserver did not take it, so it is most likely an OAuth refresh token
        guard let tokenURL = URL(string: "https://account.ely.by/api/oauth2/v1/token") else {
            throw AccountError.tokenExpired
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var bodyComponents = URLComponents()
        bodyComponents.queryItems = [
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "client_id", value: ServiceKeys.elyClientId),
            URLQueryItem(name: "refresh_token", value: tokenOrClient)
        ]
        request.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            throw AccountError.networkError(error.localizedDescription)
        }
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            logger.error("[AccountManager] Ely.by token refresh failed: HTTP \(statusCode)")
            throw Self.refreshFailure(statusCode: statusCode)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccessToken = json["access_token"] as? String else {
            throw AccountError.tokenExpired
        }

        let newRefreshToken = (json["refresh_token"] as? String) ?? tokenOrClient
        let expiresIn: Int
        if let num = json["expires_in"] as? NSNumber {
            expiresIn = num.intValue
        } else if let num = json["expires_in"] as? Int {
            expiresIn = num
        } else {
            expiresIn = 86400
        }

        account.accessToken = newAccessToken
        account.refreshToken = newRefreshToken
        account.tokenExpiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))

        applyTokenFields(from: account)

        // An account removed while its refresh ran must not get its Keychain item back
        if accounts.contains(where: { $0.id == account.id }) {
            saveTokenToKeychain(accountId: account.id, accessToken: newAccessToken, refreshToken: newRefreshToken)
        }
        saveAccounts()
    }

    // MARK: - Microsoft OAuth

    /// Call it once for each sign-in: it clears the error of the last attempt.
    func getMicrosoftAuthURL() -> URL? {
        isAuthenticating = false
        authError = nil
        let redirect = "https://login.live.com/oauth20_desktop.srf".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let scope = "XboxLive.signin offline_access".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let urlStr = "https://login.live.com/oauth20_authorize.srf?client_id=\(msClientId)&response_type=code&redirect_uri=\(redirect)&scope=\(scope)"
        return URL(string: urlStr)
    }

    /// `code` comes from the redirect. A failure ends up in `authError`.
    func completeMicrosoftWebAuth(code: String) async {
        let generation = signInGeneration
        isAuthenticating = true
        authError = nil
        
        do {
            guard let url = URL(string: "https://login.live.com/oauth20_token.srf") else {
                throw AccountError.authFailed("Invalid token URL")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            
            let redirect = "https://login.live.com/oauth20_desktop.srf".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let encodedCode = code.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? code
            request.httpBody = "client_id=\(msClientId)&code=\(encodedCode)&grant_type=authorization_code&redirect_uri=\(redirect)".data(using: .utf8)

            let (data, response) = try await urlSession.data(for: request)
            guard let httpResp = response as? HTTPURLResponse, httpResp.statusCode == 200 else {
                throw AccountError.authFailed("Failed to exchange code for token")
            }
            
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msAccessToken = json["access_token"] as? String,
                  let msRefreshToken = json["refresh_token"] as? String else {
                throw AccountError.authFailed("Invalid response from Microsoft")
            }

            try await completeMicrosoftAuth(msAccessToken: msAccessToken, msRefreshToken: msRefreshToken, generation: generation)

        } catch is CancellationError {
            logger.info("[AccountManager] Microsoft sign-in was cancelled")
        } catch {
            isAuthenticating = false
            if let accountError = error as? AccountError {
                authError = accountError.errorDescription
            } else {
                authError = error.localizedDescription
            }
        }
    }
    
    func cancelMicrosoftAuth() {
        signInGeneration += 1
        isAuthenticating = false
        authError = nil
    }

    /// Microsoft token -> Xbox Live -> XSTS -> Minecraft token -> profile.
    private func completeMicrosoftAuth(msAccessToken: String, msRefreshToken: String, generation: Int) async throws {
        let (xblToken, userHash) = try await authenticateXboxLive(msAccessToken: msAccessToken)
        let xstsToken = try await authorizeXSTS(xblToken: xblToken)
        let (mcAccessToken, mcExpiresIn) = try await loginMinecraft(userHash: userHash, xstsToken: xstsToken)
        let (mcUsername, mcUUID) = try await getMinecraftProfile(accessToken: mcAccessToken)
        let dashedUUID = formatUUID(mcUUID)

        if let existingIndex = accounts.firstIndex(where: { $0.uuid == dashedUUID }) {
            var updated = accounts
            updated[existingIndex].username = mcUsername
            updated[existingIndex].accessToken = mcAccessToken
            updated[existingIndex].refreshToken = msRefreshToken
            updated[existingIndex].tokenExpiresAt = Date().addingTimeInterval(TimeInterval(mcExpiresIn))
            saveTokenToKeychain(accountId: updated[existingIndex].id, accessToken: mcAccessToken, refreshToken: msRefreshToken)
            
            for i in 0..<updated.count {
                updated[i].isActive = (i == existingIndex)
            }
            try ensureSignInStillWanted(generation)
            accounts = updated
            saveAccounts()

            hooks?.accountSignedIn(accounts[existingIndex])
        } else {
            let account = Account(
                type: .microsoft,
                username: mcUsername,
                uuid: dashedUUID,
                accessToken: mcAccessToken,
                refreshToken: msRefreshToken,
                tokenExpiresAt: Date().addingTimeInterval(TimeInterval(mcExpiresIn)),
                isActive: true,
                addedAt: Date(),
                xuid: userHash
            )
            
            var updated = accounts
            for i in 0..<updated.count {
                updated[i].isActive = false
            }
            updated.append(account)
            try ensureSignInStillWanted(generation)
            accounts = updated
            saveTokenToKeychain(accountId: account.id, accessToken: mcAccessToken, refreshToken: msRefreshToken)
            saveAccounts()

            hooks?.accountSignedIn(account)
        }

        isAuthenticating = false
    }

    // MARK: - Xbox Live and Minecraft Services

    private func authenticateXboxLive(msAccessToken: String) async throws -> (token: String, userHash: String) {
        guard let url = URL(string: "https://user.auth.xboxlive.com/user/authenticate") else {
            throw AccountError.networkError("Invalid Xbox Live URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let body: [String: Any] = [
            "Properties": [
                "AuthMethod": "RPS",
                "SiteName": "user.auth.xboxlive.com",
                "RpsTicket": "d=\(msAccessToken)"
            ],
            "RelyingParty": "http://auth.xboxlive.com",
            "TokenType": "JWT"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw AccountError.networkError("Xbox Live not responding")
        }

        if httpResp.statusCode == 401 {
            throw AccountError.noXboxAccount
        }

        guard httpResp.statusCode == 200 else {
            throw AccountError.authFailed("Xbox Live error: HTTP \(httpResp.statusCode)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["Token"] as? String,
              let displayClaims = json["DisplayClaims"] as? [String: Any],
              let xui = displayClaims["xui"] as? [[String: Any]],
              let userHash = xui.first?["uhs"] as? String else {
            throw AccountError.authFailed("Invalid Xbox Live response")
        }

        return (token, userHash)
    }

    private func authorizeXSTS(xblToken: String) async throws -> String {
        guard let url = URL(string: "https://xsts.auth.xboxlive.com/xsts/authorize") else {
            throw AccountError.networkError("Invalid XSTS URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let body: [String: Any] = [
            "Properties": [
                "SandboxId": "RETAIL",
                "UserTokens": [xblToken]
            ],
            "RelyingParty": "rp://api.minecraftservices.com/",
            "TokenType": "JWT"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw AccountError.networkError("XSTS not responding")
        }

        if httpResp.statusCode == 401 {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let xerr = json["XErr"] as? Int64 {
                switch xerr {
                case 2148916233:
                    throw AccountError.noXboxAccount
                case 2148916238:
                    throw AccountError.authFailed("Account belongs to a minor without family permission")
                default:
                    throw AccountError.authFailed("Xbox error: \(xerr)")
                }
            }
            throw AccountError.authFailed("XSTS authorization denied")
        }

        guard httpResp.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["Token"] as? String else {
            throw AccountError.authFailed("Invalid XSTS response")
        }

        return token
    }

    private func loginMinecraft(userHash: String, xstsToken: String) async throws -> (accessToken: String, expiresIn: Int) {
        guard let url = URL(string: "https://api.minecraftservices.com/authentication/login_with_xbox") else {
            throw AccountError.networkError("Invalid Minecraft Services URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body: [String: String] = [
            "identityToken": "XBL3.0 x=\(userHash);\(xstsToken)"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw AccountError.networkError("Minecraft Services not responding")
        }
        if httpResp.statusCode == 403 {
            throw AccountError.noMinecraftLicense
        }
        guard httpResp.statusCode == 200 else {
            throw AccountError.authFailed("Minecraft login error: HTTP \(httpResp.statusCode)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              let expiresIn = json["expires_in"] as? Int else {
            throw AccountError.authFailed("Invalid Minecraft response")
        }

        return (accessToken, expiresIn)
    }

    private func getMinecraftProfile(accessToken: String) async throws -> (username: String, uuid: String) {
        guard let url = URL(string: "https://api.minecraftservices.com/minecraft/profile") else {
            throw AccountError.networkError("Invalid Minecraft Profile URL")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw AccountError.networkError("Minecraft Profile not responding")
        }

        if httpResp.statusCode == 404 {
            throw AccountError.noMinecraftLicense
        }

        guard httpResp.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? String,
              let name = json["name"] as? String else {
            throw AccountError.authFailed("Failed to retrieve Minecraft profile")
        }

        return (name, id)
    }

    // MARK: - Token refresh

    /// Does nothing while the token is good for at least five more minutes.
    func refreshMicrosoftTokenIfNeeded(account: inout Account) async throws {
        guard account.type == .microsoft else { return }

        // An empty token or "0" means the Keychain could not be read, so the expiry says nothing
        if let expiresAt = account.tokenExpiresAt, expiresAt > Date().addingTimeInterval(300),
           !account.accessToken.isEmpty, account.accessToken != "0" {
            return
        }

        guard let refreshToken = account.refreshToken, !refreshToken.isEmpty else {
            throw AccountError.tokenExpired
        }

        guard let url = URL(string: "https://login.live.com/oauth20_token.srf") else {
            throw AccountError.tokenExpired
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let scope = "XboxLive.signin offline_access".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let encodedRefreshToken = refreshToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? refreshToken
        request.httpBody = "client_id=\(msClientId)&grant_type=refresh_token&refresh_token=\(encodedRefreshToken)&scope=\(scope)".data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch {
            // Offline or a timeout. The refresh token may still be fine, so this is not `.tokenExpired`
            throw AccountError.networkError(error.localizedDescription)
        }
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard statusCode == 200 else {
            logger.error("[AccountManager] Microsoft token refresh failed: HTTP \(statusCode)")
            throw Self.refreshFailure(statusCode: statusCode)
        }
        let json: [String: Any]?
        do {
            json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            logger.error("[AccountManager] Microsoft token refresh returned invalid JSON: \(error.localizedDescription)")
            throw AccountError.networkError("Invalid token response")
        }
        guard let newMsAccessToken = json?["access_token"] as? String,
              let newRefreshToken = json?["refresh_token"] as? String else {
            throw AccountError.networkError("Token response is missing tokens")
        }

        let (xblToken, userHash) = try await authenticateXboxLive(msAccessToken: newMsAccessToken)
        let xstsToken = try await authorizeXSTS(xblToken: xblToken)
        let (mcAccessToken, mcExpiresIn) = try await loginMinecraft(userHash: userHash, xstsToken: xstsToken)

        account.accessToken = mcAccessToken
        account.refreshToken = newRefreshToken
        account.tokenExpiresAt = Date().addingTimeInterval(TimeInterval(mcExpiresIn))

        applyTokenFields(from: account)

        // An account removed while its refresh ran must not get its Keychain item back
        if accounts.contains(where: { $0.id == account.id }) {
            saveTokenToKeychain(accountId: account.id, accessToken: mcAccessToken, refreshToken: newRefreshToken)
        }
        saveAccounts()
    }

    /// `/auth/validate` and `/auth/refresh` do not tell when a token expires, so ask again after this time.
    private static let elyValidatedTokenWindow: TimeInterval = 3600

    /// Copies the tokens only. The player may have switched accounts while the refresh waited for the network, and
    /// writing the whole stale copy back would undo that.
    private func applyTokenFields(from account: Account) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index].accessToken = account.accessToken
        accounts[index].refreshToken = account.refreshToken
        accounts[index].tokenExpiresAt = account.tokenExpiresAt
    }

    /// 400 and 401 (invalid_grant, a revoked token) mean the player has to sign in again. Anything else, such as 429 or
    /// 5xx, may pass, so it counts as a network error.
    private static func refreshFailure(statusCode: Int) -> AccountError {
        switch statusCode {
        case 400, 401: return .tokenExpired
        default: return .networkError("HTTP \(statusCode)")
        }
    }

    // MARK: - Keychain

    #if os(Linux)
    /// The keyring is async and most callers are not, so its operations run one after another in the order of the
    /// calls. Code that needs the tokens awaits `waitForKeyring` first.
    private var keyringTail: Task<Void, Never>?

    /// Returns once everything queued so far is done: tokens loaded, changes saved.
    func waitForKeyring() async {
        await keyringTail?.value
    }

    /// Reads the tokens that are still missing because the keyring was locked at start-up or the player did not answer
    /// its prompt in time. Without it an unlocked keyring would only help after a restart.
    func retryKeyringLoadIfNeeded() {
        let missing = accounts.filter { $0.type != .offline && $0.accessToken == "0" && $0.refreshToken == nil }.map(\.id)
        guard !missing.isEmpty else { return }
        loadTokensFromKeyring(accountIds: missing)
    }

    private func enqueueKeyring(_ operation: @escaping @MainActor (LinuxKeyring) async -> Void) {
        let previous = keyringTail
        let keyring = appData.keyring
        keyringTail = Task { @MainActor in
            await previous?.value
            await operation(keyring)
        }
    }

    private func loadTokensFromKeyring(accountIds: [UUID]) {
        let service = ServiceKeys.accountsKeychainService
        enqueueKeyring { [weak self] keyring in
            for id in accountIds {
                let tokens: (accessToken: String, refreshToken: String?)?
                do {
                    guard let data = try await keyring.get(service: service, account: id.uuidString) else { continue }
                    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: String],
                          let accessToken = json["accessToken"] else { continue }
                    tokens = (accessToken, json["refreshToken"])
                } catch {
                    logger.error("[AccountManager] Keyring read failed: \(error.localizedDescription)")
                    self?.recordKeyringFailure("Could not read the saved logins: \(error.localizedDescription)")
                    // Nobody answered the unlock prompt. Asking again for every other account would take 30 s each
                    if case KeyringError.timedOut = error { break }
                    continue
                }
                guard let self, let tokens, let index = self.accounts.firstIndex(where: { $0.id == id }) else { continue }
                // The player may have signed in while the keyring was answering. That token is newer
                if self.accounts[index].accessToken == "0" && self.accounts[index].refreshToken == nil {
                    self.accounts[index].accessToken = tokens.accessToken
                    self.accounts[index].refreshToken = tokens.refreshToken
                }
            }
        }
    }

    func saveTokenToKeychain(accountId: UUID, accessToken: String, refreshToken: String?) {
        var tokenData: [String: String] = ["accessToken": accessToken]
        if let rt = refreshToken {
            tokenData["refreshToken"] = rt
        }

        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: tokenData)
        } catch {
            logger.error("[AccountManager] Could not encode the tokens for the keyring: \(error.localizedDescription)")
            recordKeyringFailure("Could not save the login: \(error.localizedDescription)")
            return
        }

        let service = ServiceKeys.accountsKeychainService
        enqueueKeyring { [weak self] keyring in
            do {
                try await keyring.set(data, service: service, account: accountId.uuidString)
                self?.clearKeyringFailure()
            } catch {
                logger.error("[AccountManager] Keyring save failed: \(error.localizedDescription)")
                self?.recordKeyringFailure("Could not save the login: \(error.localizedDescription)")
            }
        }
    }

    private func deleteTokenFromKeychain(accountId: UUID) {
        let service = ServiceKeys.accountsKeychainService
        enqueueKeyring { [weak self] keyring in
            do {
                try await keyring.delete(service: service, account: accountId.uuidString)
            } catch {
                logger.error("[AccountManager] Keyring delete failed: \(error.localizedDescription)")
                self?.recordKeyringFailure("Could not remove the saved login: \(error.localizedDescription)")
            }
        }
    }
    #else
    func saveTokenToKeychain(accountId: UUID, accessToken: String, refreshToken: String?) {
        let key = accountId.uuidString

        var tokenData: [String: String] = ["accessToken": accessToken]
        if let rt = refreshToken {
            tokenData["refreshToken"] = rt
        }

        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: tokenData)
        } catch {
            logger.error("[AccountManager] Failed to encode tokens for Keychain: \(error.localizedDescription)")
            return
        }

        // Update in place. Deleting before adding would lose the refresh token if the add fails
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ServiceKeys.accountsKeychainService,
            kSecAttrAccount as String: key
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            logger.error("[AccountManager] Keychain update failed: \(updateStatus)")
            return
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus != errSecSuccess {
            logger.error("[AccountManager] Keychain add failed: \(addStatus)")
        }
    }

    private func loadTokenFromKeychain(accountId: UUID) -> (accessToken: String, refreshToken: String?)? {
        let key = accountId.uuidString

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ServiceKeys.accountsKeychainService,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess,
              let data = result as? Data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return nil
        }

        guard let accessToken = json["accessToken"] else { return nil }
        return (accessToken, json["refreshToken"])
    }

    private func deleteTokenFromKeychain(accountId: UUID) {
        let key = accountId.uuidString

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ServiceKeys.accountsKeychainService,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
    #endif

    // MARK: - Helpers

    private func formatUUID(_ raw: String) -> String {
        // "069a79f444e94726a5befca90e38aaf5" -> "069a79f4-44e9-4726-a5be-fca90e38aaf5"
        let clean = raw.replacingOccurrences(of: "-", with: "")
        guard clean.count == 32 else { return raw }

        let idx = clean.startIndex
        let i8 = clean.index(idx, offsetBy: 8)
        let i12 = clean.index(idx, offsetBy: 12)
        let i16 = clean.index(idx, offsetBy: 16)
        let i20 = clean.index(idx, offsetBy: 20)

        return "\(clean[idx..<i8])-\(clean[i8..<i12])-\(clean[i12..<i16])-\(clean[i16..<i20])-\(clean[i20...])"
    }

}

/// Base64url without padding, the way PKCE wants it.
private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

/// One entry of accounts.json that may fail to decode without failing the whole list.
private struct LossyAccount: Decodable {
    let account: Account?

    init(from decoder: Decoder) throws {
        do {
            account = try Account(from: decoder)
        } catch {
            account = nil
        }
    }
}
