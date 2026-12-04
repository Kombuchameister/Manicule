import Foundation
import os

/// A folder the user picked, in iCloud Drive or anywhere the Files app reaches, that stands in for the app's own iCloud
/// container. A build without the iCloud capability (a free Apple developer team) syncs through this instead: iCloud
/// Drive carries the folder between devices, and the sync engine works in it as it would in the container.
///
/// The pick is kept as a bookmark, so the folder can be reached again after a relaunch without asking.
enum SyncFolder {
    /// The folder made inside the one picked, so the copy's own folders don't spill into it.
    static let copyName = "Notes Sync"

    private static let log = Logger(category: "sync")

    /// Keeps the folder picked. Called while the picker's access to it is still open.
    static func remember(_ picked: URL, defaults: UserDefaults = .standard) throws {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        defaults.set(try bookmark(for: picked), forKey: SettingsKey.syncFolderBookmark)
    }

    static func forget(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: SettingsKey.syncFolderBookmark)
    }

    static func isChosen(defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: SettingsKey.syncFolderBookmark) != nil
    }

    /// The folder picked, opened for use until the app quits, and the copy inside it. Nil when none was picked, or it
    /// can no longer be found.
    static func open(defaults: UserDefaults = .standard) -> (picked: URL, copy: CloudFolder)? {
        guard let data = defaults.data(forKey: SettingsKey.syncFolderBookmark) else { return nil }
        var stale = false
        let picked: URL
        do {
            picked = try URL(resolvingBookmarkData: data, options: resolveOptions, relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            log.error("couldn't find the sync folder: \(error.localizedDescription)")
            return nil
        }
        // Held open for as long as the app runs: passes reach into it at any time.
        _ = picked.startAccessingSecurityScopedResource()
        if stale, let fresh = try? bookmark(for: picked) { defaults.set(fresh, forKey: SettingsKey.syncFolderBookmark) }
        return (picked, copy(in: picked))
    }

    /// The copy the folder holds: the folder itself when another device picked it as the copy, else the one made in it.
    static func copy(in picked: URL) -> CloudFolder {
        let marker = picked.appending(path: "copy-id")
        let library = picked.appending(path: "Library", directoryHint: .isDirectory)
        let holdsCopy = [marker, CloudFiles.placeholder(of: marker), library].contains {
            FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
        }
        let url = holdsCopy ? picked : picked.appending(path: copyName, directoryHint: .isDirectory)
        let ubiquitous = (try? picked.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem ?? false
        return CloudFolder(url: url, isUbiquitous: ubiquitous)
    }

    /// "iCloud Drive › Notes": where the folder is, as the Files app or Finder names it.
    static func displayName(of picked: URL) -> String {
        let components = picked.standardizedFileURL.pathComponents
        if let docs = components.firstIndex(of: "com~apple~CloudDocs") {
            return ([String(localized: "iCloud Drive")] + components[(docs + 1)...]).joined(separator: " › ")
        }
        return picked.lastPathComponent
    }

    private static func bookmark(for url: URL) throws -> Data {
        #if targetEnvironment(macCatalyst)
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    private static var resolveOptions: URL.BookmarkResolutionOptions {
        #if targetEnvironment(macCatalyst)
        .withSecurityScope
        #else
        []
        #endif
    }
}
