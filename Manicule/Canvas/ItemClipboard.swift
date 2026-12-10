import UIKit
import UniformTypeIdentifiers

/// A thing on the page (a text box, a Wolfram result, a graph, tape) copied to be pasted on any page of any notebook.
/// It goes on the clipboard as the app's own item, with its words as plain text for other apps. A picture or a sticker
/// keeps its file in its notebook, so it is duplicated there instead.
@MainActor
enum ItemClipboard {
    static let type = "com.freyphilipp.manicule.page-item"
    static var pasteboard: UIPasteboard { InkClipboard.pasteboard }

    /// A picture or a Wolfram figure names files in its own notebook's assets, which a copy can't take with it.
    static func canCopy(_ item: PageItem) -> Bool { item.assetFile == nil && item.figure == nil && item.model == nil && item.content != .unknown }

    @discardableResult
    static func copy(_ item: PageItem) -> Bool {
        guard canCopy(item), let data = try? JSONEncoder().encode(item.json) else { return false }
        var entry: [String: Any] = [type: data]
        if let text = item.text?.string, !text.isEmpty { entry[UTType.utf8PlainText.identifier] = text }
        pasteboard.setItems([entry])
        return true
    }

    static var hasItem: Bool { pasteboard.contains(pasteboardTypes: [type]) }

    /// The copied item, as a new one: its own id, and none of what tied it to the page it came from.
    static func item() -> PageItem? {
        guard let data = pasteboard.data(forPasteboardType: type), let json = try? JSONValue.parse(data),
              var item = PageItem(json: json) else { return nil }
        item.id = UUID()
        item.raw["agenda"] = nil
        return item
    }
}
