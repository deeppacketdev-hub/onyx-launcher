import Foundation

/// If your launcher puts its own files into instances, name them here and they are not treated as the player's mods.
enum LauncherFiles {
    static func isOwnMod(named fileName: String) -> Bool { false }
    static func isOwnFile(_ url: URL) -> Bool { false }
}
