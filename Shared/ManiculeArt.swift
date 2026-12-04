import Foundation
import CoreGraphics

struct ManiculeRGBA: Sendable, Hashable {
    var r, g, b, a: CGFloat

    init(hex: UInt32, alpha: CGFloat = 1) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
        a = alpha
    }

    init(white: CGFloat, alpha: CGFloat = 1) {
        r = white; g = white; b = white; a = alpha
    }

    var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }

    func with(alpha: CGFloat) -> ManiculeRGBA { var copy = self; copy.a = alpha; return copy }

    /// The colour as the grey of its luminance, for the tinted icon.
    var grey: ManiculeRGBA { ManiculeRGBA(white: 0.2126 * r + 0.7152 * g + 0.0722 * b, alpha: a) }
}

/// The icon's colourways. Ink is the primary icon; the others are the alternates Settings offers.
enum ManiculeTheme: String, CaseIterable, Sendable {
    case ink, cobalt, tomato, moss, oxblood, mustard, print
}

enum ManiculeAppearance: String, CaseIterable, Sendable {
    case light, dark, tinted
}

/// The colours of the icon: a tile, the hand's line and the spark it points at. The dark and tinted icons have no tile:
/// they sit on the system's own backdrop.
struct ManiculePalette: Sendable {
    var skyTop: ManiculeRGBA?
    var skyBottom: ManiculeRGBA?
    /// Riso halftone dots over the tile, for the Print icon.
    var skyDots: ManiculeRGBA?
    var hand: ManiculeRGBA
    var spark: ManiculeRGBA

    private static let cream: UInt32 = 0xF7F1E3, ink: UInt32 = 0x1B2230

    static func icon(_ theme: ManiculeTheme, _ appearance: ManiculeAppearance) -> ManiculePalette {
        // The tile from top to bottom, the hand and the spark on it, and the spark on the dark Home Screen.
        let (top, bottom, hand, spark, darkSpark): (UInt32, UInt32, UInt32, UInt32, UInt32) = switch theme {
        case .ink: (0x2A3346, 0x1B2230, cream, 0xE8793A, 0xE8793A)
        case .cobalt: (0x4F2DD3, 0x3E20B5, cream, 0xF8E85A, 0xF8E85A)
        case .tomato: (0xB83A2A, 0xE8793A, cream, 0xFFF3C4, 0xE8793A)
        case .moss: (0x163D2E, 0x0E2A20, cream, 0xE8793A, 0xE8793A)
        case .oxblood: (0x5E1F30, 0x3A1020, cream, 0xF2C04E, 0xF2C04E)
        case .mustard: (0xE09A1E, 0xF2C04E, ink, 0xFFFBE8, 0xF2C04E)
        case .print: (0xF7F4EC, 0xF7F4EC, ink, 0xFF48B0, 0xFF48B0)
        }
        var palette = ManiculePalette(skyTop: ManiculeRGBA(hex: top), skyBottom: ManiculeRGBA(hex: bottom),
                                      skyDots: theme == .print ? ManiculeRGBA(hex: 0x0078BF) : nil,
                                      hand: ManiculeRGBA(hex: hand), spark: ManiculeRGBA(hex: spark))
        switch appearance {
        case .light: return palette
        case .dark:
            palette.skyTop = nil; palette.skyBottom = nil; palette.skyDots = nil
            palette.hand = ManiculeRGBA(hex: cream)
            palette.spark = ManiculeRGBA(hex: darkSpark)
            return palette
        case .tinted:
            // Luminance becomes the tint: the hand brightest, the spark a step down so the two stay apart.
            return ManiculePalette(skyTop: nil, skyBottom: nil, skyDots: nil, hand: ManiculeRGBA(white: 0.95), spark: ManiculeRGBA(white: 0.7))
        }
    }

    /// The in-app mark on light paper: the primary icon's ink tile.
    static var launchLight: ManiculePalette { icon(.ink, .light) }

    /// The in-app mark at night: the ink tile a shade deeper, so it stays a tile on dark paper.
    static var launchDark: ManiculePalette {
        var palette = icon(.ink, .light)
        palette.skyTop = ManiculeRGBA(hex: 0x232B3B)
        palette.skyBottom = ManiculeRGBA(hex: 0x151A25)
        return palette
    }
}

/// The layers of the icon, in draw order.
enum ManiculeLayer: String, CaseIterable, Sendable {
    case sky, hand, spark
}

struct ManiculePart {
    let layer: ManiculeLayer
    let name: String
    let path: CGPath
    let fill: ManiculeRGBA?
    let stroke: ManiculeRGBA?
    let lineWidth: CGFloat
    let lineCap: CGLineCap

    init(_ layer: ManiculeLayer, _ name: String, _ path: CGPath, fill: ManiculeRGBA? = nil, stroke: ManiculeRGBA? = nil,
         lineWidth: CGFloat = 0, lineCap: CGLineCap = .round) {
        self.layer = layer; self.name = name; self.path = path
        self.fill = fill; self.stroke = stroke; self.lineWidth = lineWidth; self.lineCap = lineCap
    }
}

/// The Manicule mark: a hand ☞ drawn as one pen line, pointing at a spark, in a 1024-unit square with y down.
enum ManiculeArt {
    static let canvas: CGFloat = 1024

    // MARK: Geometry

    /// The hand is drawn in its own units (about 700 × 320) and placed in the square by `handFrame`.
    static let handFrame = CGAffineTransform(a: 0.9116, b: 0, c: 0, d: 0.9116, tx: -86.9, ty: 138.88)
    /// The pen's width in the hand's own units; in the square it is `handLine * handFrame.a`, about 31.
    static let handLine: CGFloat = 34

    /// The hand's outline in its own units: the cuff on the left, the index finger reaching right, the three curled
    /// fingers stacked under it as knuckles.
    static var handOutline: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 170, y: 388))
        path.addLine(to: CGPoint(x: 290, y: 392))
        path.addQuadCurve(to: CGPoint(x: 420, y: 346), control: CGPoint(x: 330, y: 330))
        path.addLine(to: CGPoint(x: 820, y: 346))
        path.addQuadCurve(to: CGPoint(x: 872, y: 392), control: CGPoint(x: 872, y: 346))
        path.addQuadCurve(to: CGPoint(x: 820, y: 436), control: CGPoint(x: 872, y: 436))
        path.addLine(to: CGPoint(x: 620, y: 436))
        path.addQuadCurve(to: CGPoint(x: 664, y: 476), control: CGPoint(x: 664, y: 440))
        path.addQuadCurve(to: CGPoint(x: 620, y: 512), control: CGPoint(x: 664, y: 512))
        path.addQuadCurve(to: CGPoint(x: 654, y: 552), control: CGPoint(x: 654, y: 518))
        path.addQuadCurve(to: CGPoint(x: 612, y: 588), control: CGPoint(x: 654, y: 588))
        path.addQuadCurve(to: CGPoint(x: 640, y: 628), control: CGPoint(x: 642, y: 596))
        path.addQuadCurve(to: CGPoint(x: 596, y: 660), control: CGPoint(x: 636, y: 660))
        path.addLine(to: CGPoint(x: 420, y: 660))
        path.addQuadCurve(to: CGPoint(x: 290, y: 636), control: CGPoint(x: 330, y: 660))
        path.addLine(to: CGPoint(x: 170, y: 640))
        path.closeSubpath()
        return path
    }

    /// The thumb tucked under the finger, and the seam where the cuff meets the hand, in the hand's own units.
    static var handDetails: CGPath {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 420, y: 436))
        path.addLine(to: CGPoint(x: 590, y: 436))
        path.addQuadCurve(to: CGPoint(x: 626, y: 470), control: CGPoint(x: 626, y: 436))
        path.move(to: CGPoint(x: 290, y: 392))
        path.addLine(to: CGPoint(x: 290, y: 636))
        return path
    }

    /// The spark at the fingertip and the small one above it, in the square.
    static let sparkCenter = CGPoint(x: 852.3, y: 480.2)
    static let sparkRadius: CGFloat = 135.7
    static let smallSparkCenter = CGPoint(x: 714.5, y: 342.4)
    static let smallSparkRadius: CGFloat = 50.9

    /// A four-pointed spark: its points `radius` from the centre, its sides drawn in to `pinch` of that.
    static func spark(_ c: CGPoint, radius r: CGFloat, pinch: CGFloat = 0.22) -> CGPath {
        let k = r * pinch
        let path = CGMutablePath()
        path.move(to: CGPoint(x: c.x, y: c.y - r))
        path.addCurve(to: CGPoint(x: c.x + r, y: c.y), control1: CGPoint(x: c.x + k, y: c.y - k), control2: CGPoint(x: c.x + k, y: c.y - k))
        path.addCurve(to: CGPoint(x: c.x, y: c.y + r), control1: CGPoint(x: c.x + k, y: c.y + k), control2: CGPoint(x: c.x + k, y: c.y + k))
        path.addCurve(to: CGPoint(x: c.x - r, y: c.y), control1: CGPoint(x: c.x - k, y: c.y + k), control2: CGPoint(x: c.x - k, y: c.y + k))
        path.addCurve(to: CGPoint(x: c.x, y: c.y - r), control1: CGPoint(x: c.x - k, y: c.y - k), control2: CGPoint(x: c.x - k, y: c.y - k))
        path.closeSubpath()
        return path
    }

    // MARK: Parts

    static func parts(_ p: ManiculePalette, includesSky: Bool) -> [ManiculePart] {
        var parts: [ManiculePart] = []
        if includesSky, let sky = p.skyTop {
            parts.append(ManiculePart(.sky, "sky", CGPath(rect: CGRect(x: 0, y: 0, width: canvas, height: canvas), transform: nil), fill: sky))
        }
        var frame = handFrame
        let width = handLine * handFrame.a
        parts.append(ManiculePart(.hand, "hand", handOutline.copy(using: &frame)!, stroke: p.hand, lineWidth: width))
        parts.append(ManiculePart(.hand, "handDetails", handDetails.copy(using: &frame)!, stroke: p.hand, lineWidth: width))
        parts.append(ManiculePart(.spark, "spark", spark(sparkCenter, radius: sparkRadius), fill: p.spark))
        parts.append(ManiculePart(.spark, "smallSpark", spark(smallSparkCenter, radius: smallSparkRadius), fill: p.spark))
        return parts
    }

    // MARK: Renderer

    /// Draws the icon into a bitmap of `size` points with (0, 0) at the top left.
    static func draw(in ctx: CGContext, size: CGFloat, palette: ManiculePalette, includesSky: Bool) {
        let scale = size / canvas
        ctx.saveGState()
        ctx.translateBy(x: 0, y: size)
        ctx.scaleBy(x: scale, y: -scale)
        for part in parts(palette, includesSky: includesSky) {
            if part.layer == .sky {
                drawSky(ctx, palette)
                continue
            }
            if let fill = part.fill {
                ctx.addPath(part.path)
                ctx.setFillColor(fill.cgColor)
                ctx.fillPath()
            }
            if let stroke = part.stroke {
                ctx.addPath(part.path)
                ctx.setStrokeColor(stroke.cgColor)
                ctx.setLineWidth(part.lineWidth)
                ctx.setLineCap(part.lineCap)
                ctx.setLineJoin(.round)
                ctx.strokePath()
            }
        }
        ctx.restoreGState()
    }

    private static func drawSky(_ ctx: CGContext, _ p: ManiculePalette) {
        guard let top = p.skyTop else { return }
        let bottom = p.skyBottom ?? top
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        ctx.setFillColor(top.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: canvas, height: canvas))
        if let gradient = CGGradient(colorsSpace: space, colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: canvas), options: [])
        }
        guard let dots = p.skyDots else { return }
        ctx.saveGState()
        ctx.setBlendMode(.multiply)
        ctx.setFillColor(dots.cgColor)
        let cell: CGFloat = 30
        var y = cell / 2
        while y < canvas {
            var x = cell / 2
            while x < canvas {
                let t = ((x - 512) * -0.34 + (y - 512) * 0.94) / 900 + 0.25
                let radius = cell * 0.34 * max(0, min(1, t))
                if radius > cell * 0.06 {
                    ctx.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                }
                x += cell
            }
            y += cell
        }
        ctx.restoreGState()
    }
}
