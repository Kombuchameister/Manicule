import UIKit

/// Draws a function graph in its item's rectangle, y-down: a rounded card, the grid with its numbers, the axes, the
/// curves, and a key naming each curve. Thread-safe.
enum GraphArt {
    static func draw(_ graph: FunctionGraph, in ctx: CGContext, rect: CGRect, onDark: Bool) {
        guard rect.width > 8, rect.height > 8 else { return }
        // Sizes follow the item's width, so the graph looks the same scaled up or down.
        let unit = max(min(rect.width, rect.height * 4 / 3) / 320, 0.25)
        let card = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5 * unit, dy: 0.5 * unit), cornerRadius: 12 * unit).cgPath
        let paper = onDark ? UIColor(white: 0.08, alpha: 0.92) : UIColor(white: 1, alpha: 0.92)
        let ink = onDark ? UIColor(white: 0.92, alpha: 1) : UIColor(white: 0.12, alpha: 1)
        let faint = ink.withAlphaComponent(0.14), axis = ink.withAlphaComponent(0.55), quiet = ink.withAlphaComponent(0.6)

        ctx.saveGState()
        ctx.addPath(card)
        ctx.setFillColor(paper.cgColor)
        ctx.fillPath()
        ctx.addPath(card)
        ctx.setStrokeColor(ink.withAlphaComponent(0.3).cgColor)
        ctx.setLineWidth(1 * unit)
        ctx.strokePath()

        let labelSize = 9.5 * unit
        let plot = CGRect(x: rect.minX + 14 * unit, y: rect.minY + 12 * unit, width: rect.width - 40 * unit, height: rect.height - 36 * unit)
        guard plot.width > 4, plot.height > 4 else { return ctx.restoreGState() }
        let xs = graph.xRange, ys = graph.yRange
        func px(_ x: Double) -> CGFloat { plot.minX + CGFloat((x - xs.lowerBound) / (xs.upperBound - xs.lowerBound)) * plot.width }
        func py(_ y: Double) -> CGFloat { plot.maxY - CGFloat((y - ys.lowerBound) / (ys.upperBound - ys.lowerBound)) * plot.height }

        let xStep = FunctionGraph.tickStep(span: xs.upperBound - xs.lowerBound, target: max(Double(plot.width / (48 * unit)), 2))
        let yStep = FunctionGraph.tickStep(span: ys.upperBound - ys.lowerBound, target: max(Double(plot.height / (36 * unit)), 2))
        let xTicks = FunctionGraph.ticks(in: xs, step: xStep), yTicks = FunctionGraph.ticks(in: ys, step: yStep)

        if graph.showsGrid {
            ctx.setStrokeColor(faint.cgColor)
            ctx.setLineWidth(0.75 * unit)
            for x in xTicks {
                ctx.move(to: CGPoint(x: px(x), y: plot.minY))
                ctx.addLine(to: CGPoint(x: px(x), y: plot.maxY))
            }
            for y in yTicks {
                ctx.move(to: CGPoint(x: plot.minX, y: py(y)))
                ctx.addLine(to: CGPoint(x: plot.maxX, y: py(y)))
            }
            ctx.strokePath()
        }
        ctx.setStrokeColor(axis.cgColor)
        ctx.setLineWidth(1 * unit)
        if ys.contains(0) {
            ctx.move(to: CGPoint(x: plot.minX, y: py(0)))
            ctx.addLine(to: CGPoint(x: plot.maxX, y: py(0)))
        }
        if xs.contains(0) {
            ctx.move(to: CGPoint(x: px(0), y: plot.minY))
            ctx.addLine(to: CGPoint(x: px(0), y: plot.maxY))
        }
        ctx.strokePath()

        UIGraphicsPushContext(ctx)
        let font = UIFont.monospacedDigitSystemFont(ofSize: labelSize, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: quiet]
        for x in xTicks {
            let text = NSAttributedString(string: FunctionGraph.label(x, step: xStep), attributes: attributes)
            let size = text.size()
            let left = min(max(px(x) - size.width / 2, rect.minX + 2 * unit), rect.maxX - size.width - 2 * unit)
            text.draw(at: CGPoint(x: left, y: plot.maxY + 4 * unit))
        }
        for y in yTicks {
            let text = NSAttributedString(string: FunctionGraph.label(y, step: yStep), attributes: attributes)
            let size = text.size()
            text.draw(at: CGPoint(x: plot.maxX + 4 * unit, y: min(max(py(y) - size.height / 2, rect.minY + 2 * unit), rect.maxY - size.height)))
        }
        UIGraphicsPopContext()

        ctx.saveGState()
        ctx.clip(to: plot)
        ctx.setLineWidth(2 * unit)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        let curves = graph.plottable
        for (curve, function) in curves {
            ctx.addPath(path(of: function, xs: xs, ys: ys, plot: plot, samples: Int(min(max(plot.width / unit * 2, 200), 1200))))
            ctx.setStrokeColor(curve.tint.color(onDark: onDark).cgColor)
            ctx.strokePath()
        }
        for (curve, samples) in graph.sampled {
            let color = curve.tint.color(onDark: onDark).cgColor
            ctx.addPath(path(of: samples, xs: xs, ys: ys, plot: plot))
            ctx.setStrokeColor(color)
            ctx.strokePath()
            let radius = 2.5 * unit
            ctx.setFillColor(color)
            for index in stride(from: 0, to: samples.dots.count - 1, by: 2) {
                let point = place(samples.dots[index], samples.dots[index + 1], xs: xs, ys: ys, plot: plot)
                ctx.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            }
        }
        ctx.restoreGState()

        // The key, top left, only when there is more than one curve or the curve is named. A function typed as a right
        // side alone reads y = …; a Wolfram curve's name is shown as given.
        let named = curves.map(\.curve).filter { !$0.expression.isEmpty } + graph.sampled.map(\.curve).filter { !$0.expression.isEmpty }
        if !named.isEmpty {
            UIGraphicsPushContext(ctx)
            let keyFont = UIFont.systemFont(ofSize: 10.5 * unit, weight: .medium)
            var y = plot.minY + 4 * unit
            for curve in named.prefix(6) {
                let label = curve.samples != nil || curve.expression.contains("=") ? curve.expression : "y = \(curve.expression)"
                let text = NSAttributedString(string: label, attributes: [.font: keyFont, .foregroundColor: curve.tint.color(onDark: onDark)])
                let size = text.boundingRect(with: CGSize(width: plot.width - 12 * unit, height: 40 * unit), options: [.usesLineFragmentOrigin], context: nil).size
                let back = CGRect(x: plot.minX + 4 * unit, y: y - 1 * unit, width: min(size.width, plot.width - 12 * unit) + 6 * unit, height: size.height + 2 * unit)
                ctx.setFillColor(paper.withAlphaComponent(0.8).cgColor)
                ctx.fill(back)
                text.draw(with: CGRect(x: back.minX + 3 * unit, y: y, width: plot.width - 12 * unit, height: size.height),
                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
                y += size.height + 3 * unit
            }
            UIGraphicsPopContext()
        }
        ctx.restoreGState()
    }

    /// A point of the graph in the plot's rectangle. A point far beyond the view is drawn as just beyond it, so a line to
    /// it still runs off the edge without asking Core Graphics to draw out to a huge coordinate.
    static func place(_ x: Double, _ y: Double, xs: ClosedRange<Double>, ys: ClosedRange<Double>, plot: CGRect) -> CGPoint {
        let width = xs.upperBound - xs.lowerBound, height = ys.upperBound - ys.lowerBound
        let shownX = min(max(x, xs.lowerBound - width * 2), xs.upperBound + width * 2)
        let shownY = min(max(y, ys.lowerBound - height * 2), ys.upperBound + height * 2)
        return CGPoint(x: plot.minX + CGFloat((shownX - xs.lowerBound) / width) * plot.width,
                       y: plot.maxY - CGFloat((shownY - ys.lowerBound) / height) * plot.height)
    }

    /// Wolfram's lines as a path in the plot, broken where it broke them.
    static func path(of samples: FunctionGraph.Samples, xs: ClosedRange<Double>, ys: ClosedRange<Double>, plot: CGRect) -> CGPath {
        let path = CGMutablePath()
        for segment in samples.segments where segment.count >= 4 {
            path.move(to: place(segment[0], segment[1], xs: xs, ys: ys, plot: plot))
            for index in stride(from: 2, to: segment.count - 1, by: 2) {
                path.addLine(to: place(segment[index], segment[index + 1], xs: xs, ys: ys, plot: plot))
            }
        }
        return path
    }

    /// The curve as a path in the plot, broken where the function is undefined or leaps (as tan x does at its poles).
    static func path(of function: MathExpression, xs: ClosedRange<Double>, ys: ClosedRange<Double>, plot: CGRect, samples: Int) -> CGPath {
        let path = CGMutablePath()
        let span = ys.upperBound - ys.lowerBound
        var last: (x: Double, y: Double)?
        for step in 0...samples {
            let x = xs.lowerBound + (xs.upperBound - xs.lowerBound) * Double(step) / Double(samples)
            let y = function(x)
            guard y.isFinite else { last = nil; continue }
            // Far beyond the view, drawn as just beyond it, so the line still runs off the edge.
            let shown = min(max(y, ys.lowerBound - span * 2), ys.upperBound + span * 2)
            let point = CGPoint(x: plot.minX + CGFloat((x - xs.lowerBound) / (xs.upperBound - xs.lowerBound)) * plot.width,
                                y: plot.maxY - CGFloat((shown - ys.lowerBound) / span) * plot.height)
            let leaps = last.map { previous in
                let crosses = (previous.y > ys.upperBound && y < ys.lowerBound) || (previous.y < ys.lowerBound && y > ys.upperBound)
                return crosses || abs(y - previous.y) > span * 3
            } ?? true
            if leaps { path.move(to: point) } else { path.addLine(to: point) }
            last = (x, y)
        }
        return path
    }
}
