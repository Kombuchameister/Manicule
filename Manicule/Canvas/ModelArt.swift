import Metal
import SceneKit
import UIKit
import simd

/// A Wolfram model set up in SceneKit: its surfaces, lines, points and solids in a box of the plot's proportions, the
/// box and its ticks and labels in the app's ink, lit from the eye, seen from `view`. The box's longest side is one
/// unit, centred on the origin; the plot's z is up. Build one on the thread that renders it.
final class ModelScene {
    let scene = SCNScene()
    let camera = SCNNode()
    private let mesh: WolframMesh
    private let onDark: Bool
    private let ink: UIColor
    /// Half the box's sides, in the plot's axes.
    let half: SIMD3<Float>
    /// Scene units per plot unit, along each of the plot's axes.
    let scale: SIMD3<Double>
    private let middle: SIMD3<Double>
    private var axes: SCNNode?
    private var axesSides: [Float] = []
    private(set) var view: WolframModel.View
    private var aspect: CGFloat
    /// The eye's distance from the middle of the box: about Wolfram's own.
    static let distance: Float = 3.4

    init(mesh: WolframMesh, view: WolframModel.View, onDark: Bool, aspect: CGFloat) {
        self.mesh = mesh
        self.onDark = onDark
        self.view = view
        self.aspect = aspect
        ink = TextBox.Tint.ink.color(onDark: onDark)
        let ranges = mesh.ranges
        half = mesh.ratios / 2
        scale = SIMD3((0..<3).map { Double(mesh.ratios[$0]) / (ranges[$0].upperBound - ranges[$0].lowerBound) })
        middle = SIMD3((0..<3).map { (ranges[$0].lowerBound + ranges[$0].upperBound) / 2 })
        scene.background.contents = UIColor.clear

        let content = SCNNode()
        for surface in mesh.surfaces { surfaceNodes(surface).forEach(content.addChildNode) }
        for lines in mesh.lines { content.addChildNode(lineNode(lines)) }
        for dots in mesh.dots { content.addChildNode(dotNode(dots)) }
        for solids in mesh.solids { content.addChildNode(solidNode(solids)) }
        scene.rootNode.addChildNode(content)
        if mesh.box { scene.rootNode.addChildNode(boxNode()) }

        let lens = SCNCamera()
        lens.zNear = 0.1
        lens.zFar = 20
        camera.camera = lens
        scene.rootNode.addChildNode(camera)
        addLights()
        show(view, aspect: aspect)
    }

    // MARK: Coordinates

    /// A point of the plot in the box's own axes, centred and scaled; z up.
    func boxed(_ point: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>((SIMD3<Double>(point) - middle) * scale)
    }

    /// The box's axes to SceneKit's: x right, y up, z towards the viewer. The plot's y goes back into the screen.
    static func kit(_ q: SIMD3<Float>) -> SIMD3<Float> { SIMD3(q.x, q.z, -q.y) }

    /// A point of the plot in SceneKit's space.
    func placed(_ point: SIMD3<Float>) -> SIMD3<Float> { Self.kit(boxed(point)) }

    /// A normal given in the plot's coordinates, turned with the box's stretching.
    func turned(normal: SIMD3<Float>) -> SIMD3<Float> {
        let q = SIMD3<Float>(SIMD3<Double>(normal) / scale)
        let length = simd_length(q)
        return length > 1e-12 ? Self.kit(q / length) : SIMD3(0, 1, 0)
    }

    /// Scene units for a length in the plot's units, the box's stretching averaged.
    private var meanScale: Float { Float(pow(scale.x * scale.y * scale.z, 1.0 / 3)) }

    // MARK: Looking

    /// Seen from `view`, framed to fill a picture `aspect` wide over high. Ticks move to the edges nearest the eye.
    func show(_ view: WolframModel.View, aspect: CGFloat) {
        self.view = view
        self.aspect = max(aspect, 0.05)
        let sides = mesh.axes ? Self.tickSides(for: view, half: half) : []
        if sides != axesSides || axes == nil {
            axes?.removeFromParentNode()
            axes = mesh.axes ? axesNode(sides: sides) : SCNNode()
            axesSides = sides
            scene.rootNode.addChildNode(axes!)
        }
        frame()
    }

    /// Which edges carry the ticks: the floor's (the top's from below) for x and y, each on the side nearer the eye,
    /// and the upright edge at the left of the picture for z.
    static func tickSides(for view: WolframModel.View, half: SIMD3<Float>) -> [Float] {
        let eye = SIMD3<Float>(view.eye)
        let floor: Float = view.elevation >= 0 ? -1 : 1
        let xEdgeY: Float = eye.y < 0 ? -1 : 1
        let yEdgeX: Float = eye.x < 0 ? -1 : 1
        // Across the picture: the eye looks along -eye, z up.
        let right = simd_normalize(simd_cross(-eye, SIMD3(0, 0, 1)))
        let corners: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1)]
        let left = corners.min { simd_dot(SIMD3($0.x * half.x, $0.y * half.y, 0), right) < simd_dot(SIMD3($1.x * half.x, $1.y * half.y, 0), right) }!
        return [floor, xEdgeY, yEdgeX, left.x, left.y]
    }

    private func frame() {
        let eye = SIMD3<Float>(view.eye)
        let forward = Self.kit(-eye)
        let up = Self.kit(SIMD3(0, 0, 1))
        let right = simd_normalize(simd_cross(forward, up))
        let trueUp = simd_cross(right, forward)
        let position = Self.kit(eye) * Self.distance
        // Everything that must show, as seen from the eye: the box's corners and the labels' reach.
        var reach: [SIMD3<Float>] = []
        for i in 0..<8 {
            let sign = SIMD3<Float>(i & 1 == 0 ? -1 : 1, i & 2 == 0 ? -1 : 1, i & 4 == 0 ? -1 : 1)
            reach.append(Self.kit(sign * half))
        }
        for node in axes?.childNodes ?? [] where node.name == "label" {
            let r = Float(node.boundingSphere.radius)
            let p = SIMD3<Float>(node.simdPosition)
            reach += [p + right * r, p - right * r, p + trueUp * r, p - trueUp * r]
        }
        var low = SIMD2<Float>(.infinity, .infinity), high = SIMD2<Float>(-.infinity, -.infinity)
        for point in reach {
            let d = point - position, depth = max(simd_dot(d, forward), 0.1)
            let t = SIMD2(simd_dot(d, right) / depth, simd_dot(d, trueUp) / depth)
            low = simd_min(low, t)
            high = simd_max(high, t)
        }
        // Aimed at the middle of what shows, so nothing is cut and little is wasted.
        let centre = (low + high) / 2
        let shift = right * centre.x * Self.distance + trueUp * centre.y * Self.distance
        camera.simdPosition = position + shift
        camera.simdLook(at: shift, up: up, localFront: SIMD3(0, 0, -1))
        let halfTan = max((high.y - low.y) / 2, (high.x - low.x) / 2 / Float(aspect)) * 1.04
        camera.camera?.projectionDirection = .vertical
        camera.camera?.fieldOfView = CGFloat(2 * atan(halfTan) * 180 / .pi)
    }

    private func addLights() {
        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 420
        ambient.color = UIColor.white
        let soft = SCNNode()
        soft.light = ambient
        scene.rootNode.addChildNode(soft)
        // Lights that turn with the eye, as Wolfram's do: one from above left, a weaker one from the right.
        for (intensity, angles) in [(CGFloat(720), SIMD3<Float>(-0.55, -0.45, 0)), (CGFloat(300), SIMD3<Float>(-0.15, 0.75, 0))] {
            let light = SCNLight()
            light.type = .directional
            light.intensity = intensity
            light.color = UIColor.white
            let node = SCNNode()
            node.light = light
            node.simdEulerAngles = angles
            camera.addChildNode(node)
        }
    }

    // MARK: Parts

    private func colour(_ colour: WolframMesh.Colour, ink usesInk: Bool = false) -> UIColor {
        if usesInk { return ink }
        let c = colour.on(dark: onDark)
        return UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1)
    }

    private static func material(_ colour: UIColor, opacity: Float, lit: Bool) -> SCNMaterial {
        let material = SCNMaterial()
        material.diffuse.contents = colour
        material.lightingModel = lit ? .blinn : .constant
        if lit {
            material.specular.contents = UIColor(white: 0.18, alpha: 1)
            material.shininess = 0.35
        }
        if opacity < 1 {
            material.transparency = CGFloat(opacity)
            material.writesToDepthBuffer = false
            material.blendMode = .alpha
        }
        return material
    }

    private static func source(_ floats: [Float], semantic: SCNGeometrySource.Semantic, components: Int = 3) -> SCNGeometrySource {
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometrySource(data: data, semantic: semantic, vectorCount: floats.count / components, usesFloatComponents: true,
                                 componentsPerVector: components, bytesPerComponent: 4, dataOffset: 0, dataStride: 4 * components)
    }

    private static func element(_ indices: [UInt32]) -> SCNGeometryElement {
        let data = indices.withUnsafeBufferPointer { Data(buffer: $0) }
        return SCNGeometryElement(data: data, primitiveType: .triangles, primitiveCount: indices.count / 3, bytesPerIndex: 4)
    }

    private static func flat(_ vectors: [SIMD3<Float>]) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(vectors.count * 3)
        for v in vectors { out += [v.x, v.y, v.z] }
        return out
    }

    /// A surface, both its sides: Wolfram's surfaces are open, and the back of one must catch the light as well as its front.
    private func surfaceNodes(_ surface: WolframMesh.Surface) -> [SCNNode] {
        let points = surface.points.map(placed)
        var normals = surface.normals.map { turned(normal: $0) }
        if normals.count != points.count { normals = Self.smoothNormals(points: points, triangles: surface.triangles) }
        // Normals pointing away from the eye side of the triangle they belong to are flipped, so each side gets its own.
        if let first = surface.triangles.first.map(Int.init), surface.triangles.count >= 3 {
            let a = points[first], b = points[Int(surface.triangles[1])], c = points[Int(surface.triangles[2])]
            if simd_dot(simd_cross(b - a, c - a), normals[first] + normals[Int(surface.triangles[1])] + normals[Int(surface.triangles[2])]) < 0 {
                normals = normals.map { -$0 }
            }
        }
        // Wolfram's colours are sRGB; SceneKit takes a vertex's colour as linear light, and would wash them out.
        let colours: [Float]? = surface.colours.isEmpty ? nil : surface.colours.map { Self.linear(Float($0) / 255) }
        let material = Self.material(surface.colours.isEmpty ? colour(surface.colour) : .white, opacity: surface.opacity, lit: true)
        let reversed = stride(from: 0, to: surface.triangles.count, by: 3).flatMap { [surface.triangles[$0], surface.triangles[$0 + 2], surface.triangles[$0 + 1]] }
        return [(normals, surface.triangles), (normals.map { -$0 }, reversed)].map { normals, triangles in
            var sources = [Self.source(Self.flat(points), semantic: .vertex), Self.source(Self.flat(normals), semantic: .normal)]
            if let colours { sources.append(Self.source(colours, semantic: .color)) }
            let geometry = SCNGeometry(sources: sources, elements: [Self.element(triangles)])
            geometry.materials = [material]
            let node = SCNNode(geometry: geometry)
            if surface.opacity < 1 { node.renderingOrder = 5 }
            return node
        }
    }

    /// An sRGB component as linear light.
    static func linear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    /// Each point's normal, the average of the faces it is a corner of, for a surface sent without normals.
    static func smoothNormals(points: [SIMD3<Float>], triangles: [UInt32]) -> [SIMD3<Float>] {
        var sums = [SIMD3<Float>](repeating: .zero, count: points.count)
        for t in stride(from: 0, to: triangles.count - 2, by: 3) {
            let i = Int(triangles[t]), j = Int(triangles[t + 1]), k = Int(triangles[t + 2])
            let face = simd_cross(points[j] - points[i], points[k] - points[i])
            sums[i] += face; sums[j] += face; sums[k] += face
        }
        return sums.map { simd_length($0) > 1e-12 ? simd_normalize($0) : SIMD3(0, 1, 0) }
    }

    /// Runs of points as round tubes of `radius`, each segment a prism a little longer than itself, so joints don't gap.
    static func tubes(_ runs: [[SIMD3<Float>]], radius: Float, sides: Int = 6) -> (points: [Float], normals: [Float], triangles: [UInt32]) {
        var points: [Float] = [], normals: [Float] = [], triangles: [UInt32] = []
        let ring = (0..<sides).map { Float($0) / Float(sides) * 2 * .pi }
        for run in runs {
            for index in 0..<max(run.count - 1, 0) {
                let a = run[index], b = run[index + 1], along = b - a, length = simd_length(along)
                guard length > 1e-7 else { continue }
                let d = along / length
                let u = simd_normalize(simd_cross(d, abs(d.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0))), v = simd_cross(d, u)
                let start = a - d * radius * 0.5, end = b + d * radius * 0.5
                let base = UInt32(points.count / 3)
                for end in [start, end] {
                    for angle in ring {
                        let n = u * cos(angle) + v * sin(angle), p = end + n * radius
                        points += [p.x, p.y, p.z]
                        normals += [n.x, n.y, n.z]
                    }
                }
                let k = UInt32(sides)
                for i in 0..<k {
                    let j = (i + 1) % k
                    triangles += [base + i, base + k + i, base + k + j, base + i, base + k + j, base + j]
                }
            }
        }
        return (points, normals, triangles)
    }

    private static func tubeNode(_ runs: [[SIMD3<Float>]], radius: Float, material: SCNMaterial) -> SCNNode {
        let built = tubes(runs, radius: radius)
        guard !built.triangles.isEmpty else { return SCNNode() }
        let geometry = SCNGeometry(sources: [source(built.points, semantic: .vertex), source(built.normals, semantic: .normal)],
                                   elements: [element(built.triangles)])
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    /// Thickness in scene units for a share of the plot's width; the picture is about 1.6 units across.
    private static func radius(width: Float?, fallback: Float, least: Float) -> Float {
        max(width.map { $0 * 0.8 } ?? fallback, least)
    }

    private func lineNode(_ lines: WolframMesh.Lines) -> SCNNode {
        let radius = lines.mesh ? Self.radius(width: lines.width, fallback: 0.0016, least: 0.0014)
                                : Self.radius(width: lines.width, fallback: 0.0045, least: 0.0025)
        let opacity = lines.ink && lines.mesh ? min(lines.opacity, 0.45) : lines.opacity
        return Self.tubeNode(lines.runs.map { $0.map(placed) }, radius: radius,
                             material: Self.material(colour(lines.colour, ink: lines.ink), opacity: opacity, lit: false))
    }

    private func dotNode(_ dots: WolframMesh.Dots) -> SCNNode {
        let radius = (dots.size ?? 0.012) * 0.6
        let sphere = SCNSphere(radius: CGFloat(radius))
        sphere.segmentCount = dots.points.count > 2000 ? 6 : 12
        sphere.materials = [Self.material(colour(dots.colour, ink: dots.ink), opacity: 1, lit: true)]
        let group = SCNNode()
        for point in dots.points {
            let node = SCNNode(geometry: sphere)
            node.simdPosition = placed(point)
            group.addChildNode(node)
        }
        return group.flattenedClone()
    }

    private func solidNode(_ solids: WolframMesh.Solids) -> SCNNode {
        let material = Self.material(colour(solids.colour), opacity: solids.opacity, lit: true)
        let group = SCNNode()
        for shape in solids.shapes {
            let points = shape.points.map(placed)
            let radius = shape.radius.map { $0 * meanScale }
            switch shape.kind {
            case .sphere:
                let sphere = SCNSphere(radius: CGFloat(radius ?? meanScale))
                sphere.segmentCount = 36
                sphere.materials = [material]
                let node = SCNNode(geometry: sphere)
                node.simdPosition = points[0]
                group.addChildNode(node)
            case .cylinder, .cone:
                group.addChildNode(Self.rod(from: points[0], to: points[1], radius: radius ?? meanScale, cone: shape.kind == .cone, material: material))
            case .cuboid:
                let low = simd_min(points[0], points[1]), high = simd_max(points[0], points[1]), size = high - low
                let box = SCNBox(width: CGFloat(size.x), height: CGFloat(size.y), length: CGFloat(size.z), chamferRadius: 0)
                box.materials = [material]
                let node = SCNNode(geometry: box)
                node.simdPosition = (low + high) / 2
                group.addChildNode(node)
            case .tube:
                group.addChildNode(Self.tubeNode([points], radius: radius ?? 0.006, material: material))
            case .arrow:
                group.addChildNode(Self.arrow(points, radius: radius ?? 0.004, head: solids.head ?? 0.04, material: material))
            }
        }
        return group.flattenedClone()
    }

    /// A cylinder, or a cone with its base at `a`, from `a` to `b`.
    private static func rod(from a: SIMD3<Float>, to b: SIMD3<Float>, radius: Float, cone: Bool, material: SCNMaterial) -> SCNNode {
        let length = simd_length(b - a)
        let geometry: SCNGeometry = cone ? SCNCone(topRadius: 0, bottomRadius: CGFloat(radius), height: CGFloat(length))
                                         : SCNCylinder(radius: CGFloat(radius), height: CGFloat(length))
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.simdPosition = (a + b) / 2
        if length > 1e-7 { node.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: (b - a) / length) }
        return node
    }

    /// A shaft along the path and a cone at its end, as long as `head` of the picture's width or, for a short arrow, less.
    private static func arrow(_ path: [SIMD3<Float>], radius: Float, head: Float, material: SCNMaterial) -> SCNNode {
        let node = SCNNode()
        guard path.count >= 2, let tip = path.last else { return node }
        let before = path[path.count - 2], last = simd_length(tip - before)
        guard last > 1e-7 else { return node }
        let total = zip(path, path.dropFirst()).reduce(Float(0)) { $0 + simd_length($1.1 - $1.0) }
        let headLength = min(head * 1.6 * 0.5, total * 0.45, last), d = (tip - before) / last
        let base = tip - d * headLength
        node.addChildNode(tubeNode([Array(path.dropLast()) + [base]], radius: radius, material: material))
        node.addChildNode(rod(from: base, to: tip, radius: max(radius * 2.6, headLength * 0.32), cone: true, material: material))
        return node
    }

    // MARK: Box, ticks and labels

    private func boxNode() -> SCNNode {
        var runs: [[SIMD3<Float>]] = []
        for axis in 0..<3 {
            let others = [0, 1, 2].filter { $0 != axis }
            for s in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                var a = SIMD3<Float>(repeating: 0)
                a[others[0]] = s.0 * half[others[0]]
                a[others[1]] = s.1 * half[others[1]]
                var b = a
                a[axis] = -half[axis]
                b[axis] = half[axis]
                runs.append([Self.kit(a), Self.kit(b)])
            }
        }
        return Self.tubeNode(runs, radius: 0.0021, material: Self.material(ink, opacity: 0.55, lit: false))
    }

    private func axesNode(sides: [Float]) -> SCNNode {
        let node = SCNNode()
        guard sides.count == 5 else { return node }
        let floor = sides[0] * half.z
        // Each axis: its edge's fixed coordinates, and the way out from the box its ticks point.
        let edges: [(axis: Int, at: SIMD3<Float>, out: SIMD3<Float>)] = [
            (0, SIMD3(0, sides[1] * half.y, floor), SIMD3(0, sides[1], 0)),
            (1, SIMD3(sides[2] * half.x, 0, floor), SIMD3(sides[2], 0, 0)),
            (2, SIMD3(sides[3] * half.x, sides[4] * half.y, 0), simd_normalize(SIMD3(sides[3], sides[4], 0))),
        ]
        var ticks: [[SIMD3<Float>]] = []
        let ranges = mesh.ranges
        for edge in edges {
            let range = ranges[edge.axis], side = mesh.ratios[edge.axis], span = range.upperBound - range.lowerBound
            let step = FunctionGraph.tickStep(span: span, target: Double(max(4, 5.5 * side)))
            // Wolfram's ranges often stop a hair short of a round end, as -0.999999 to 0.999999 for -1 to 1.
            let reach = (range.lowerBound - span * 0.002)...(range.upperBound + span * 0.002)
            for value in FunctionGraph.ticks(in: reach, step: step) {
                var at = edge.at
                at[edge.axis] = Float((min(max(value, range.lowerBound), range.upperBound) - middle[edge.axis]) * scale[edge.axis])
                ticks.append([Self.kit(at), Self.kit(at + edge.out * 0.03)])
                let label = labelNode(FunctionGraph.label(value, step: step), height: 0.05)
                label.simdPosition = Self.kit(at + edge.out * 0.095)
                node.addChildNode(label)
            }
            let name = mesh.labels[edge.axis]
            if !name.isEmpty {
                // Beyond the tick labels, at the middle of the edge.
                let at = edge.at
                let label = labelNode(name, height: 0.06, italic: name.count <= 2)
                label.simdPosition = Self.kit(at + edge.out * 0.22)
                node.addChildNode(label)
            }
        }
        node.addChildNode(Self.tubeNode(ticks, radius: 0.0021, material: Self.material(ink, opacity: 0.7, lit: false)))
        return node
    }

    /// A word that always faces the eye, drawn over everything, `height` scene units tall.
    private func labelNode(_ text: String, height: Float, italic: Bool = false) -> SCNNode {
        let image = Self.textImage(text, colour: ink, italic: italic)
        let plane = SCNPlane(width: CGFloat(height) * image.size.width / max(image.size.height, 1), height: CGFloat(height))
        let material = SCNMaterial()
        material.diffuse.contents = image
        material.lightingModel = .constant
        material.readsFromDepthBuffer = false
        material.writesToDepthBuffer = false
        material.isDoubleSided = true
        plane.materials = [material]
        let node = SCNNode(geometry: plane)
        node.name = "label"
        node.renderingOrder = 20
        node.constraints = [SCNBillboardConstraint()]
        return node
    }

    static func textImage(_ text: String, colour: UIColor, italic: Bool) -> UIImage {
        var font = UIFont.systemFont(ofSize: 44, weight: .regular)
        if italic, let slanted = font.fontDescriptor.withSymbolicTraits(.traitItalic) { font = UIFont(descriptor: slanted, size: 44) }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colour]
        let string = NSAttributedString(string: text, attributes: attributes)
        let bounds = string.boundingRect(with: CGSize(width: 2000, height: 200), options: .usesLineFragmentOrigin, context: nil)
        let size = CGSize(width: ceil(bounds.width) + 8, height: ceil(font.lineHeight) + 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in string.draw(at: CGPoint(x: 4, y: 2)) }
    }
}

/// Draws a Wolfram model on the page: rendered by SceneKit from the way it is turned, kept for redrawing, and set in the
/// item's rectangle, y-down. Thread-safe.
enum ModelArt {
    private static let meshes = LRUCache<WolframMesh>(capacity: 8)
    private static let images = LRUCache<SharedImage>(capacity: 24)
    nonisolated(unsafe) private static let device = MTLCreateSystemDefaultDevice()
    /// The longest side, in pixels, it is ever rendered at.
    static let largest: CGFloat = 2048

    /// The model in the asset at `url`, read once and kept.
    static func mesh(_ url: URL) -> WolframMesh? {
        meshes.value(url.path(percentEncoded: false)) { (try? Data(contentsOf: url)).flatMap { WolframMesh(data: $0) } }
    }

    static func draw(_ model: WolframModel, assets: URL, in ctx: CGContext, rect: CGRect, onDark: Bool) {
        guard rect.width > 1, rect.height > 1, let mesh = mesh(assets.appending(path: model.file)) else { return }
        let device = ctx.userSpaceToDeviceSpaceTransform
        // A PDF has no pixels of its own: it gets the model at twice its size, as a print would want.
        let pixelsPerPoint = max((device.a * device.a + device.b * device.b).squareRoot(), 2)
        let pixels = size(for: rect.size, pixelsPerPoint: pixelsPerPoint)
        let key = "\(model.file)|\(model.view.azimuth)|\(model.view.elevation)|\(onDark)|\(Int(pixels.width))x\(Int(pixels.height))"
        guard let image = images.value(key, create: { render(mesh, view: model.view, onDark: onDark, pixels: pixels).map(SharedImage.init) })?.image else { return }
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.maxY + rect.minY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)
        ctx.restoreGState()
    }

    /// Pixels to render at for a rectangle, in steps of 32 so a small change in size or zoom reuses the last picture.
    static func size(for points: CGSize, pixelsPerPoint: CGFloat) -> CGSize {
        let want = CGSize(width: points.width * pixelsPerPoint, height: points.height * pixelsPerPoint)
        let shrink = min(1, largest / max(want.width, want.height, 1))
        func stepped(_ value: CGFloat) -> CGFloat { max(64, (value * shrink / 32).rounded(.up) * 32) }
        return CGSize(width: stepped(want.width), height: stepped(want.height))
    }

    /// The model rendered, its background clear; nil where there is no GPU.
    static func render(_ mesh: WolframMesh, view: WolframModel.View, onDark: Bool, pixels: CGSize) -> CGImage? {
        guard let device else { return nil }
        let built = ModelScene(mesh: mesh, view: view, onDark: onDark, aspect: pixels.width / max(pixels.height, 1))
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = built.scene
        renderer.pointOfView = built.camera
        renderer.autoenablesDefaultLighting = false
        return renderer.snapshot(atTime: 0, with: pixels, antialiasingMode: .multisampling4X).cgImage
    }
}
