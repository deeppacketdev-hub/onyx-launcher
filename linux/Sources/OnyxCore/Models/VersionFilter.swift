import Foundation

enum VersionFilter: String, CaseIterable, Identifiable {
    case release = "Release"
    case snapshot = "Snapshot"
    case oldBeta = "Old Beta"
    case oldAlpha = "Old Alpha"

    var id: String { rawValue }
}
