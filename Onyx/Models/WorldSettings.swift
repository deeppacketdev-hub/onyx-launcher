import Foundation
import Observation

enum MinecraftGameMode: Int32, CaseIterable, Identifiable {
    case survival = 0
    case creative = 1
    case adventure = 2
    case spectator = 3
    
    var id: Int32 { rawValue }
    
    var localizationKey: String { "ws_mode_\(self)" }
    
    var icon: String {
        switch self {
        case .survival: return "heart.fill"
        case .creative: return "star.fill"
        case .adventure: return "map.fill"
        case .spectator: return "eye.fill"
        }
    }
}

enum MinecraftDifficulty: Int8, CaseIterable, Identifiable {
    case peaceful = 0
    case easy = 1
    case normal = 2
    case hard = 3
    
    var id: Int8 { rawValue }
    
    var localizationKey: String { "ws_difficulty_\(self)" }
    
    var icon: String {
        switch self {
        case .peaceful: return "leaf.fill"
        case .easy: return "shield.fill"
        case .normal: return "flame.fill"
        case .hard: return "bolt.fill"
        }
    }
}

@Observable
final class WorldSettings: @unchecked Sendable {
    var levelName: String = ""
    var gameMode: MinecraftGameMode = .survival
    var difficulty: MinecraftDifficulty = .normal
    var isHardcore: Bool = false
    var allowCommands: Bool = false
    
    var spawnX: Int32 = 0
    var spawnY: Int32 = 64
    var spawnZ: Int32 = 0
    
    var dayTime: Int64 = 0
    var gameTime: Int64 = 0
    var isRaining: Bool = false
    var isThundering: Bool = false
    var rainTime: Int32 = 0
    var thunderTime: Int32 = 0
    
    var borderCenterX: Double = 0.0
    var borderCenterZ: Double = 0.0
    var borderSize: Double = 60000000.0
    var borderDamagePerBlock: Double = 0.2
    var borderSafeZone: Double = 5.0
    var borderWarningBlocks: Double = 5.0
    var borderWarningTime: Double = 15.0
    
    // Values as text, whatever the type of the tag
    var gameRules: [(key: String, value: String)] = []
    
    // Read-only: applyToNBT() does not write these
    var seed: Int64 = 0
    var dataVersion: Int32 = 0
    var lastPlayedTimestamp: Int64 = 0
    var versionName: String = ""
    
    // The whole tree as it was read, so tags this class does not know survive a save
    var rootName: String = ""
    var fullNBT: NBTTag = .compound([:])
    
    init(rootName: String, tag: NBTTag) {
        self.rootName = rootName
        self.fullNBT = tag
        
        guard case .compound(let root) = tag else {
            return
        }
        
        // Minecraft wraps everything in "Data", but accept a flat file too
        let dataTag: [String: NBTTag]
        if case .compound(let dt) = root["Data"] {
            dataTag = dt
        } else {
            dataTag = root
        }
        
        if case .string(let name) = dataTag["LevelName"] {
            levelName = name
        }
        if case .int(let gm) = dataTag["GameType"] {
            gameMode = MinecraftGameMode(rawValue: gm) ?? .survival
        }
        if case .byte(let d) = dataTag["Difficulty"] {
            difficulty = MinecraftDifficulty(rawValue: d) ?? .normal
        }
        if case .byte(let h) = dataTag["hardcore"] {
            isHardcore = h != 0
        }
        if case .byte(let c) = dataTag["allowCommands"] {
            allowCommands = c != 0
        }
        
        if case .int(let x) = dataTag["SpawnX"] { spawnX = x }
        if case .int(let y) = dataTag["SpawnY"] { spawnY = y }
        if case .int(let z) = dataTag["SpawnZ"] { spawnZ = z }
        
        if case .long(let dt) = dataTag["DayTime"] { dayTime = dt }
        if case .long(let gt) = dataTag["Time"] { gameTime = gt }
        if case .byte(let r) = dataTag["raining"] { isRaining = r != 0 }
        if case .byte(let t) = dataTag["thundering"] { isThundering = t != 0 }
        if case .int(let rt) = dataTag["rainTime"] { rainTime = rt }
        if case .int(let tt) = dataTag["thunderTime"] { thunderTime = tt }
        
        if case .double(let cx) = dataTag["BorderCenterX"] { borderCenterX = cx }
        if case .double(let cz) = dataTag["BorderCenterZ"] { borderCenterZ = cz }
        if case .double(let bs) = dataTag["BorderSize"] { borderSize = bs }
        if case .double(let bd) = dataTag["BorderDamagePerBlock"] { borderDamagePerBlock = bd }
        if case .double(let sz) = dataTag["BorderSafeZone"] { borderSafeZone = sz }
        if let wbTag = dataTag["BorderWarningBlocks"] {
            if case .double(let val) = wbTag { borderWarningBlocks = val }
            else if case .int(let val) = wbTag { borderWarningBlocks = Double(val) }
            else if case .float(let val) = wbTag { borderWarningBlocks = Double(val) }
        }
        if let wtTag = dataTag["BorderWarningTime"] {
            if case .double(let val) = wtTag { borderWarningTime = val }
            else if case .int(let val) = wtTag { borderWarningTime = Double(val) }
            else if case .float(let val) = wtTag { borderWarningTime = Double(val) }
        }
        
        // A rule can be a string or a typed tag
        if case .compound(let rules) = dataTag["GameRules"] {
            var parsed: [(key: String, value: String)] = []
            for (key, tag) in rules.sorted(by: { $0.key < $1.key }) {
                let strVal: String
                switch tag {
                case .string(let val): strVal = val
                case .byte(let val): strVal = val != 0 ? "true" : "false"
                case .int(let val): strVal = "\(val)"
                case .long(let val): strVal = "\(val)"
                case .float(let val): strVal = "\(val)"
                case .double(let val): strVal = "\(val)"
                case .short(let val): strVal = "\(val)"
                default: continue
                }
                parsed.append((key: key, value: strVal))
            }
            gameRules = parsed
        }
        
        if case .long(let s) = dataTag["RandomSeed"] {
            seed = s
        }
        // Newer versions keep the seed in WorldGenSettings
        if seed == 0, case .compound(let wgs) = dataTag["WorldGenSettings"],
           case .long(let s) = wgs["seed"] {
            seed = s
        }
        if case .int(let dv) = dataTag["DataVersion"] { dataVersion = dv }
        if case .long(let lp) = dataTag["LastPlayed"] { lastPlayedTimestamp = lp }
        if case .compound(let ver) = dataTag["Version"],
           case .string(let vn) = ver["Name"] {
            versionName = vn
        }
    }
    
    func applyToNBT() -> NBTTag {
        guard case .compound(var root) = fullNBT else {
            return fullNBT
        }
        
        var dataTag: [String: NBTTag]
        let hasDataWrapper: Bool
        if case .compound(let dt) = root["Data"] {
            dataTag = dt
            hasDataWrapper = true
        } else {
            dataTag = root
            hasDataWrapper = false
        }
        
        dataTag["LevelName"] = .string(levelName)
        dataTag["GameType"] = .int(gameMode.rawValue)
        dataTag["Difficulty"] = .byte(difficulty.rawValue)
        dataTag["hardcore"] = .byte(isHardcore ? 1 : 0)
        dataTag["allowCommands"] = .byte(allowCommands ? 1 : 0)
        
        // In singleplayer the player's own game mode is stored here
        if case .compound(var player) = dataTag["Player"] {
            player["playerGameType"] = .int(gameMode.rawValue)
            dataTag["Player"] = .compound(player)
        }
        
        dataTag["SpawnX"] = .int(spawnX)
        dataTag["SpawnY"] = .int(spawnY)
        dataTag["SpawnZ"] = .int(spawnZ)
        
        dataTag["DayTime"] = .long(dayTime)
        dataTag["Time"] = .long(gameTime)
        dataTag["raining"] = .byte(isRaining ? 1 : 0)
        dataTag["thundering"] = .byte(isThundering ? 1 : 0)
        dataTag["rainTime"] = .int(rainTime)
        dataTag["thunderTime"] = .int(thunderTime)
        
        dataTag["BorderCenterX"] = .double(borderCenterX)
        dataTag["BorderCenterZ"] = .double(borderCenterZ)
        dataTag["BorderSize"] = .double(borderSize)
        dataTag["BorderDamagePerBlock"] = .double(borderDamagePerBlock)
        dataTag["BorderSafeZone"] = .double(borderSafeZone)
        dataTag["BorderWarningBlocks"] = .double(borderWarningBlocks)
        dataTag["BorderWarningTime"] = .double(borderWarningTime)
        
        var rulesDict: [String: NBTTag] = [:]
        for rule in gameRules {
            rulesDict[rule.key] = .string(rule.value)
        }
        dataTag["GameRules"] = .compound(rulesDict)
        
        if hasDataWrapper {
            root["Data"] = .compound(dataTag)
            return .compound(root)
        } else {
            return .compound(dataTag)
        }
    }
}
