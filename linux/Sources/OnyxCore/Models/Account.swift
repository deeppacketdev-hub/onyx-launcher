import Foundation

enum AccountType: String, Codable {
    case microsoft
    case offline
    case ely
}

struct Account: Identifiable, Codable, Equatable {
    let id: UUID
    var type: AccountType
    var username: String              // in-game name
    var uuid: String                  // with dashes
    var accessToken: String           // "0" for offline accounts and until the Keychain is read
    var refreshToken: String?         // can be a client token for Ely.by
    var tokenExpiresAt: Date?
    var skinFilename: String?         // not used here, kept so accounts.json survives a save
    var isActive: Bool
    var addedAt: Date
    var xuid: String?                 // Xbox user hash (uhs), not the numeric XUID
    var elyProfileId: Int?

    init(
        id: UUID = UUID(),
        type: AccountType,
        username: String,
        uuid: String,
        accessToken: String = "0",
        refreshToken: String? = nil,
        tokenExpiresAt: Date? = nil,
        skinFilename: String? = nil,
        isActive: Bool = false,
        addedAt: Date = Date(),
        xuid: String? = nil,
        elyProfileId: Int? = nil
    ) {
        self.id = id
        self.type = type
        self.username = username
        self.uuid = uuid
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.tokenExpiresAt = tokenExpiresAt
        self.skinFilename = skinFilename
        self.isActive = isActive
        self.addedAt = addedAt
        self.xuid = xuid
        self.elyProfileId = elyProfileId
    }

    /// No tokens here: they belong in the Keychain, never in accounts.json.
    enum CodingKeys: String, CodingKey {
        case id, type, username, uuid
        case tokenExpiresAt, skinFilename, isActive, addedAt, xuid, elyProfileId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        type = try c.decodeIfPresent(AccountType.self, forKey: .type) ?? .offline
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "Player"
        uuid = try c.decodeIfPresent(String.self, forKey: .uuid) ?? ""
        tokenExpiresAt = try c.decodeIfPresent(Date.self, forKey: .tokenExpiresAt)
        skinFilename = try c.decodeIfPresent(String.self, forKey: .skinFilename)
        isActive = try c.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        addedAt = try c.decodeIfPresent(Date.self, forKey: .addedAt) ?? Date()
        xuid = try c.decodeIfPresent(String.self, forKey: .xuid)
        elyProfileId = try c.decodeIfPresent(Int.self, forKey: .elyProfileId)

        // `AccountManager` fills these in from the Keychain
        accessToken = "0"
        refreshToken = nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(username, forKey: .username)
        try c.encode(uuid, forKey: .uuid)
        try c.encodeIfPresent(tokenExpiresAt, forKey: .tokenExpiresAt)
        try c.encodeIfPresent(skinFilename, forKey: .skinFilename)
        try c.encode(isActive, forKey: .isActive)
        try c.encode(addedAt, forKey: .addedAt)
        try c.encodeIfPresent(xuid, forKey: .xuid)
        try c.encodeIfPresent(elyProfileId, forKey: .elyProfileId)
    }

    static func == (lhs: Account, rhs: Account) -> Bool {
        lhs.id == rhs.id
        && lhs.isActive == rhs.isActive
        && lhs.username == rhs.username
        && lhs.uuid == rhs.uuid
        && lhs.skinFilename == rhs.skinFilename
        && lhs.type == rhs.type
    }
}
