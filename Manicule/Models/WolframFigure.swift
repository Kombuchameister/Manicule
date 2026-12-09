import Foundation

/// A plot the Wolfram Engine drew itself, because the app can't redraw it from curves: shaded or filled areas, colour
/// maps, arrows. Kept as two PDFs in the notebook's assets, one drawn for light paper and one for dark, beside the
/// code that drew them. It changes only by running its code again.
struct WolframFigure: Sendable, Hashable {
    /// Asset file names.
    var light: String
    var dark: String
    var code: String

    /// The file to draw on paper of this kind.
    func file(onDark: Bool) -> String { onDark ? dark : light }

    /// Stored in the item's JSON beside its place and size.
    func write(into object: inout [String: JSONValue]) {
        object["kind"] = .string("figure")
        object["light"] = .string(light)
        object["dark"] = .string(dark)
        object["wolfram"] = .string(code)
    }

    init(light: String, dark: String, code: String) {
        self.light = light
        self.dark = dark
        self.code = code
    }

    init?(object: [String: JSONValue]) {
        guard let light = object["light"]?.stringValue, let dark = object["dark"]?.stringValue,
              let code = object["wolfram"]?.stringValue else { return nil }
        self.init(light: light, dark: dark, code: code)
    }
}
