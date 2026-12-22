import Foundation

/// The time zone to give a `DateFormatter` on Linux.
///
/// `DateFormatter` crashes (SIGILL) on a named zone that has no file in `/usr/share/zoneinfo`, and NixOS does not have
/// that folder. `TimeZone.current` still returns a named zone there, so it is replaced by a fixed one with the current
/// offset. Times from the other side of a DST change are then an hour off.
public enum TimeZoneCompat {
    /// The only place CoreFoundation looks in, it ignores `TZDIR`.
    static let coreFoundationZoneInfo = URL(fileURLWithPath: "/usr/share/zoneinfo", isDirectory: true)

    public static var forFormatters: TimeZone {
        #if os(Linux)
        formatterZone(for: .current, zoneInfo: coreFoundationZoneInfo)
        #else
        .current
        #endif
    }

    static func formatterZone(for zone: TimeZone, zoneInfo: URL, now: Date = Date()) -> TimeZone {
        let identifier = zone.identifier
        if identifier == "GMT" || identifier == "UTC" || identifier.hasPrefix("GMT+") || identifier.hasPrefix("GMT-") {
            return zone // built into CoreFoundation, no file needed
        }
        let file = zoneInfo.appendingPathComponent(identifier).path(percentEncoded: false)
        var isDirectory: ObjCBool = false
        if !identifier.isEmpty, !identifier.contains(".."),
           FileManager.default.fileExists(atPath: file, isDirectory: &isDirectory), !isDirectory.boolValue {
            return zone
        }
        return TimeZone(secondsFromGMT: zone.secondsFromGMT(for: now)) ?? TimeZone(secondsFromGMT: 0) ?? zone
    }
}
