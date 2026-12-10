import UIKit
import PencilKit
import os

/// Page thumbnails, rendered off the main thread and cached in the package's `thumbs/` folder by ink and appearance, and by
/// whether highlights are even.
enum PageThumbnailer {
    static let pixelWidth: CGFloat = 360
    private static let memory = LRUCache<SharedUIImage>(capacity: 120)
    private static let signposter = OSSignposter(category: "thumbnails")

    struct SharedUIImage: @unchecked Sendable { let image: UIImage }

    /// Light paper shown dark has a thumbnail of its own, beside the one in the paper's colour, and even highlights another.
    static func key(for page: NotebookPage, night: Bool, even: Bool = EvenHighlights.isOn) -> String {
        (page.turnsDark(night) ? page.thumbnailKey + nightSuffix : page.thumbnailKey) + (even ? evenSuffix : "")
    }

    /// The names a page's thumbnails can have now, which the package's clean-up keeps.
    static func keys(for page: NotebookPage, even: Bool = EvenHighlights.isOn) -> [String] {
        [page.thumbnailKey, page.thumbnailKey + nightSuffix].map { $0 + (even ? evenSuffix : "") }
    }

    static let nightSuffix = "-night"
    static let evenSuffix = "-even"

    /// Thumbnail of the saved page (its manifest ink hash). For unsaved ink, use `render(page:ink:assets:)`.
    /// Given the notebook's `pages`, it shows what reaches onto the page from the pages beside it, ink included.
    /// Without them it reads the notebook's saved pages itself, so a page shown on its own anywhere, on a card, a cover or
    /// in a sheet, still shows what runs onto it.
    static func thumbnail(package: NotebookPackage, page: NotebookPage, in pages: [NotebookPage]? = nil, night: Bool = false,
                          even: Bool = EvenHighlights.isOn) async -> UIImage? {
        var pages = pages
        if pages == nil { pages = await savedPages(of: package) }
        let page = pages.map { PageReach.shown(page, in: $0) } ?? page
        let name = key(for: page, night: night, even: even)
        let file = package.thumbURL(page.id, key: name)
        let key = file.path(percentEncoded: false)
        if let hit = memory.value(key, create: { nil }) { return hit.image }
        let assets = package.assetsDirectory
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            if let data = try? Data(contentsOf: file), let image = UIImage(data: data) { return image.preparingForDisplay() ?? image }
            var ink = await savedInk(page.id, in: package)
            if page.reachingInk != nil, let pages {
                var read: [UUID: PKDrawing] = [:]
                if let index = pages.firstIndex(where: { $0.id == page.id }) {
                    for other in PageReach.inkNeighbours(of: index, in: pages, frames: PageReach.frames(pages), marked: true) {
                        read[pages[other].id] = await savedInk(pages[other].id, in: package)
                    }
                }
                ink = PageReach.shownInk(ink, of: page, in: pages) { read[$0.id] }
            }
            let image = render(page: page, ink: ink, assets: assets, night: night, even: even)
            if let png = image.pngData() { try? await package.writeThumbnail(png, pageID: page.id, key: name) }
            return image
        }.value
        if let image { _ = memory.value(key) { SharedUIImage(image: image) } }
        return image
    }

    private struct SavedPages: Sendable { let pages: [NotebookPage] }
    private static let manifests = LRUCache<SavedPages>(capacity: 16)

    /// The notebook's pages as last saved, read again only once its manifest has changed on disk.
    private static func savedPages(of package: NotebookPackage) async -> [NotebookPage]? {
        let file = package.manifestURL
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false)))?[.modificationDate] as? Date else { return nil }
        let key = file.path(percentEncoded: false) + "|\(date.timeIntervalSinceReferenceDate)"
        if let known = manifests.value(key, create: { nil }) { return known.pages }
        guard let pages = try? await package.readManifest().manifest.pages else { return nil }
        return manifests.value(key) { SavedPages(pages: pages) }?.pages
    }

    private static func savedInk(_ pageID: UUID, in package: NotebookPackage) async -> PKDrawing {
        switch await package.readInk(pageID) {
        case .ink(let drawing, _): drawing
        case .empty, .quarantined, .cancelled: PKDrawing()
        }
    }

    static func render(page: NotebookPage, ink: PKDrawing, assets: URL, night: Bool = false, even: Bool = EvenHighlights.isOn) -> UIImage {
        let interval = signposter.beginInterval("Thumbnail")
        defer { signposter.endInterval("Thumbnail", interval) }
        return PageRenderer.image(of: page, ink: ink, assets: assets, width: pixelWidth, scale: 1, night: night, evenHighlights: even)
    }

    /// Makes sure the first page's thumbnail exists on disk, for first-page covers.
    static func ensureFirstPage(root: StorageRoot, notebookID: UUID, even: Bool = EvenHighlights.isOn) async {
        let package = NotebookPackage(root: root, id: notebookID)
        guard let pages = try? await package.readManifest().manifest.pages, let page = pages.first else { return }
        let file = package.thumbURL(page.id, key: key(for: PageReach.shown(page, in: pages), night: false, even: even))
        if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { return }
        _ = await thumbnail(package: package, page: page, even: even)
    }
}
