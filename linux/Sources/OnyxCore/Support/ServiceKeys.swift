/// Keys and ids for the services this code talks to. Ours are not published, so put your own here.
enum ServiceKeys {
    /// https://console.curseforge.com
    static let curseForge = ""
    /// https://account.ely.by/dev/applications
    static let elyClientId = ""
    /// Modrinth wants the name of the app and a way to reach its author, so use your own.
    static let userAgent = "onyx-core (https://github.com/deeppacketdev-hub/onyx-launcher)"
    /// The service name that sign-ins are stored under in the keyring
    static let accountsKeychainService = "com.onyx.launcher.open.accounts"
}
