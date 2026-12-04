import SwiftUI

struct ManiculeMarkPart: Sendable {
    let path: Path
    let fill: Color?
    let stroke: Color?
    let lineWidth: CGFloat
    let lineCap: CGLineCap
}

/// The art's parts in the groups the mark draws, converted once per palette.
struct ManiculeMarkGroups: Sendable {
    enum Group: CaseIterable, Sendable {
        case hand, spark
    }

    let skyTop: Color?
    let skyBottom: Color?
    private let groups: [Group: [ManiculeMarkPart]]

    static let launchLight = ManiculeMarkGroups(.launchLight)
    static let launchDark = ManiculeMarkGroups(.launchDark)

    init(_ palette: ManiculePalette) {
        skyTop = palette.skyTop.map(Color.init)
        skyBottom = palette.skyBottom.map(Color.init)
        var groups: [Group: [ManiculeMarkPart]] = [:]
        for part in ManiculeArt.parts(palette, includesSky: false) {
            let group: Group
            switch part.layer {
            case .sky: continue
            case .hand: group = .hand
            case .spark: group = .spark
            }
            groups[group, default: []].append(ManiculeMarkPart(path: Path(part.path), fill: part.fill.map(Color.init), stroke: part.stroke.map(Color.init),
                                                              lineWidth: part.lineWidth, lineCap: part.lineCap))
        }
        self.groups = groups
    }

    func parts(_ group: Group) -> [ManiculeMarkPart] { groups[group] ?? [] }
}

extension Color {
    init(_ rgba: ManiculeRGBA) { self.init(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a) }
}

/// The hand pointing at its spark as a square tile, as Settings › About shows it.
struct ManiculeMark: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let groups: ManiculeMarkGroups = colorScheme == .dark ? .launchDark : .launchLight
        ZStack {
            if let top = groups.skyTop {
                TileShape()
                    .fill(LinearGradient(colors: [top, groups.skyBottom ?? top], startPoint: .top, endPoint: .bottom))
            }
            Canvas { context, size in
                let scale = size.width / ManiculeArt.canvas
                context.draw(groups.parts(.hand), scale: scale)
                context.draw(groups.parts(.spark), scale: scale)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(TileShape())
    }
}

/// The icon's corner: 22.5% of the side, continuous.
private struct TileShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(roundedRect: rect, cornerRadius: rect.width * 0.225, style: .continuous)
    }
}

private extension GraphicsContext {
    func draw(_ parts: [ManiculeMarkPart], scale: CGFloat) {
        let transform = CGAffineTransform(scaleX: scale, y: scale)
        for part in parts {
            let path = part.path.applying(transform)
            if let fill = part.fill { self.fill(path, with: .color(fill)) }
            if let stroke = part.stroke {
                self.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: part.lineWidth * scale, lineCap: part.lineCap, lineJoin: .round))
            }
        }
    }
}
