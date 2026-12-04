import Foundation

/// A graph of one or more functions of x, placed on a page like a text box. It keeps the functions as typed, so it can
/// be edited and redrawn at any size.
struct FunctionGraph: Sendable, Hashable {
    struct Curve: Sendable, Hashable, Identifiable {
        var id = UUID()
        /// As typed or read: `x^2 - 4`, `g(x) = x - 2`.
        var expression: String
        var tint: TextBox.Tint

        static func == (a: Curve, b: Curve) -> Bool { a.expression == b.expression && a.tint == b.tint }
        func hash(into hasher: inout Hasher) {
            hasher.combine(expression)
            hasher.combine(tint)
        }
    }

    /// The colours curves take in turn.
    static let tints: [TextBox.Tint] = [.cobalt, .tomato, .moss, .plum, .ink]
    static let defaultSize = CGSize(width: 320, height: 240)

    var curves: [Curve]
    var xMin: Double = -5
    var xMax: Double = 5
    /// Nil fits the y range to the curves.
    var yMin: Double?
    var yMax: Double?
    var showsGrid = true

    init(expressions: [String], xMin: Double = -5, xMax: Double = 5) {
        curves = expressions.enumerated().map { Curve(expression: $1, tint: Self.tints[$0 % Self.tints.count]) }
        self.xMin = xMin
        self.xMax = xMax
    }

    /// The next colour for a new curve: the first in turn that no curve has yet.
    var nextTint: TextBox.Tint {
        Self.tints.first { tint in !curves.contains { $0.tint == tint } } ?? Self.tints[curves.count % Self.tints.count]
    }

    /// Ranges that are the right way round and not empty.
    var xRange: ClosedRange<Double> {
        let low = xMin.isFinite ? xMin : -5, high = xMax.isFinite ? xMax : 5
        return low < high ? low...high : low > high ? high...low : (low - 1)...(low + 1)
    }

    var fixedYRange: ClosedRange<Double>? {
        guard let yMin, let yMax, yMin.isFinite, yMax.isFinite, yMin != yMax else { return nil }
        return min(yMin, yMax)...max(yMin, yMax)
    }

    /// The parsed curves that can be drawn, with their colours.
    var plottable: [(curve: Curve, function: MathExpression)] {
        curves.compactMap { curve in (try? MathExpression(curve.expression)).map { (curve, $0) } }
    }

    /// The y range: as set, or about what the curves cover over the x range, ignoring where they shoot off.
    var yRange: ClosedRange<Double> {
        if let fixed = fixedYRange { return fixed }
        let x = xRange, functions = plottable.map(\.function)
        var values: [Double] = []
        for function in functions {
            for step in 0...200 {
                let value = function(x.lowerBound + (x.upperBound - x.lowerBound) * Double(step) / 200)
                if value.isFinite { values.append(value) }
            }
        }
        guard !values.isEmpty else { return x }
        values.sort()
        // Leave out the farthest 4% each way, where 1/x and tan x run off.
        let cut = values.count >= 50 ? values.count / 25 : 0
        var low = values[cut], high = values[values.count - 1 - cut]
        if high - low < 1e-9 { low -= 1; high += 1 }
        // Keep the x axis in sight when the curves come near it.
        let span = high - low
        if low > 0, low < span * 0.6 { low = 0 }
        if high < 0, -high < span * 0.6 { high = 0 }
        let pad = (high - low) * 0.08
        return (low - pad)...(high + pad)
    }

    /// Tick spacing of 1, 2 or 5 times a power of ten, giving about `target` ticks over the span.
    static func tickStep(span: Double, target: Double = 6) -> Double {
        guard span > 0, span.isFinite else { return 1 }
        let raw = span / target, power = pow(10, (log10(raw)).rounded(.down)), unit = raw / power
        let nice: Double = unit < 1.5 ? 1 : unit < 3.5 ? 2 : unit < 7.5 ? 5 : 10
        return nice * power
    }

    static func ticks(in range: ClosedRange<Double>, step: Double) -> [Double] {
        guard step > 0 else { return [] }
        var ticks: [Double] = []
        var value = (range.lowerBound / step).rounded(.up) * step
        while value <= range.upperBound + step * 1e-6, ticks.count < 100 {
            ticks.append(abs(value) < step * 1e-6 ? 0 : value)
            value += step
        }
        return ticks
    }

    /// A tick's label, with no more decimals than the step needs.
    static func label(_ value: Double, step: Double) -> String {
        let decimals = max(0, Int(-log10(step).rounded(.down)))
        if abs(value) >= 1e5 || (abs(value) > 0 && abs(value) < 1e-4) { return String(format: "%.1e", value) }
        return String(format: "%.\(min(decimals, 6))f", value).replacingOccurrences(of: "-", with: "−")
    }

    // MARK: Storing

    /// Stored in the item's JSON beside its place and size.
    func write(into object: inout [String: JSONValue]) {
        object["kind"] = .string("graph")
        object["fns"] = .array(curves.map { .object(["f": .string($0.expression), "c": .string($0.tint.rawValue)]) })
        object["x0"] = .number(xMin)
        object["x1"] = .number(xMax)
        object["y0"] = yMin.map(JSONValue.number)
        object["y1"] = yMax.map(JSONValue.number)
        object["grid"] = showsGrid ? nil : .bool(false)
    }

    init?(object: [String: JSONValue]) {
        guard let list = object["fns"]?.arrayValue else { return nil }
        curves = list.compactMap { entry in
            guard let expression = entry["f"]?.stringValue else { return nil }
            return Curve(expression: expression, tint: entry["c"]?.stringValue.flatMap(TextBox.Tint.init(rawValue:)) ?? .cobalt)
        }
        xMin = object["x0"]?.doubleValue.flatMap { $0.isFinite ? $0 : nil } ?? -5
        xMax = object["x1"]?.doubleValue.flatMap { $0.isFinite ? $0 : nil } ?? 5
        yMin = object["y0"]?.doubleValue.flatMap { $0.isFinite ? $0 : nil }
        yMax = object["y1"]?.doubleValue.flatMap { $0.isFinite ? $0 : nil }
        showsGrid = object["grid"]?.boolValue ?? true
    }

    /// What VoiceOver reads for the graph.
    var spoken: String {
        let names = curves.map(\.expression).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let list = names.isEmpty ? String(localized: "no functions") : names.formatted(.list(type: .and))
        return String(localized: "Graph of \(list), x from \(Self.label(xRange.lowerBound, step: 0.1)) to \(Self.label(xRange.upperBound, step: 0.1))")
    }
}
