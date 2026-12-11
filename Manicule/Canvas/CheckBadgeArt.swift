import UIKit

/// Draws the compact status pill for a `DerivationCheck` anchored beside handwritten maths. Thread-safe.
enum CheckBadgeArt {
    static let baseHeight: CGFloat = 15

    private static func accent(for verdict: DerivationCheck.Verdict, onDark: Bool) -> UIColor {
        switch verdict {
        case .verified: TextBox.Tint.moss.color(onDark: onDark)
        case .numericallyConsistent: TextBox.Tint.cobalt.color(onDark: onDark)
        case .warning: ArtPalette.mustard
        case .inconsistent: TextBox.Tint.tomato.color(onDark: onDark)
        case .inconclusive: onDark ? UIColor(white: 0.68, alpha: 1) : UIColor(white: 0.45, alpha: 1)
        }
    }

    static func size(for check: DerivationCheck) -> CGSize {
        let font = UIFont.systemFont(ofSize: 7.5, weight: .semibold)
        let titleWidth = (check.badgeTitle as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        return CGSize(width: min(max(15 + titleWidth + 9, 44), 100), height: baseHeight)
    }

    /// Draws the badge inside `rect` in a y-down graphics context.
    static func draw(_ check: DerivationCheck, stale: Bool, in ctx: CGContext, rect: CGRect, onDark: Bool) {
        let unit = rect.height / baseHeight
        let pillRect = rect.insetBy(dx: 0.6 * unit, dy: 0.6 * unit)
        let radius = pillRect.height / 2
        let path = CGPath(roundedRect: pillRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        defer { ctx.restoreGState() }

        let fill = onDark ? UIColor(white: 0.16, alpha: 0.94) : ArtPalette.cream
        let textColor = onDark ? UIColor.white : ArtPalette.ink
        let tone = accent(for: check.overall, onDark: onDark)

        ctx.addPath(path)
        ctx.setFillColor(fill.cgColor)
        ctx.fillPath()

        ctx.saveGState()
        ctx.addPath(path)
        if stale {
            ctx.setStrokeColor(ArtPalette.mustard.cgColor)
            ctx.setLineWidth(1.0 * unit)
            ctx.setLineDash(phase: 0, lengths: [3 * unit, 2 * unit])
        } else {
            ctx.setStrokeColor(tone.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(0.85 * unit)
        }
        ctx.strokePath()
        ctx.restoreGState()

        // Leading status dot + glyph
        let dotDiameter = 8.5 * unit
        let dotRect = CGRect(x: pillRect.minX + 3.2 * unit, y: pillRect.midY - dotDiameter / 2,
                             width: dotDiameter, height: dotDiameter)
        ctx.setFillColor(tone.cgColor)
        ctx.fillEllipse(in: dotRect)

        let glyphColor = (check.overall == .warning ? ArtPalette.ink : UIColor.white).cgColor
        ctx.setStrokeColor(glyphColor)
        ctx.setLineWidth(1.1 * unit)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        func pt(_ nx: CGFloat, _ ny: CGFloat) -> CGPoint {
            CGPoint(x: dotRect.minX + nx * dotDiameter, y: dotRect.minY + ny * dotDiameter)
        }
        switch check.overall {
        case .verified:
            ctx.addLines(between: [pt(0.27, 0.52), pt(0.44, 0.69), pt(0.74, 0.34)])
            ctx.strokePath()
        case .numericallyConsistent:
            ctx.addLines(between: [pt(0.28, 0.42), pt(0.72, 0.42)])
            ctx.addLines(between: [pt(0.28, 0.60), pt(0.72, 0.60)])
            ctx.strokePath()
        case .inconsistent:
            ctx.addLines(between: [pt(0.32, 0.32), pt(0.68, 0.68)])
            ctx.addLines(between: [pt(0.68, 0.32), pt(0.32, 0.68)])
            ctx.strokePath()
        case .warning, .inconclusive:
            ctx.addLines(between: [pt(0.50, 0.28), pt(0.50, 0.56)])
            ctx.strokePath()
            ctx.setFillColor(glyphColor)
            ctx.fillEllipse(in: CGRect(x: dotRect.minX + 0.43 * dotDiameter, y: dotRect.minY + 0.66 * dotDiameter,
                                       width: 0.14 * dotDiameter, height: 0.14 * dotDiameter))
        }

        // Title + optional stale indicator dot
        let trailingReserve = stale ? 9 * unit : 5 * unit
        let textX = dotRect.maxX + 3 * unit
        let room = max(pillRect.maxX - textX - trailingReserve, 8)
        let title = check.badgeTitle
        let font = UIFont.systemFont(ofSize: 7.5 * unit, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let attributed = NSAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: stale ? textColor.withAlphaComponent(0.78) : textColor,
            .paragraphStyle: paragraph,
        ])
        let textHeight = attributed.size().height
        UIGraphicsPushContext(ctx)
        attributed.draw(with: CGRect(x: textX, y: pillRect.midY - textHeight / 2, width: room, height: textHeight),
                        options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
        UIGraphicsPopContext()

        if stale {
            let staleSize = 3.5 * unit
            let staleDot = CGRect(x: pillRect.maxX - 6.5 * unit, y: pillRect.midY - staleSize / 2,
                                  width: staleSize, height: staleSize)
            ctx.setFillColor(ArtPalette.mustard.cgColor)
            ctx.fillEllipse(in: staleDot)
        }
    }
}
