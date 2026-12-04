import Foundation
import os

/// Where everything lives. The app uses `.live`; tests pass a temporary directory.
struct StorageRoot: Sendable, Hashable {
    private static let log = Logger(category: "storage")

    let url: URL

    var library: URL { url.appending(path: "Library", directoryHint: .isDirectory) }
    var foldersFile: URL { library.appending(path: "folders.json") }
    var indexStore: URL { url.appending(path: "LibraryIndex.store") }
    var activityFile: URL { library.appending(path: "activity.json") }
    var smartShelvesFile: URL { library.appending(path: "smart-shelves.json") }
    var deleting: URL { url.appending(path: "Deleting", directoryHint: .isDirectory) }
    /// Where a notebook coming in from the synced copy is assembled before it is swapped into the library.
    var arriving: URL { url.appending(path: "Arriving", directoryHint: .isDirectory) }
    var stickers: URL { url.appending(path: "Stickers", directoryHint: .isDirectory) }
    var papers: URL { url.appending(path: "Papers", directoryHint: .isDirectory) }

    func package(_ id: UUID) -> URL {
        library.appending(path: "\(id.uuidString).\(Self.packageExtension)", directoryHint: .isDirectory)
    }

    /// A new folder in `Arriving/` for a notebook to be put together in, before it is moved into the library.
    func staging(_ id: UUID) -> URL {
        arriving.appending(path: "\(id.uuidString)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    /// Moves a notebook's package into `Deleting/` under a name of its own, which a quit leaves to be swept. Returns where it went.
    func moveToDeleting(_ id: UUID) throws -> URL {
        let fileManager = FileManager.default
        let tombstone = deleting.appending(path: "\(id.uuidString)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: deleting, withIntermediateDirectories: true)
        try fileManager.moveItem(at: package(id), to: tombstone)
        return tombstone
    }

    /// Deletes a notebook's package: one move out of the library, then its files.
    func removePackage(_ id: UUID) throws {
        let tombstone = try moveToDeleting(id)
        try? FileManager.default.removeItem(at: tombstone)
    }

    /// Writes one of the library's own files whole, making `Library/` first.
    func writeLibraryFile(_ file: URL, _ data: () throws -> Data) throws {
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try data().write(to: file, options: .atomic)
    }

    static let packageExtension = "manicule"
    static let legacyPackageExtension = "scribe"

    /// A random name for this device's library. Left out of backups, so an iPad restored from one names itself afresh.
    var deviceID: String {
        let file = url.appending(path: "device-id")
        if let data = try? Data(contentsOf: file), let id = String(data: data, encoding: .utf8), !id.isEmpty { return id }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? Data(UUID().uuidString.utf8).write(to: file, options: .withoutOverwriting)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var marked = file
        try? marked.setResourceValues(excluded)
        return (try? Data(contentsOf: file)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    static let live: StorageRoot = {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["MANICULE_STORAGE_ROOT"] {
            return StorageRoot(url: URL(filePath: override, directoryHint: .isDirectory))
        }
        #endif
        return StorageRoot(url: URL.applicationSupportDirectory)
    }()

    func packageIDs() -> [UUID] {
        (try? listPackageIDs()) ?? []
    }

    /// The same, for a sync: a library that can't be listed throws, and is never taken for one with no notebooks.
    func listPackageIDs() throws -> [UUID] {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        return contents.compactMap { url in
            url.pathExtension == Self.packageExtension ? UUID(uuidString: url.deletingPathExtension().lastPathComponent) : nil
        }
    }

    /// Renames the `<uuid>.scribe` packages an older build wrote, and returns their IDs. One that already has a
    /// successor is left as it is; so is anything that isn't named by a UUID.
    @discardableResult
    func adoptLegacyPackages() -> [UUID] {
        let fileManager = FileManager.default
        let contents = (try? fileManager.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? []
        return contents.compactMap { url in
            guard url.pathExtension == Self.legacyPackageExtension, let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !fileManager.fileExists(atPath: package(id).path(percentEncoded: false)) else { return nil }
            do {
                try fileManager.moveItem(at: url, to: package(id))
                return id
            } catch {
                Self.log.error("could not adopt \(url.lastPathComponent): \(error.localizedDescription)")
                return nil
            }
        }
    }
}

enum Quarantine {
    /// Renames a damaged file to `<name>.corrupt` (or `.corrupt-2`, …) so it's kept and never overwritten.
    @discardableResult
    static func move(_ url: URL) throws -> URL {
        let fileManager = FileManager.default
        var target = url.appendingPathExtension("corrupt")
        var suffix = 2
        while fileManager.fileExists(atPath: target.path(percentEncoded: false)) {
            target = url.appendingPathExtension("corrupt-\(suffix)")
            suffix += 1
        }
        try fileManager.moveItem(at: url, to: target)
        return target
    }

    /// A file decoded, or nil when there is none. One that is there and won't decode is set aside first.
    static func read<Value>(_ url: URL, _ decode: (Data) -> Value?) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let value = decode(data) else {
            _ = try? move(url)
            return nil
        }
        return value
    }
}

extension URL {
    /// When the file's contents last changed, nil when that can't be read.
    var contentModificationDate: Date? {
        (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

extension NSError {
    /// Whether this, or an error it came from, is a full disk.
    var isOutOfSpace: Bool {
        (domain == NSCocoaErrorDomain && code == NSFileWriteOutOfSpaceError)
            || (domain == NSPOSIXErrorDomain && code == Int(ENOSPC))
            || (userInfo[NSUnderlyingErrorKey] as? NSError)?.isOutOfSpace == true
    }
}
