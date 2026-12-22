import Foundation

/// A kind of content, and what Modrinth, CurseForge and the game folder call it.
enum BrowserCategory: String, CaseIterable, Identifiable {
    case mods = "Mods"
    case modpacks = "Modpacks"
    case resourcePacks = "Resource Packs"
    case shaders = "Shaders"
    case worlds = "Worlds"
    case dataPacks = "Data Packs"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .mods: return "puzzlepiece.fill"
        case .modpacks: return "shippingbox.fill"
        case .resourcePacks: return "paintbrush.fill"
        case .shaders: return "sparkles"
        case .worlds: return "globe.americas.fill"
        case .dataPacks: return "cpu"
        }
    }

    var modrinthType: ModrinthProjectType {
        switch self {
        case .mods: return .mod
        case .modpacks: return .modpack
        case .resourcePacks: return .resourcepack
        case .shaders: return .shader
        case .worlds: return .mod // Modrinth has no worlds, this is only a placeholder
        case .dataPacks: return .datapack
        }
    }

    var curseForgeClassId: Int {
        switch self {
        case .mods: return 6
        case .modpacks: return 4471
        case .resourcePacks: return 12
        case .shaders: return 6552
        case .worlds: return 17
        case .dataPacks: return 6945
        }
    }

    var targetSubfolder: String {
        switch self {
        case .mods: return "mods"
        case .modpacks: return "modpacks"
        case .resourcePacks: return "resourcepacks"
        case .shaders: return "shaderpacks"
        case .worlds: return "saves"
        case .dataPacks: return "datapacks"
        }
    }

    static func from(modrinthType: String?) -> BrowserCategory {
        switch modrinthType?.lowercased() {
        case "mod": return .mods
        case "modpack": return .modpacks
        case "resourcepack": return .resourcePacks
        case "shader": return .shaders
        case "datapack": return .dataPacks
        default: return .mods
        }
    }

    static func from(cfClassId: Int?) -> BrowserCategory {
        switch cfClassId {
        case 6: return .mods
        case 4471: return .modpacks
        case 12: return .resourcePacks
        case 6552: return .shaders
        case 17: return .worlds
        case 6945: return .dataPacks
        default: return .mods
        }
    }
}
