import CoreGraphics
import Foundation

/// Solids the assistant asks for by name, drawn by the app so their edges, hidden lines and perspective come out right,
/// and the projection that puts any 3D point of the assistant's into the same picture.
///
/// Space: x runs right, y up, z back into the page, each from 0 to the solid's width, height and depth.
/// Flat-faced solids are drawn in cabinet projection, depth going up and to the right at 30° and half length, so the front,
/// top and right faces show; an edge is dashed when both faces beside it face away. Round solids are seen from a
/// little above, so circles lying flat become ellipses with their back half dashed.
enum FigureSolid: String, CaseIterable {
    case cube, box, pyramid, prism, tetrahedron, cylinder, cone, sphere

    typealias Projection = @Sendable (Double, Double, Double) -> CGPoint

    /// How far a unit of depth moves a point right and up, in cabinet projection. At 45° a cube's space diagonal fell
    /// on the line of its receding edges and looked like one more hidden edge; at 30° no diagonal lines up with an edge.
    static let recedeX = 0.5 * cos(Double.pi / 6)
    static let recedeY = 0.5 * sin(Double.pi / 6)

    /// Cabinet projection to figure units, y down.
    static let oblique: Projection = { x, y, z in CGPoint(x: x + recedeX * z, y: -(y + recedeY * z)) }

    /// How flat a level circle looks when seen from a little above.
    static let tilt = 0.32

    var isRound: Bool { self == .cylinder || self == .cone || self == .sphere }

    /// The projection for this solid, which the assistant's labels and extra lines share.
    func projection(width: Double) -> Projection {
        guard isRound else { return Self.oblique }
        let middle = width / 2
        return { x, y, z in CGPoint(x: x, y: -(y + Self.tilt * (z - middle))) }
    }

    /// The solid's lines, in figure units, y down.
    func strokes(width: Double, height: Double, depth: Double) -> [AgentMark.FigureStroke] {
        let w = width, h = self == .cube ? width : height, d = self == .cube ? width : depth
        switch self {
        case .cube, .box:
            return Self.edges(of: [[0, 0, 0], [w, 0, 0], [w, h, 0], [0, h, 0], [0, 0, d], [w, 0, d], [w, h, d], [0, h, d]],
                              faces: [[0, 1, 2, 3], [4, 5, 6, 7], [0, 1, 5, 4], [3, 2, 6, 7], [0, 3, 7, 4], [1, 2, 6, 5]])
        case .pyramid:
            return Self.edges(of: [[0, 0, 0], [w, 0, 0], [w, 0, d], [0, 0, d], [w / 2, h, d / 2]],
                              faces: [[0, 1, 2, 3], [0, 1, 4], [1, 2, 4], [2, 3, 4], [3, 0, 4]])
        case .prism:
            return Self.edges(of: [[0, 0, 0], [w, 0, 0], [w / 2, h, 0], [0, 0, d], [w, 0, d], [w / 2, h, d]],
                              faces: [[0, 1, 2], [3, 4, 5], [0, 1, 4, 3], [1, 2, 5, 4], [2, 0, 3, 5]])
        case .tetrahedron:
            return Self.edges(of: [[0, 0, 0], [w, 0, 0], [w * 0.4, 0, d], [w * 0.45, h, d * 0.35]],
                              faces: [[0, 1, 2], [0, 1, 3], [1, 2, 3], [2, 0, 3]])
        case .cylinder, .cone, .sphere:
            return round(width: w, height: h)
        }
    }

    private func round(width w: Double, height h: Double) -> [AgentMark.FigureStroke] {
        let project = projection(width: w)
        let r = w / 2
        /// A level circle at height y, its front half solid and back half dashed.
        func level(at y: Double) -> [AgentMark.FigureStroke] {
            func arc(_ from: Double, _ to: Double) -> [CGPoint] {
                (0...32).map { step in
                    let t = from + (to - from) * Double(step) / 32
                    return project(r + r * cos(t), y, r + r * sin(t))
                }
            }
            return [AgentMark.FigureStroke(points: arc(.pi, 2 * .pi)), AgentMark.FigureStroke(points: arc(0, .pi), dashed: true)]
        }
        switch self {
        case .cylinder:
            let top = (0...64).map { step -> CGPoint in
                let t = Double(step) / 64 * 2 * .pi
                return project(r + r * cos(t), h, r + r * sin(t))
            }
            return [AgentMark.FigureStroke(points: top)] + level(at: 0)
                + [AgentMark.FigureStroke(points: [project(0, 0, r), project(0, h, r)]),
                   AgentMark.FigureStroke(points: [project(w, 0, r), project(w, h, r)])]
        case .cone:
            let apex = project(r, h, r)
            return level(at: 0) + [AgentMark.FigureStroke(points: [project(0, 0, r), apex, project(w, 0, r)])]
        default:
            // A sphere: its outline, a circle of radius r around its centre, and its equator.
            let centre = project(r, r, r)
            let outline = (0...72).map { step -> CGPoint in
                let t = Double(step) / 72 * 2 * .pi
                return CGPoint(x: centre.x + r * cos(t), y: centre.y + r * sin(t))
            }
            return [AgentMark.FigureStroke(points: outline)] + level(at: r)
        }
    }

    /// A convex solid's edges, each dashed when both faces beside it face away from the viewer.
    private static func edges(of vertices: [[Double]], faces: [[Int]]) -> [AgentMark.FigureStroke] {
        let centre = (0..<3).map { axis in vertices.map { $0[axis] }.reduce(0, +) / Double(vertices.count) }
        // The direction the viewer looks from: cabinet projection flattens (-recedeX, -recedeY, 1), and the viewer is in front.
        let viewer = [recedeX, recedeY, -1.0]
        func minus(_ a: [Double], _ b: [Double]) -> [Double] { zip(a, b).map { $0 - $1 } }
        func dot(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { $0 * $1 }.reduce(0, +) }
        func cross(_ a: [Double], _ b: [Double]) -> [Double] {
            [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
        }
        var visible: [Set<Int>: Bool] = [:]
        for face in faces {
            let p = face.map { vertices[$0] }
            var normal = cross(minus(p[1], p[0]), minus(p[2], p[0]))
            let middle = (0..<3).map { axis in p.map { $0[axis] }.reduce(0, +) / Double(p.count) }
            if dot(normal, minus(middle, centre)) < 0 { normal = normal.map { -$0 } }
            let seen = dot(normal, viewer) > 1e-9
            for (a, b) in zip(face, face.dropFirst() + [face[0]]) {
                let edge: Set<Int> = [a, b]
                visible[edge] = (visible[edge] ?? false) || seen
            }
        }
        return visible.keys.sorted { $0.sorted().lexicographicallyPrecedes($1.sorted()) }.map { edge in
            let ends = edge.sorted().map { vertices[$0] }
            return AgentMark.FigureStroke(points: ends.map { oblique($0[0], $0[1], $0[2]) }, dashed: !(visible[edge] ?? true))
        }
    }
}
