import Foundation
import simd

/// A 3D plot Wolfram computed, kept as the model the host sent (a JSON file in the notebook's assets) beside the code
/// that made it, with the way the user has turned it. The app draws it, box, ticks and labels in its own ink; it changes
/// only by turning it or by running its code again.
struct WolframModel: Sendable, Hashable {
    /// Asset file name of the model, as `WolframMesh` reads it.
    var file: String
    var code: String
    var view: View = .standard

    /// Where it is seen from, in degrees: round the vertical axis from the x axis, and up from the floor of the box.
    struct View: Sendable, Hashable {
        var azimuth: Double
        var elevation: Double

        init(azimuth: Double, elevation: Double) {
            let turned = azimuth.truncatingRemainder(dividingBy: 360)
            self.azimuth = turned > 180 ? turned - 360 : turned <= -180 ? turned + 360 : turned
            self.elevation = min(max(elevation, -Self.steepest), Self.steepest)
        }

        /// No higher or lower than this: straight down, the vertical axis has no direction on screen.
        static let steepest = 85.0
        /// Wolfram's own first view, from ViewPoint {1.3, -2.4, 2}: in front, to the right and above.
        static let standard = View(azimuth: -61.56, elevation: 36.2)

        /// Turned by a drag of `dx`, `dy` points: across turns it round, down tips it towards the viewer.
        func dragged(dx: Double, dy: Double) -> View {
            View(azimuth: azimuth - dx * 0.4, elevation: elevation + dy * 0.4)
        }

        /// The unit vector from the middle of the box towards the eye, in the plot's own axes (z up).
        var eye: SIMD3<Double> {
            let a = azimuth * .pi / 180, e = elevation * .pi / 180
            return SIMD3(cos(e) * cos(a), cos(e) * sin(a), sin(e))
        }
    }

    init(file: String, code: String, view: View = .standard) {
        self.file = file
        self.code = code
        self.view = view
    }

    /// Stored in the item's JSON beside its place and size.
    func write(into object: inout [String: JSONValue]) {
        object["kind"] = .string("model")
        object["file"] = .string(file)
        object["wolfram"] = .string(code)
        object["view"] = .array([.number(view.azimuth), .number(view.elevation)])
    }

    init?(object: [String: JSONValue]) {
        guard let file = object["file"]?.stringValue, let code = object["wolfram"]?.stringValue else { return nil }
        let angles = object["view"]?.arrayValue?.compactMap(\.doubleValue).filter(\.isFinite) ?? []
        self.init(file: file, code: code, view: angles.count == 2 ? View(azimuth: angles[0], elevation: angles[1]) : .standard)
    }

    /// Width over height it is placed at.
    static let defaultSize = CGSize(width: 340, height: 300)
}

/// A 3D plot as the Wolfram host sends it (`modelOf` in WolframHost/server.wl), read: everything in the plot's own
/// coordinates, z up, with the box's ranges and proportions. Colours are each given for light paper and dark.
struct WolframMesh: Sendable {
    struct Colour: Sendable, Equatable {
        var light: SIMD3<Float>
        var dark: SIMD3<Float>

        func on(dark onDark: Bool) -> SIMD3<Float> { onDark ? dark : light }
    }

    /// Triangles with, when Wolfram gave them, a normal and a colour at each corner.
    struct Surface: Sendable {
        var colour: Colour
        var opacity: Float
        var points: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        /// Red, green and blue bytes for each point, from a ColorFunction; empty when the surface has one colour.
        var colours: [UInt8]
        var triangles: [UInt32]
    }

    struct Lines: Sendable {
        var colour: Colour
        var opacity: Float
        /// Grey or black: drawn in the app's ink, so it shows on dark paper.
        var ink: Bool
        /// The mesh drawn over a surface, rather than a curve of its own.
        var mesh: Bool
        /// Thickness as a share of the plot's width; nil for Wolfram's default.
        var width: Float?
        var runs: [[SIMD3<Float>]]
    }

    struct Dots: Sendable {
        var colour: Colour
        var ink: Bool
        /// Diameter as a share of the plot's width; nil for Wolfram's default.
        var size: Float?
        var points: [SIMD3<Float>]
    }

    struct Solid: Sendable, Equatable {
        enum Kind: String, Sendable { case sphere, cylinder, cone, cuboid, tube, arrow }
        var kind: Kind
        /// A sphere's centre; a cylinder's or cone's two ends (a cone's base first); a cuboid's two opposite corners; a
        /// tube's or arrow's path.
        var points: [SIMD3<Float>]
        /// Nil for Wolfram's default.
        var radius: Float?
    }

    struct Solids: Sendable {
        var colour: Colour
        var opacity: Float
        /// An arrowhead's length as a share of the plot's width; nil for Wolfram's default.
        var head: Float?
        var shapes: [Solid]
    }

    var x: ClosedRange<Double>
    var y: ClosedRange<Double>
    var z: ClosedRange<Double>
    /// The box's sides in proportion, the longest 1.
    var ratios: SIMD3<Float>
    var box: Bool
    var axes: Bool
    /// The axes' names, empty where there is none.
    var labels: [String]
    var surfaces: [Surface] = []
    var lines: [Lines] = []
    var dots: [Dots] = []
    var solids: [Solids] = []

    var ranges: [ClosedRange<Double>] { [x, y, z] }

    /// Read from the host's answer; nil when it is malformed or holds nothing to draw.
    init?(_ value: JSONValue?) {
        guard let value, let x = Self.range(value["x"]), let y = Self.range(value["y"]), let z = Self.range(value["z"]) else { return nil }
        self.x = x
        self.y = y
        self.z = z
        let ratios = value["ratios"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        if ratios.count == 3, ratios.allSatisfy({ $0.isFinite && $0 > 0 }), let longest = ratios.max() {
            self.ratios = SIMD3(ratios.map { Float(max($0 / longest, 0.02)) })
        } else {
            self.ratios = SIMD3(1, 1, 0.4)
        }
        box = value["box"]?.boolValue ?? true
        axes = value["axes"]?.boolValue ?? true
        let names = value["labels"]?.arrayValue?.map { $0.stringValue ?? "" } ?? []
        labels = names.count == 3 ? names : ["", "", ""]

        for entry in value["surfaces"]?.arrayValue ?? [] {
            guard let colour = Self.colour(entry), let points = Self.vectors(entry["points"]),
                  let normals = Self.vectors(entry["normals"]), let triangles = Self.indices(entry["triangles"]),
                  let colours = Self.bytes(entry["colours"]) else { return nil }
            // A triangle naming a point that isn't there, or normals or colours that don't match the points, is a broken model.
            guard triangles.count % 3 == 0, triangles.allSatisfy({ Int($0) < points.count }),
                  normals.isEmpty || normals.count == points.count, colours.isEmpty || colours.count == points.count * 3 else { return nil }
            guard !triangles.isEmpty else { continue }
            surfaces.append(Surface(colour: colour, opacity: Self.opacity(entry), points: points, normals: normals, colours: colours, triangles: triangles))
        }
        for entry in value["lines"]?.arrayValue ?? [] {
            guard let colour = Self.colour(entry), let points = Self.vectors(entry["points"]) else { return nil }
            let counts = entry["counts"]?.arrayValue?.compactMap(\.intValue) ?? []
            guard counts.allSatisfy({ $0 >= 0 }), counts.reduce(0, +) == points.count else { return nil }
            var runs: [[SIMD3<Float>]] = [], start = 0
            for count in counts {
                if count >= 2 { runs.append(Array(points[start..<start + count])) }
                start += count
            }
            guard !runs.isEmpty else { continue }
            lines.append(Lines(colour: colour, opacity: Self.opacity(entry), ink: entry["ink"]?.boolValue ?? false,
                               mesh: entry["mesh"]?.boolValue ?? false, width: Self.share(entry["width"]), runs: runs))
        }
        for entry in value["dots"]?.arrayValue ?? [] {
            guard let colour = Self.colour(entry), let points = Self.vectors(entry["points"]) else { return nil }
            guard !points.isEmpty else { continue }
            dots.append(Dots(colour: colour, ink: entry["ink"]?.boolValue ?? false, size: Self.share(entry["size"]), points: points))
        }
        for entry in value["solids"]?.arrayValue ?? [] {
            guard let colour = Self.colour(entry) else { return nil }
            let shapes = (entry["shapes"]?.arrayValue ?? []).compactMap(Self.solid)
            guard !shapes.isEmpty else { continue }
            solids.append(Solids(colour: colour, opacity: Self.opacity(entry), head: Self.share(entry["head"]), shapes: shapes))
        }
        guard !surfaces.isEmpty || !lines.isEmpty || !dots.isEmpty || !solids.isEmpty else { return nil }
    }

    init?(data: Data) {
        guard let value = try? JSONValue.parse(data) else { return nil }
        self.init(value)
    }

    var triangleCount: Int { surfaces.reduce(0) { $0 + $1.triangles.count / 3 } }

    /// What it shows, in a few words, for VoiceOver and the assistant.
    var spoken: String {
        var parts: [String] = []
        if !surfaces.isEmpty { parts.append(surfaces.count == 1 ? String(localized: "a surface") : String(localized: "\(surfaces.count) surfaces")) }
        let curves = lines.filter { !$0.mesh }.reduce(0) { $0 + $1.runs.count }
        if curves > 0 { parts.append(curves == 1 ? String(localized: "a curve") : String(localized: "\(curves) curves")) }
        let arrows = solids.reduce(0) { $0 + $1.shapes.filter { $0.kind == .arrow }.count }
        if arrows > 0 { parts.append(String(localized: "\(arrows) arrows")) }
        let shapes = solids.reduce(0) { $0 + $1.shapes.filter { $0.kind != .arrow }.count }
        if shapes > 0 { parts.append(shapes == 1 ? String(localized: "a solid") : String(localized: "\(shapes) solids")) }
        let points = dots.reduce(0) { $0 + $1.points.count }
        if points > 0 { parts.append(points == 1 ? String(localized: "a point") : String(localized: "\(points) points")) }
        return parts.formatted(.list(type: .and))
    }

    // MARK: Reading

    private static func range(_ pair: JSONValue?) -> ClosedRange<Double>? {
        guard let ends = pair?.arrayValue?.compactMap(\.doubleValue), ends.count == 2, ends.allSatisfy(\.isFinite), ends[0] < ends[1] else { return nil }
        return ends[0]...ends[1]
    }

    private static func rgb(_ value: JSONValue?) -> SIMD3<Float>? {
        guard let parts = value?.arrayValue?.compactMap(\.doubleValue), parts.count == 3, parts.allSatisfy(\.isFinite) else { return nil }
        return SIMD3(parts.map { Float(min(max($0, 0), 1)) })
    }

    private static func colour(_ entry: JSONValue) -> Colour? {
        guard let light = rgb(entry["colour"]) else { return nil }
        return Colour(light: light, dark: rgb(entry["dark"]) ?? light)
    }

    private static func opacity(_ entry: JSONValue) -> Float {
        let value = entry["opacity"]?.doubleValue ?? 1
        return value.isFinite ? Float(min(max(value, 0.05), 1)) : 1
    }

    /// A share of the plot's width; nil for the host's -1, Wolfram's default.
    private static func share(_ value: JSONValue?) -> Float? {
        guard let value = value?.doubleValue, value.isFinite, value > 0 else { return nil }
        return Float(min(value, 0.2))
    }

    private static func solid(_ value: JSONValue) -> Solid? {
        guard let kind = value["kind"]?.stringValue.flatMap(Solid.Kind.init(rawValue:)) else { return nil }
        let numbers = value["points"]?.arrayValue?.compactMap(\.doubleValue) ?? []
        guard numbers.count % 3 == 0, numbers.allSatisfy(\.isFinite) else { return nil }
        let points = stride(from: 0, to: numbers.count, by: 3).map { SIMD3(Float(numbers[$0]), Float(numbers[$0 + 1]), Float(numbers[$0 + 2])) }
        let needed = kind == .sphere ? 1 : 2
        guard points.count >= needed else { return nil }
        let radius = value["radius"]?.doubleValue.flatMap { $0.isFinite && $0 > 0 ? Float($0) : nil }
        return Solid(kind: kind, points: points, radius: radius)
    }

    /// Base64 little-endian bytes as the host sends them; an empty string is none, and a missing or broken one nil.
    private static func data(_ value: JSONValue?) -> Data? {
        guard let text = value?.stringValue else { return value == nil ? Data() : nil }
        return text.isEmpty ? Data() : Data(base64Encoded: text)
    }

    static func floats(_ value: JSONValue?) -> [Float]? {
        guard let data = data(value), data.count % 4 == 0 else { return nil }
        return data.withUnsafeBytes { raw in
            (0..<data.count / 4).map { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
    }

    static func vectors(_ value: JSONValue?) -> [SIMD3<Float>]? {
        guard let flat = floats(value), flat.count % 3 == 0, flat.allSatisfy(\.isFinite) else { return nil }
        return stride(from: 0, to: flat.count, by: 3).map { SIMD3(flat[$0], flat[$0 + 1], flat[$0 + 2]) }
    }

    static func indices(_ value: JSONValue?) -> [UInt32]? {
        guard let data = data(value), data.count % 4 == 0 else { return nil }
        return data.withUnsafeBytes { raw in
            (0..<data.count / 4).map { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
    }

    static func bytes(_ value: JSONValue?) -> [UInt8]? {
        data(value).map { Array($0) }
    }
}
