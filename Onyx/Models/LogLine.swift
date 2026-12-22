import Foundation

struct LogLine: Identifiable {
    let id = UUID()
    let text: String
    let type: LogType
    let timestamp: Date = Date()
}

enum LogType: CustomStringConvertible {
    case info
    case warning
    case error
    case game

    var description: String {
        switch self {
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        case .game: return "GAME"
        }
    }
}
