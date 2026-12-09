import CoreGraphics
import Foundation

/// A graph of one or more functions of x, placed on a page like a text box. It keeps the functions as typed, so it can
/// be edited and redrawn at any size.
struct FunctionGraph: Sendable, Hashable {
    struct Curve: Sendable, Hashable, Identifiable {
        var id = UUID()
        /// As typed or read: `x^2 - 4`, `g(x) = x - 2`. For a curve Wolfram computed, its name in the key, as given.
        var expression: String
        var tint: TextBox.Tint
        /// Points Wolfram computed, drawn instead of `expression`, which is then only a name.
        var samples: Samples?

        static func == (a: Curve, b: Curve) -> Bool { a.expression == b.expression && a.tint == b.tint && a.samples == b.samples }
        func hash(into hasher: inout Hasher) {
            hasher.combine(expression)
            hasher.combine(tint)
            hasher.combine(samples?.segments.count)
            hasher.combine(samples?.dots.count)
        }
    }

    /// A curve as points in graph coordinates, x and y in turn: lines through them, broken where Wolfram broke them (at
    /// a pole, or between the pieces of an implicit curve), and dots.
    struct Samples: Sendable, Hashable {
        var segments: [[Double]]
        var dots: [Double] = []

        var isEmpty: Bool { segments.isEmpty && dots.isEmpty }

        /// Every point, lines' and dots' alike.
        var points: [(x: Double, y: Double)] {
            (segments + [dots]).flatMap { flat in stride(from: 0, to: flat.count - 1, by: 2).map { (flat[$0], flat[$0 + 1]) } }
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
    /// The Wolfram Language that computed the curves that have samples, to show, change and run again.
    var wolframCode: String?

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

    /// A graph of what Wolfram plotted, over the ranges it chose, with each curve named by `labels` in turn.
    init(wolfram plot: WolframHost.Plot, labels: [String], code: String) {
        curves = plot.curves.enumerated().map { index, curve in
            let flat = { (points: [CGPoint]) in points.flatMap { [Double($0.x), Double($0.y)] } }
            return Curve(expression: index < labels.count ? labels[index] : "", tint: Self.tints[index % Self.tints.count],
                         samples: Samples(segments: curve.segments.map(flat), dots: flat(curve.dots)))
        }
        xMin = plot.x.lowerBound
        xMax = plot.x.upperBound
        yMin = plot.y.lowerBound
        yMax = plot.y.upperBound
        wolframCode = code
    }

    /// This graph with its Wolfram curves replaced by a new run's: they keep their colours in order and, unless `labels`
    /// names them anew, their names. Functions the user typed in beside them are theirs, and stay; so does the grid.
    func replotted(_ plot: WolframHost.Plot, labels: [String]?, code: String) -> FunctionGraph {
        let computed = curves.filter { $0.samples != nil }
        let names = labels.flatMap { $0.isEmpty ? nil : $0 } ?? computed.map(\.expression)
        var graph = FunctionGraph(wolfram: plot, labels: names, code: code)
        graph.showsGrid = showsGrid
        for curve in graph.curves.indices where curve < computed.count { graph.curves[curve].tint = computed[curve].tint }
        // A typed function takes a colour no Wolfram curve has, where one is free.
        for typed in curves where typed.samples == nil {
            var kept = typed
            if graph.curves.contains(where: { $0.tint == kept.tint }) { kept.tint = graph.nextTint }
            graph.curves.append(kept)
        }
        return graph
    }

    /// How large a Wolfram plot is placed: the default width, and its height over width as Wolfram drew it, within reason.
    static func size(aspect: Double) -> CGSize {
        let width = defaultSize.width
        return CGSize(width: width, height: (width * min(max(aspect.isFinite ? aspect : 0.75, 0.5), 1.4)).rounded())
    }

    /// The parsed curves that can be drawn, with their colours. Curves Wolfram computed are drawn from their samples.
    var plottable: [(curve: Curve, function: MathExpression)] {
        curves.compactMap { curve in curve.samples != nil ? nil : (try? MathExpression(curve.expression)).map { (curve, $0) } }
    }

    /// The curves drawn from Wolfram's points.
    var sampled: [(curve: Curve, samples: Samples)] {
        curves.compactMap { curve in curve.samples.flatMap { $0.isEmpty ? nil : (curve, $0) } }
    }

    /// Whether there is anything to draw.
    var isDrawable: Bool { !plottable.isEmpty || !sampled.isEmpty }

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
        for (_, samples) in sampled {
            values += samples.points.filter { x.contains($0.x) && $0.y.isFinite }.map(\.y)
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
        object["fns"] = .array(curves.map { curve in
            var entry: [String: JSONValue] = ["f": .string(curve.expression), "c": .string(curve.tint.rawValue)]
            if let samples = curve.samples {
                entry["s"] = .array(samples.segments.map { .array($0.map(JSONValue.number)) })
                if !samples.dots.isEmpty { entry["d"] = .array(samples.dots.map(JSONValue.number)) }
            }
            return .object(entry)
        })
        object["wolfram"] = wolframCode.map(JSONValue.string)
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
            let numbers = { (value: JSONValue?) in value?.arrayValue?.compactMap(\.doubleValue) ?? [] }
            let segments = entry["s"]?.arrayValue?.map(numbers)
            return Curve(expression: expression, tint: entry["c"]?.stringValue.flatMap(TextBox.Tint.init(rawValue:)) ?? .cobalt,
                         samples: segments.map { Samples(segments: $0, dots: numbers(entry["d"])) })
        }
        wolframCode = object["wolfram"]?.stringValue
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
