import Foundation

/// Environment for child processes (java, the Forge installer, tar, ...).
///
/// An AppImage points the loader, GTK, GIO and Python at its bundled libraries. That breaks a JVM or an installer
/// (wrong libc or libstdc++, foreign GIO modules), so those variables are removed. A Flatpak needs no change: its
/// variables point into the sandbox, and the child runs in the same one.
public func sanitizedEnvironment(
    _ environment: [String: String] = ProcessInfo.processInfo.environment
) -> [String: String] {
    let isAppImage = !(environment["APPIMAGE"] ?? "").isEmpty || !(environment["APPDIR"] ?? "").isEmpty
    guard isAppImage else { return environment }

    let dropExact: Set<String> = [
        "GIO_MODULE_DIR", "GIO_EXTRA_MODULES",
        "GDK_PIXBUF_MODULE_FILE", "GDK_PIXBUF_MODULEDIR", "GSETTINGS_SCHEMA_DIR",
        "GTK_PATH", "GTK_EXE_PREFIX", "GTK_DATA_PREFIX", "GTK_IM_MODULE_FILE",
        "PYTHONHOME", "PYTHONPATH", "PERLLIB", "QT_PLUGIN_PATH",
        "APPDIR", "APPIMAGE", "ARGV0", "OWD",
    ]
    let dropPrefixes = ["GST_PLUGIN_"]
    let pathLike: Set<String> = ["PATH", "XDG_DATA_DIRS", "XDG_CONFIG_DIRS"]
    // The player's own entries (MangoHud, gamemode, a GL driver path) must reach the game, so only those of the
    // AppImage are removed. Without APPDIR they cannot be told apart, so all of them go
    let loaderLists: Set<String> = ["LD_LIBRARY_PATH", "LD_PRELOAD"]
    var appDir = environment["APPDIR"] ?? ""
    while appDir.count > 1, appDir.hasSuffix("/") { appDir.removeLast() }

    var result: [String: String] = [:]
    for (key, value) in environment {
        if dropExact.contains(key) || dropPrefixes.contains(where: key.hasPrefix) { continue }
        if loaderLists.contains(key) {
            guard !appDir.isEmpty else { continue }
            // LD_PRELOAD separates with spaces or colons, LD_LIBRARY_PATH with colons
            let kept = value.split(whereSeparator: { $0 == ":" || (key == "LD_PRELOAD" && $0 == " ") }).filter { entry in
                !(entry == appDir || entry.hasPrefix(appDir + "/"))
            }
            if !kept.isEmpty { result[key] = kept.joined(separator: ":") }
        } else if pathLike.contains(key), !appDir.isEmpty {
            let kept = value.split(separator: ":", omittingEmptySubsequences: false).filter { entry in
                let entry = String(entry)
                return !(entry == appDir || entry.hasPrefix(appDir + "/"))
            }
            // Drop an empty list: PATH="" would mean the current directory
            if !kept.allSatisfy(\.isEmpty) { result[key] = kept.joined(separator: ":") }
        } else {
            result[key] = value
        }
    }
    return result
}
