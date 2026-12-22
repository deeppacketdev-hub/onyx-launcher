import Observation

/// Languages the game can be started in.
enum AppLanguage: String, Codable, CaseIterable {
    case de, en, es, fr, pl, uk
}

/// English text for the keys this code uses, mostly errors.
@MainActor
@Observable
final class Localization {
    func t(_ key: String) -> String {
        Self.english[key] ?? key
    }

    private static let english: [String: String] = [
        "horizon_error_unsupported_mac": "Horizon runs only on Macs with Apple silicon.",
        "horizon_error_network": "Could not reach GitHub or Mojang. Check your connection and try again.",
        "horizon_error_no_mac_release": "The latest Horizon release has no build for macOS.",
        "horizon_error_signature": "The Horizon release signature is invalid, so it was not installed.",
        "horizon_error_checksum": "The downloaded Horizon archive does not match its checksum. Try again.",
        "horizon_error_archive": "The Horizon archive has an unexpected layout.",
        "horizon_error_incompatible": "This Horizon version is not compatible with Onyx yet. Stay on the installed version.",
        "horizon_error_files": "Could not read or write Horizon's files.",
        "horizon_error_game_files": "Could not download the Minecraft files Horizon needs.",
        "horizon_error_java": "Could not install the Java version Horizon needs to prepare its resources.",
        "horizon_error_prepare": "Preparing Horizon's resources failed. The log has the details.",
        "horizon_error_not_installed": "Horizon is not installed.",
        "horizon_error_not_prepared": "Horizon's resources are not prepared yet.",
        "horizon_error_no_microsoft_account": "Horizon needs a Microsoft account that owns Minecraft: Java Edition.",
        "horizon_error_sign_in_expired": "The Microsoft sign-in has expired. Sign in to the account again.",
        "horizon_error_already_running": "Horizon is already running.",
        "horizon_error_busy": "Another download is in progress. Wait for it to finish.",
        "horizon_error_launch": "Horizon could not start. The log has the details.",
        "horizon_mods_needs_newer": "Needs a newer Horizon: update it first.",
        "horizon_mods_error_no_version": "No version of it is made for this Minecraft.",
        "horizon_mods_error_network": "Can't reach Horizon's mod registry.",
        "horizon_mods_error_schema": "The registry's list needs a newer Onyx.",
        "horizon_mods_error_index": "The registry sent a list Onyx can't read.",
        "horizon_mods_error_not_https": "The file isn't on a secure (https) address: nothing was installed.",
        "horizon_mods_error_too_large": "The file is larger than the registry allows (64 MB).",
        "horizon_mods_error_size": "The download isn't the size the registry lists: nothing was installed.",
        "horizon_mods_error_checksum": "The download doesn't match the checksum the registry reviewed: nothing was installed.",
        "horizon_mods_error_signature": "The author's signature doesn't match: nothing was installed.",
        "horizon_mods_error_name": "The registry entry has an invalid name: nothing was installed.",
        "horizon_mods_error_taken_down": "The registry took it down.",
        "horizon_mods_error_in_the_way": "A file Onyx didn't install is in the way: move it out of the game folder first.",
        "horizon_mods_error_files": "Couldn't write to Horizon's game folder.",
        "horizon_mods_error_not_ready": "Install and prepare Horizon first.",
        "horizon_rp_error_modrinth": "Can't reach Modrinth.",
        "horizon_rp_error_download": "The download failed: nothing was installed.",
        "horizon_mods_running": "Horizon is running: close it to install, remove or switch mods and packs.",
        "horizon_error_java_running": "A Minecraft that Onyx started is running: close it before starting Horizon.",
        "java_rosetta_required": "This Minecraft version needs Rosetta 2. Install it in Terminal with: softwareupdate --install-rosetta",
        "java_checksum_mismatch": "The Java download does not match the checksum its vendor published. Check your connection and try again.",
        "mod_error_download": "Download failed or the file was damaged",
        "mod_error_duplicate": "Already installed in this instance",
        "modpack_error_version": "This modpack is made for a different Minecraft version or mod loader",
        "ws_mode_survival": "Survival",
        "ws_mode_creative": "Creative",
        "ws_mode_adventure": "Adventure",
        "ws_mode_spectator": "Spectator",
        "ws_difficulty_peaceful": "Peaceful",
        "ws_difficulty_easy": "Easy",
        "ws_difficulty_normal": "Normal",
        "ws_difficulty_hard": "Hard",
    ]
}
