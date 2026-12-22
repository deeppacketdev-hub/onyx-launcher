import Foundation

/// The launcher settings, saved as config.json.
struct GlobalConfig: Codable {
    /// From before there were accounts. `AccountManager` turns it into an offline account
    var nickname = "Player"
    var language = AppLanguage.en
    var closeLauncherOnLaunch = false
    /// The game window; nil leaves the size to the game
    var defaultGameWidth: Int?
    var defaultGameHeight: Int?
    var defaultFullscreen = false
    var enableHorizon = false
    /// The installed Horizon release, e.g. "v0.2.94"
    var horizonVersion: String?
    /// Kept for rolling back
    var horizonPreviousVersion: String?
    /// Horizon's own anonymous "playing now" ping
    var horizonTelemetry = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? nickname
        language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? language
        closeLauncherOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .closeLauncherOnLaunch) ?? closeLauncherOnLaunch
        defaultGameWidth = try c.decodeIfPresent(Int.self, forKey: .defaultGameWidth)
        defaultGameHeight = try c.decodeIfPresent(Int.self, forKey: .defaultGameHeight)
        defaultFullscreen = try c.decodeIfPresent(Bool.self, forKey: .defaultFullscreen) ?? defaultFullscreen
        enableHorizon = try c.decodeIfPresent(Bool.self, forKey: .enableHorizon) ?? enableHorizon
        horizonVersion = try c.decodeIfPresent(String.self, forKey: .horizonVersion)
        horizonPreviousVersion = try c.decodeIfPresent(String.self, forKey: .horizonPreviousVersion)
        horizonTelemetry = try c.decodeIfPresent(Bool.self, forKey: .horizonTelemetry) ?? horizonTelemetry
    }
}
