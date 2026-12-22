import Foundation

/// How much memory (`-Xmx`) to give Minecraft. With too much the system starts to swap, which means long stutters on
/// an 8 GB machine. With too little a big modpack spends its time in the garbage collector.
enum HeapAdvice {
    /// Warn before giving the game more than this share of the physical RAM
    static let tooLargeShare = 0.65

    static var physicalMB: Int {
        Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
    }

    static func isTooLarge(ramMB: Int, physicalMB: Int) -> Bool {
        physicalMB > 0 && Double(ramMB) > Double(physicalMB) * tooLargeShare
    }

    /// Half the RAM, rounded down to a 512 MB step, but at least 2 GB.
    static func suggestedMB(physicalMB: Int) -> Int {
        max(2048, halfInSteps(physicalMB))
    }

    /// For a modpack that was just installed: 6 GB above 150 mods, 8 GB above 300, but at most half the RAM.
    /// Nil means leave the value alone: the pack is small, the player changed it or the new one would not be higher.
    static func modpackMB(modCount: Int, currentMB: Int, defaultMB: Int, physicalMB: Int) -> Int? {
        let wanted: Int
        if modCount > 300 {
            wanted = 8192
        } else if modCount > 150 {
            wanted = 6144
        } else {
            return nil
        }
        guard currentMB == defaultMB else { return nil }
        let target = min(wanted, halfInSteps(physicalMB))
        return target > currentMB ? target : nil
    }

    /// The paths are relative to `.minecraft`, like "mods/sodium.jar".
    static func modCount(inPackFiles files: [String]) -> Int {
        files.filter { $0.hasPrefix("mods/") && ($0.hasSuffix(".jar") || $0.hasSuffix(".jar.disabled")) }.count
    }

    /// For display: "6" or "4.5"
    static func gigabytes(_ megabytes: Int) -> String {
        let value = Double(megabytes) / 1024
        return value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func halfInSteps(_ physicalMB: Int) -> Int {
        (physicalMB / 2) / 512 * 512
    }
}
