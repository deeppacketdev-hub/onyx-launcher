import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Observation
#if canImport(OSLog)
import OSLog
#endif

private let instanceStoreLogger = Logger(subsystem: "com.onyx.launcher", category: "InstanceStore")

/// The instances on disk: one folder each, with an `instance.json` and the game files.
@MainActor
@Observable
final class InstanceStore {
    var instances: [Instance] = []
    /// Instances being copied right now. Duplicating one of them again does nothing until the copy is done.
    private(set) var duplicatingIds: Set<UUID> = []
    private var instancesRoot: URL?

    func loadInstances(from directory: URL) {
        instancesRoot = directory
        guard FileManager.default.fileExists(atPath: directory.path(percentEncoded: false)) else {
            instances = []
            return
        }

        // Creating, copying or renaming one instance reloads them all. A game that is running must keep its status
        let liveStatuses = Dictionary(
            instances
                .filter { $0.status == .running || $0.status == .stopping }
                .map { ($0.id, $0.status) },
            uniquingKeysWith: { first, _ in first }
        )

        do {
            let contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )

            let loaded: [(folderName: String, instance: Instance)] = contents.compactMap { folder in
                let configFile = folder.appendingPathComponent("instance.json")
                guard FileManager.default.fileExists(atPath: configFile.path(percentEncoded: false)) else {
                    return nil
                }
                do {
                    let data = try Data(contentsOf: configFile)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    var instance = try decoder.decode(Instance.self, from: data)
                    
                    if let liveStatus = liveStatuses[instance.id] {
                        instance.status = liveStatus
                    } else if instance.status == .running || instance.status == .stopping
                                || instance.status == .preparing || instance.status == .downloading {
                        // Left over from a launcher that quit or crashed. Also resets one that is being prepared
                        instance.status = .ready
                    }
                    
                    return (folder.lastPathComponent, instance)
                } catch {
                    instanceStoreLogger.error("Failed to load \(folder.lastPathComponent): \(error.localizedDescription)")
                    return nil
                }
            }
            let separated = Self.separatingCopies(loaded)
            for instance in separated.changed {
                persistRepairedInstance(instance, in: directory)
            }
            instances = separated.instances.sorted { $0.createdAt > $1.createdAt }
        } catch {
            instanceStoreLogger.error("Failed to enumerate instances: \(error.localizedDescription)")
            instances = []
        }
    }

    /// Makes every folder its own instance. A folder copied together with its instance.json (in a file manager, from a backup)
    /// still has the id and folderName of its source, so an action on one copy would hit the other.
    /// Each instance is pointed at the folder it was read from. If several share an id, the one played last keeps it.
    /// `changed` has the instances whose instance.json must be rewritten.
    nonisolated static func separatingCopies(_ loaded: [(folderName: String, instance: Instance)]) -> (instances: [Instance], changed: [Instance]) {
        var instances: [Instance] = []
        var changedIds: Set<UUID> = []
        for entry in loaded {
            var instance = entry.instance
            if instance.directoryName != entry.folderName {
                instance.folderName = entry.folderName
                changedIds.insert(instance.id)
            }
            instances.append(instance)
        }

        let groups = Dictionary(grouping: instances.indices, by: { instances[$0].id })
        for (id, indices) in groups where indices.count > 1 {
            let keeper = indices.min { lhs, rhs in
                let a = instances[lhs], b = instances[rhs]
                let playedA = a.lastPlayedAt ?? .distantPast, playedB = b.lastPlayedAt ?? .distantPast
                if playedA != playedB { return playedA > playedB }
                return a.directoryName < b.directoryName
            }
            for index in indices where index != keeper {
                instances[index].id = UUID()
                changedIds.insert(instances[index].id)
                instanceStoreLogger.warning("Folder \(instances[index].directoryName, privacy: .public) copied instance \(id.uuidString, privacy: .public): it gets its own id")
            }
        }
        return (instances, instances.filter { changedIds.contains($0.id) })
    }

    private func persistRepairedInstance(_ instance: Instance, in root: URL) {
        let configFile = root.appendingPathComponent(instance.directoryName).appendingPathComponent("instance.json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(instance).write(to: configFile, options: .atomic)
        } catch {
            instanceStoreLogger.error("Could not save the repaired \(instance.directoryName, privacy: .public)/instance.json: \(error.localizedDescription)")
        }
    }

    /// Returns the instance as it was written, with a number added if the name was taken. Nil if writing failed.
    @discardableResult
    func createInstance(_ instance: Instance, at rootDirectory: URL) -> Instance? {
        var newInstance = instance
        
        // The name and the folder must be free. Writing into a used folder would overwrite that instance
        var counter = 1
        let originalName = newInstance.name
        while instances.contains(where: { $0.name == newInstance.name || $0.directoryName == newInstance.directoryName }) {
            newInstance.name = "\(originalName) (\(counter))"
            newInstance.folderName = Instance.generateSafeFolderName(from: newInstance.name, id: newInstance.id)
            counter += 1
        }

        let instanceDir = rootDirectory.appendingPathComponent(newInstance.directoryName)
        let minecraftDir = instanceDir.appendingPathComponent(".minecraft")
        let fm = FileManager.default

        do {
            try fm.createDirectory(at: minecraftDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: minecraftDir.appendingPathComponent("mods"), withIntermediateDirectories: true)
            try fm.createDirectory(at: minecraftDir.appendingPathComponent("resourcepacks"), withIntermediateDirectories: true)
            try fm.createDirectory(at: minecraftDir.appendingPathComponent("shaderpacks"), withIntermediateDirectories: true)
            try fm.createDirectory(at: minecraftDir.appendingPathComponent("saves"), withIntermediateDirectories: true)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(newInstance)
            try data.write(to: instanceDir.appendingPathComponent("instance.json"), options: .atomic)

            loadInstances(from: rootDirectory)
            return newInstance
        } catch {
            instanceStoreLogger.error("Failed to create instance: \(error.localizedDescription)")
            return nil
        }
    }

    func saveInstance(_ instance: Instance) {
        guard let root = instancesRoot else { return }
        let instanceDir = root.appendingPathComponent(instance.directoryName)
        let configFile = instanceDir.appendingPathComponent("instance.json")

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(instance)
            try data.write(to: configFile, options: .atomic)

            if let index = instances.firstIndex(where: { $0.id == instance.id }) {
                instances[index] = instance
            }
        } catch {
            instanceStoreLogger.error("Failed to save instance: \(error.localizedDescription)")
        }
    }

    /// Moves the instance folder to the Trash. Returns false if it is still there.
    @discardableResult
    func deleteInstance(_ instance: Instance) -> Bool {
        guard let root = instancesRoot else {
            instanceStoreLogger.error("Cannot delete instance: InstanceStore not initialized")
            return false
        }
        let instanceDir = root.appendingPathComponent(instance.directoryName)

        do {
            // Foundation on Linux has no trashItem
            #if os(Linux)
            try TrashCompat.trashItem(at: instanceDir)
            #else
            try FileManager.default.trashItem(at: instanceDir, resultingItemURL: nil)
            #endif
            instances.removeAll { $0.id == instance.id }
            return true
        } catch {
            instanceStoreLogger.error("Failed to move instance '\(instance.name)' to the Trash: \(error.localizedDescription)")
            return false
        }
    }

    /// Copies the whole folder and returns the id of the new instance. Worlds and mods are often gigabytes, so the
    /// copying runs off the main actor. It goes to a hidden folder first, which `loadInstances` skips. Otherwise a
    /// reload in the middle would find half an instance that still has the id of its source.
    @discardableResult
    func duplicateInstance(_ instance: Instance) async -> UUID? {
        guard let root = instancesRoot, !duplicatingIds.contains(instance.id) else { return nil }
        duplicatingIds.insert(instance.id)
        defer { duplicatingIds.remove(instance.id) }
        let fm = FileManager.default

        var copyName = "\(instance.name) (Copy)"
        var counter = 2
        var newId = UUID()
        var safeFolderName = Instance.generateSafeFolderName(from: copyName, id: newId)
        while fm.fileExists(atPath: root.appendingPathComponent(safeFolderName).path(percentEncoded: false)) {
            copyName = "\(instance.name) (Copy \(counter))"
            newId = UUID()
            safeFolderName = Instance.generateSafeFolderName(from: copyName, id: newId)
            counter += 1
        }

        let sourceDir = root.appendingPathComponent(instance.directoryName)
        let destDir = root.appendingPathComponent(safeFolderName)
        let stagingDir = root.appendingPathComponent(".dup-\(newId.uuidString)")

        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.copyItem(at: sourceDir, to: stagingDir)
            }.value

            // The copy starts without a history of its own, the rest stays as it was
            var cloned = instance
            cloned.id = newId
            cloned.name = copyName
            cloned.folderName = safeFolderName
            cloned.createdAt = Date()
            cloned.lastPlayedAt = nil
            cloned.status = .ready
            cloned.totalPlayTime = 0
            cloned.lastSessionTime = 0
            // The icon is copied with the folder. With the old path, removing it here would delete the one of the source
            if let path = instance.customIconPath {
                let icon = URL(fileURLWithPath: path).lastPathComponent
                if fm.fileExists(atPath: stagingDir.appendingPathComponent(icon).path(percentEncoded: false)) {
                    cloned.customIconPath = destDir.appendingPathComponent(icon).path(percentEncoded: false)
                }
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(cloned)
            try data.write(to: stagingDir.appendingPathComponent("instance.json"), options: .atomic)
            try fm.moveItem(at: stagingDir, to: destDir)

            loadInstances(from: root)
            instanceStoreLogger.info("Duplicated '\(instance.name)' → '\(copyName)'")
            return newId
        } catch {
            instanceStoreLogger.error("Failed to duplicate instance: \(error.localizedDescription)")
            if fm.fileExists(atPath: stagingDir.path(percentEncoded: false)) {
                do {
                    try fm.removeItem(at: stagingDir)
                } catch {
                    instanceStoreLogger.error("Could not remove the partial copy \(stagingDir.lastPathComponent): \(error.localizedDescription)")
                }
            }
            return nil
        }
    }

    /// Renames the folder along with the instance.
    func renameInstance(_ instance: Instance, to newName: String) {
        guard let root = instancesRoot else { return }
        let fm = FileManager.default
        let oldDir = root.appendingPathComponent(instance.directoryName)
        let safeFolderName = Instance.generateSafeFolderName(from: newName, id: instance.id)
        let newDir = root.appendingPathComponent(safeFolderName)

        guard !fm.fileExists(atPath: newDir.path(percentEncoded: false)) || oldDir.path(percentEncoded: false) == newDir.path(percentEncoded: false) else {
            instanceStoreLogger.error("Cannot rename: '\(newName)' already exists")
            return
        }

        do {
            if oldDir.path(percentEncoded: false) != newDir.path(percentEncoded: false) {
                try fm.moveItem(at: oldDir, to: newDir)
            }
            var updated = instance
            updated.name = newName
            updated.folderName = safeFolderName
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(updated)
            try data.write(to: newDir.appendingPathComponent("instance.json"), options: .atomic)
            loadInstances(from: root)
        } catch {
            instanceStoreLogger.error("Failed to rename instance: \(error.localizedDescription)")
        }
    }

    func minecraftDirectory(for instance: Instance) -> URL {
        let root: URL
        if let instancesRoot {
            root = instancesRoot
        } else {
            root = Self.defaultInstancesRoot
            instanceStoreLogger.error("InstanceStore not initialized; using default instances directory \(root.path(percentEncoded: false))")
        }
        return root
            .appendingPathComponent(instance.directoryName)
            .appendingPathComponent(".minecraft")
    }

    /// Same place as `AppDataManager.instancesDirectory`. Only used if `loadInstances` was never called.
    private static var defaultInstancesRoot: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent(AppDataManager.directoryName).appendingPathComponent("instances")
    }

    func modsDirectory(for instance: Instance) -> URL {
        minecraftDirectory(for: instance).appendingPathComponent("mods")
    }

    func shaderpacksDirectory(for instance: Instance) -> URL {
        minecraftDirectory(for: instance).appendingPathComponent("shaderpacks")
    }

    func resourcepacksDirectory(for instance: Instance) -> URL {
        minecraftDirectory(for: instance).appendingPathComponent("resourcepacks")
    }

    func savesDirectory(for instance: Instance) -> URL {
        minecraftDirectory(for: instance).appendingPathComponent("saves")
    }

    /// Drops the Modrinth, CurseForge and modpack entries of files that were deleted by hand.
    func syncInstanceModsMetadata(instanceId: UUID) {
        guard let index = instances.firstIndex(where: { $0.id == instanceId }) else { return }
        var inst = instances[index]
        
        let fm = FileManager.default
        let modsDir = modsDirectory(for: inst)

        // A pack goes once none of its files are left. One recorded without a file list stays.
        if let packs = inst.installedModpacks {
            let minecraftDir = minecraftDirectory(for: inst)
            let kept = packs.filter { !ModpackInstaller.isGone($0, in: minecraftDir) }
            if kept.count != packs.count {
                inst.installedModpacks = kept.isEmpty ? nil : kept
                saveInstance(inst)
            }
        }
        
        guard fm.fileExists(atPath: modsDir.path(percentEncoded: false)) else {
            if inst.installedModrinthFiles != nil || inst.installedCFMeta != nil {
                inst.installedModrinthFiles = nil
                inst.installedCFMeta = nil
                saveInstance(inst)
            }
            return
        }
        
        guard let fileURLs = try? fm.contentsOfDirectory(at: modsDir, includingPropertiesForKeys: nil) else {
            return
        }

        // The same metadata covers resource packs, shaders, data packs and worlds, so look in their folders too
        let minecraftDir = minecraftDirectory(for: inst)
        var fileNamesLower = Set(fileURLs.map { $0.lastPathComponent.lowercased() })
        for folder in ["resourcepacks", "shaderpacks", "datapacks", "saves"] {
            let folderURL = minecraftDir.appendingPathComponent(folder)
            guard fm.fileExists(atPath: folderURL.path(percentEncoded: false)) else { continue }
            do {
                let names = try fm.contentsOfDirectory(atPath: folderURL.path(percentEncoded: false))
                fileNamesLower.formUnion(names.map { $0.lowercased() })
            } catch {
                // No way to tell what is in there, so keep the metadata
                return
            }
        }
        
        var changed = false
        
        if var modrinthFiles = inst.installedModrinthFiles {
            let initialCount = modrinthFiles.count
            modrinthFiles = modrinthFiles.filter { (key, filename) in
                let lowerName = filename.lowercased()
                let cleanLowerName = lowerName.replacingOccurrences(of: ".disabled", with: "")
                
                return fileNamesLower.contains(lowerName) ||
                       fileNamesLower.contains(cleanLowerName) ||
                       fileNamesLower.contains(cleanLowerName + ".disabled")
            }
            if modrinthFiles.count != initialCount {
                inst.installedModrinthFiles = modrinthFiles.isEmpty ? nil : modrinthFiles
                changed = true
            }
        }
        
        if var cfMeta = inst.installedCFMeta {
            let initialCount = cfMeta.count
            cfMeta = cfMeta.filter { (key, values) in
                guard let filename = values.first else { return false }
                let lowerName = filename.lowercased()
                let cleanLowerName = lowerName.replacingOccurrences(of: ".disabled", with: "")
                
                return fileNamesLower.contains(lowerName) ||
                       fileNamesLower.contains(cleanLowerName) ||
                       fileNamesLower.contains(cleanLowerName + ".disabled")
            }
            if cfMeta.count != initialCount {
                inst.installedCFMeta = cfMeta.isEmpty ? nil : cfMeta
                changed = true
            }
        }
        
        if changed {
            saveInstance(inst)
        }
    }
}
