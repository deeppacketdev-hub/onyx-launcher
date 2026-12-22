import XCTest
@testable import OnyxCore

final class ChildEnvironmentTests: XCTestCase {
    func testOutsideAppImageEnvironmentIsUnchanged() {
        let env = ["PATH": "/usr/bin", "LD_LIBRARY_PATH": "/opt/lib", "HOME": "/home/me"]
        XCTAssertEqual(sanitizedEnvironment(env), env)
    }

    func testAppImageVariablesAreDropped() {
        let env = [
            "APPIMAGE": "/home/me/Onyx.AppImage", "APPDIR": "/tmp/.mount_Onyx", "ARGV0": "onyx", "OWD": "/home/me",
            "LD_LIBRARY_PATH": "/tmp/.mount_Onyx/usr/lib", "LD_PRELOAD": "x.so",
            "GIO_MODULE_DIR": "a", "GIO_EXTRA_MODULES": "a", "GDK_PIXBUF_MODULE_FILE": "a", "GDK_PIXBUF_MODULEDIR": "a",
            "GSETTINGS_SCHEMA_DIR": "a", "GST_PLUGIN_PATH": "a", "GST_PLUGIN_SYSTEM_PATH": "a",
            "GTK_PATH": "a", "GTK_EXE_PREFIX": "a", "GTK_DATA_PREFIX": "a", "GTK_IM_MODULE_FILE": "a",
            "PYTHONHOME": "a", "PYTHONPATH": "a", "PERLLIB": "a", "QT_PLUGIN_PATH": "a",
            "HOME": "/home/me", "JAVA_HOME": "/jdk", "DISPLAY": ":0", "GTK_THEME": "Adwaita",
        ]
        let clean = sanitizedEnvironment(env)
        // The preload is not under APPDIR, so it is the player's own and stays
        XCTAssertEqual(clean, ["HOME": "/home/me", "JAVA_HOME": "/jdk", "DISPLAY": ":0", "GTK_THEME": "Adwaita", "LD_PRELOAD": "x.so"])
    }

    func testThePlayersLoaderEntriesReachTheGame() {
        let env = [
            "APPDIR": "/tmp/.mount_Onyx",
            "LD_LIBRARY_PATH": "/tmp/.mount_Onyx/usr/lib:/opt/gl/lib:/tmp/.mount_Onyx/lib",
            "LD_PRELOAD": "/tmp/.mount_Onyx/usr/lib/hook.so /usr/lib/mangohud/libMangoHud.so:libgamemodeauto.so.0",
        ]
        let clean = sanitizedEnvironment(env)
        XCTAssertEqual(clean["LD_LIBRARY_PATH"], "/opt/gl/lib")
        XCTAssertEqual(clean["LD_PRELOAD"], "/usr/lib/mangohud/libMangoHud.so:libgamemodeauto.so.0")
    }

    func testAppDirEntriesAreRemovedFromPathLists() {
        let env = [
            "APPDIR": "/tmp/.mount_Onyx/",
            "PATH": "/tmp/.mount_Onyx/usr/bin:/usr/local/bin:/tmp/.mount_Onyx:/usr/bin:/tmp/.mount_Onyx2/bin",
            "XDG_DATA_DIRS": "/tmp/.mount_Onyx/usr/share:/usr/share",
            "XDG_CONFIG_DIRS": "/tmp/.mount_Onyx/etc/xdg",
        ]
        let clean = sanitizedEnvironment(env)
        XCTAssertEqual(clean["PATH"], "/usr/local/bin:/usr/bin:/tmp/.mount_Onyx2/bin")
        XCTAssertEqual(clean["XDG_DATA_DIRS"], "/usr/share")
        XCTAssertNil(clean["XDG_CONFIG_DIRS"])
        XCTAssertNil(clean["APPDIR"])
    }

    /// In a Flatpak these variables point into the sandbox, and java runs in the same one, so all of them stay.
    func testFlatpakEnvironmentIsUnchanged() {
        let env = [
            "FLATPAK_ID": "xyz.onyxlauncher.Onyx", "FLATPAK_ARCH": "x86_64",
            "FLATPAK_SANDBOX_DIR": "/home/me/.var/app/xyz.onyxlauncher.Onyx/sandbox",
            "PATH": "/app/bin:/usr/bin",
            "XDG_DATA_DIRS": "/app/share:/usr/share:/usr/share/runtime/share:/run/host/user-share:/run/host/share",
            "XDG_CONFIG_DIRS": "/app/etc/xdg:/etc/xdg",
            "XDG_DATA_HOME": "/home/me/.var/app/xyz.onyxlauncher.Onyx/data",
            "XDG_CACHE_HOME": "/home/me/.var/app/xyz.onyxlauncher.Onyx/cache",
            "LD_LIBRARY_PATH": "/app/lib", "GIO_EXTRA_MODULES": "/app/lib/gio/modules",
            "GST_PLUGIN_SYSTEM_PATH": "/app/lib/gstreamer-1.0:/usr/lib/extensions/gstreamer-1.0",
            "GTK_PATH": "/app/lib/gtk-3.0", "HOME": "/home/me", "DISPLAY": ":0",
        ]
        XCTAssertEqual(sanitizedEnvironment(env), env)
    }

    func testAppImageWithoutAppDirKeepsPathLists() {
        let env = ["APPIMAGE": "/x.AppImage", "PATH": "/usr/bin:/bin", "LD_LIBRARY_PATH": "/y"]
        XCTAssertEqual(sanitizedEnvironment(env), ["PATH": "/usr/bin:/bin"])
    }
}
