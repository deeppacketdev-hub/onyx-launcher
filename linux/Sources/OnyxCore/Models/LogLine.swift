import Foundation

struct LogLine: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let text: String
    let type: LogType
    let timestamp: Date

    init(id: UUID = UUID(), text: String, type: LogType, timestamp: Date = Date()) {
        self.id = id
        self.text = text
        self.type = type
        self.timestamp = timestamp
    }
}

enum LogType: String, Codable, Sendable, CustomStringConvertible {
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
