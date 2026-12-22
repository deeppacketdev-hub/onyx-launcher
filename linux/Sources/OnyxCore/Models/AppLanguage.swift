import Foundation

enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case de = "Deutsch"
    case en = "English"
    case es = "Español"
    case fr = "Français"
    case pl = "Polski"
    case uk = "Українська"

    var id: String { rawValue }
}
