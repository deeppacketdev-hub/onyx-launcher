import Foundation

/// XDG base directories. The app folder in them has the same name as on the Mac.
/// Only the tests need to pass an environment and a home folder.
public enum LinuxPaths {
    public static func dataHome(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        base(env: "XDG_DATA_HOME", fallback: ".local/share", environment: environment, home: home)
    }

    public static func cacheHome(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        base(env: "XDG_CACHE_HOME", fallback: ".cache", environment: environment, home: home)
    }

    public static func stateHome(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        base(env: "XDG_STATE_HOME", fallback: ".local/state", environment: environment, home: home)
    }

    /// Nil if the session does not set it. Don't guess a path then: the spec wants a folder that belongs to the user,
    /// with mode 0700.
    public static func runtimeDir(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        guard let value = environment["XDG_RUNTIME_DIR"], value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value, isDirectory: true)
    }

    /// What `~/Library/Application Support/<name>` is on the Mac.
    public static func appDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        dataHome(environment: environment, home: home)
            .appendingPathComponent(dirName(environment: environment), isDirectory: true)
    }

    public static func appCacheDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        cacheHome(environment: environment, home: home)
            .appendingPathComponent(dirName(environment: environment), isDirectory: true)
    }

    public static func appStateDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = homeDirectory
    ) -> URL {
        stateHome(environment: environment, home: home)
            .appendingPathComponent(dirName(environment: environment), isDirectory: true)
    }

    public static var homeDirectory: URL {
        if let value = ProcessInfo.processInfo.environment["HOME"], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private static func dirName(environment: [String: String]) -> String {
        let value = environment["ONYX_DIR_NAME"] ?? ""
        return value.isEmpty ? AppDataManager.defaultDirectoryName : value
    }

    // The XDG spec says to ignore empty and relative values
    private static func base(env: String, fallback: String, environment: [String: String], home: URL) -> URL {
        if let value = environment[env], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        return home.appendingPathComponent(fallback, isDirectory: true)
    }
}
