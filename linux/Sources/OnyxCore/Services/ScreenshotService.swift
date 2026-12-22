import Foundation
import Observation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(OSLog)
import OSLog
#endif

private let screenshotLogger = Logger(subsystem: "com.onyx.launcher", category: "ScreenshotService")

struct ScreenshotItem: Identifiable, Hashable, Sendable {
    let id: UUID
    let fileURL: URL
    let instanceId: UUID
    let instanceName: String
    let creationDate: Date
    let fileSize: String
    let resolution: String

    func hash(into hasher: inout Hasher) {
        hasher.combine(fileURL)
    }

    static func ==(lhs: ScreenshotItem, rhs: ScreenshotItem) -> Bool {
        lhs.fileURL == rhs.fileURL
    }
}

@MainActor
@Observable
final class ScreenshotService {
    var screenshots: [ScreenshotItem] = []
    var isLoading = false
    var viewerSelectedItem: ScreenshotItem? = nil
    var viewerContextItems: [ScreenshotItem] = []

    func loadScreenshots(instances: [Instance], instancesRoot: URL) async {
        isLoading = true
        
        let instanceData = instances.map { (id: $0.id, name: $0.name, directoryName: $0.directoryName) }
        
        let items = await Task.detached(priority: .userInitiated) { () -> [ScreenshotItem] in
            var foundItems: [ScreenshotItem] = []
            let fm = FileManager.default
            let byteFormatter = ByteCountFormatter()
            byteFormatter.allowedUnits = [.useAll]
            byteFormatter.countStyle = .file

            for data in instanceData {
                let screenshotsDir = instancesRoot
                    .appendingPathComponent(data.directoryName)
                    .appendingPathComponent(".minecraft")
                    .appendingPathComponent("screenshots")

                guard fm.fileExists(atPath: screenshotsDir.path(percentEncoded: false)) else {
                    continue
                }

                do {
                    let files = try fm.contentsOfDirectory(
                        at: screenshotsDir,
                        includingPropertiesForKeys: [.creationDateKey, .fileSizeKey],
                        options: [.skipsHiddenFiles]
                    )

                    let imageExtensions = ["png", "jpg", "jpeg"]
                    for file in files {
                        guard imageExtensions.contains(file.pathExtension.lowercased()) else {
                            continue
                        }

                        let attributes = try fm.attributesOfItem(atPath: file.path(percentEncoded: false))
                        // On Linux .creationDate is the inode change time, which any chmod or rename resets
                        #if os(Linux)
                        let creationDate = attributes[.modificationDate] as? Date
                            ?? attributes[.creationDate] as? Date
                            ?? Date()
                        #else
                        let creationDate = attributes[.creationDate] as? Date ?? Date()
                        #endif
                        let size = attributes[.size] as? Int64 ?? 0
                        let sizeString = byteFormatter.string(fromByteCount: size)

                        let resolution = fetchResolution(for: file)

                        let item = ScreenshotItem(
                            id: UUID(),
                            fileURL: file,
                            instanceId: data.id,
                            instanceName: data.name,
                            creationDate: creationDate,
                            fileSize: sizeString,
                            resolution: resolution
                        )
                        foundItems.append(item)
                    }
                } catch {
                    screenshotLogger.error("Failed to read screenshots for \(data.name): \(error.localizedDescription)")
                }
            }

            return foundItems.sorted { $0.creationDate > $1.creationDate }
        }.value

        self.screenshots = items
        self.isLoading = false
    }

    /// Returns false if the file is still there.
    @discardableResult
    func deleteScreenshot(_ item: ScreenshotItem) -> Bool {
        do {
            try FileManager.default.removeItem(at: item.fileURL)
            screenshots.removeAll { $0.fileURL == item.fileURL }
            return true
        } catch {
            screenshotLogger.error("Failed to delete screenshot: \(error.localizedDescription)")
            return false
        }
    }
}

// MARK: - Images

#if !canImport(ImageIO)
private func fetchResolution(for url: URL) -> String {
    do {
        guard let size = try ImageMagic.pixelSize(ofFileAt: url) else { return "Unknown" }
        return "\(size.width) × \(size.height)"
    } catch {
        return "Unknown"
    }
}
#else
private func fetchResolution(for url: URL) -> String {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else {
        return "Unknown"
    }
    return "\(width) × \(height)"
}
#endif
