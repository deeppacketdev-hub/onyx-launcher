import Foundation

struct LaunchedGame: Sendable {
    let id: UUID
    let name: String
    let minecraftVersion: String
    /// Display name of the mod loader, nil for vanilla.
    let loaderName: String?
    let startedAt: Date
}

/// Lets an app built on this code take part in a launch. Every method is optional.
/// `HorizonService` only calls the ones about a running game.
@MainActor
protocol LaunchHooks: AnyObject, Sendable {
    /// Called once the account is ready, before the game files are. The launch waits for it, so be quick.
    func prepareLaunch(of instance: Instance, in minecraftDirectory: URL, for account: Account) async

    /// The launch is over: the game has run for a few seconds, has ended, or failed to start after `prepareLaunch`.
    func launchSettled()

    /// `isFirst`: no other game was running.
    func gameStarted(_ game: LaunchedGame, isFirst: Bool)

    /// Called for every line of game output, mostly on the thread that reads it, so it must be cheap.
    /// Tokens are already masked. Anything but nil goes to `gameOutput`.
    nonisolated func scanOutput(_ line: String) -> (any Sendable)?

    func gameOutput(_ finding: any Sendable, from gameId: UUID)

    /// `primary` is the last started game that is still running, nil when none is left.
    func gameStopped(_ gameId: UUID, primary: LaunchedGame?)

    /// Called after `gameStopped`, once the session is saved.
    func sessionEnded(_ exit: GameExit)

    /// The settings can close the launcher after a launch. Return false to hide it instead.
    var allowsQuitting: Bool { get }

    /// This code has no windows of its own, so hiding and quitting are up to the app.
    func hideLauncher()
    func quitLauncher()
}

extension LaunchHooks {
    func prepareLaunch(of instance: Instance, in minecraftDirectory: URL, for account: Account) async {}
    func launchSettled() {}
    func gameStarted(_ game: LaunchedGame, isFirst: Bool) {}
    nonisolated func scanOutput(_ line: String) -> (any Sendable)? { nil }
    func gameOutput(_ finding: any Sendable, from gameId: UUID) {}
    func gameStopped(_ gameId: UUID, primary: LaunchedGame?) {}
    func sessionEnded(_ exit: GameExit) {}
    var allowsQuitting: Bool { true }
    func hideLauncher() {}
    func quitLauncher() {}
}
