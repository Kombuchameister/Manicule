import XCTest
import simd
@testable import Manicule

/// 3D plots the Wolfram Engine computes, which the app draws as models the user turns.
@MainActor
final class WolframModelTests: XCTestCase {
    /// What the host answers for Plot3D[x y, {x, -1, 1}, {y, -1, 1}, PlotPoints -> 4, MaxRecursion -> 0, Mesh -> 1,
    /// PlotStyle -> cobalt, AxesLabel -> {x, y, z}], as WolframHost/worker.wl's modelOf wrote it.
    private let plot3D = Data(#"""
    {"ok":true,"model":{"x":[-1.0,1.0],"y":[-1.0,1.0],"z":[-0.999998666667111,0.999998666667111],"ratios":[1.0,1.0,0.4],"box":true,"axes":true,"labels":["x","y","z"],"surfaces":[{"colour":[0.1843137254901961,0.30196078431372547,0.6274509803921569],"dark":[0.6509803921568628,0.7333333333333333,1.0],"opacity":1.0,"count":44,"points":"9f9\/v\/X\/f7\/q\/38\/o6qqvvX\/f7+cqqo+o6qqPvX\/f7+cqqq+9f9\/P\/X\/f7\/q\/3+\/9f9\/v6Oqqr6cqqo+o6qqvqOqqr4ljuM9o6qqPqOqqr4ljuO99f9\/P6Oqqr6cqqq+9f9\/v6Oqqj6cqqq+o6qqvqOqqj4ljuO9o6qqPqOqqj4ljuM99f9\/P6Oqqj6cqqo+9f9\/v\/X\/fz\/q\/3+\/o6qqvvX\/fz+cqqq+o6qqPvX\/fz+cqqo+9f9\/P\/X\/fz\/q\/38\/AAAAAPX\/f79vqqojAAAAAKOqqr5KHEcjAAAAAKOqqj5KHEejAAAAAPX\/fz9vqqqjAAAAAKOqKr8ljuM9AAAAAI2qqqMljuM9AAAAAKOqKj8ljuM9o6qqvgAAAABKHEcj9f9\/vwAAAABvqqojo6qqPgAAAABKHEej9f9\/PwAAAABvqqqjo6oqvwAAAAAljuM9jaqqIwAAAAAljuM9o6oqPwAAAAAljuM9AAAAAAAAAAAljuM9","normals":"OM0TPzjNEz8+zRM\/9DAwP\/Draj78MDA\/9DAwP\/Drar78MDA\/OM0TPzjNE78+zRM\/8OtqPvQwMD\/8MDA\/rF+aPqxfmj6Nj2c\/rF+aPqxfmr6Nj2c\/8OtqPvQwML\/8MDA\/8OtqvvQwMD\/8MDA\/rF+avqxfmj6Nj2c\/rF+avqxfmr6Nj2c\/8OtqvvQwML\/8MDA\/OM0TvzjNEz8+zRM\/9DAwv\/Draj78MDA\/9DAwv\/Drar78MDA\/OM0TvzjNE78+zRM\/7wQ1P\/2z2yP3BDU\/leihPpXooSTq3HI\/leihvpXooSTq3HI\/7wQ1v\/2z2yP3BDU\/WgQHP4lbHb0lR1k\/o6qqJKOqqiQAAIA\/WgQHv4lbHT0lR1k\/leihJJXooT7q3HI\/\/bPbI+8ENT\/3BDU\/leihJJXoob7q3HI\/\/bPbI+8ENb\/3BDU\/iVsdvVoEBz8lR1k\/vRKEJL0ShCQAAIA\/iVsdPVoEB78lR1k\/gzCCJKOqqiQAAIA\/","colours":"","triangles":"BQAAAAAAAAABAAAAFAAAAAEAAAAQAAAAFQAAAAUAAAARAAAAFAAAAAYAAAARAAAABwAAAAIAAAADAAAADQAAAAgAAAAJAAAADwAAAAoAAAALAAAAAAAAAAUAAAAEAAAAAgAAAAcAAAAGAAAAFgAAAAkAAAASAAAAGgAAAAsAAAAdAAAAGQAAAAYAAAAdAAAACAAAAA0AAAAMAAAAFwAAAAkAAAAbAAAACgAAAA8AAAAOAAAAGQAAAAoAAAAcAAAAGAAAAAQAAAAbAAAAFgAAAA4AAAATAAAAHgAAABUAAAAcAAAAFwAAAAUAAAAVAAAAEAAAAAIAAAAGAAAAEwAAAA0AAAAJAAAAGwAAAAkAAAAIAAAAHAAAAAoAAAASAAAAEgAAAAoAAAAOAAAAHQAAAAsAAAAKAAAAGwAAAAQAAAAFAAAAHQAAAAYAAAAHAAAAHgAAABIAAAAJAAAAEQAAAAUAAAABAAAAFwAAABUAAAAeAAAAEAAAAAYAAAAUAAAAEwAAAAkAAAAWAAAAGwAAAAgAAAAYAAAAHAAAABIAAAAeAAAAEgAAAA4AAAAWAAAAHQAAAAoAAAAZAAAAGwAAAAUAAAAXAAAAHQAAAAcAAAAaAAAAHgAAAAkAAAAXAAAAEQAAAAEAAAAUAAAAHAAAABUAAAARAAAAHAAAABEAAAAGAAAAHAAAAAYAAAAZAAAA"}],"lines":[{"colour":[0.0,0.0,0.0],"dark":[0.0,0.0,0.0],"opacity":1.0,"ink":true,"mesh":true,"width":-1,"counts":[17],"points":"o6qqvvX\/f7+cqqo+9f9\/v\/X\/f7\/q\/38\/9f9\/v6Oqqr6cqqo+9f9\/vwAAAABvqqoj9f9\/v6Oqqj6cqqq+9f9\/v\/X\/fz\/q\/3+\/o6qqvvX\/fz+cqqq+AAAAAPX\/fz9vqqqjo6qqPvX\/fz+cqqo+9f9\/P\/X\/fz\/q\/38\/9f9\/P6Oqqj6cqqo+9f9\/PwAAAABvqqqj9f9\/P6Oqqr6cqqq+9f9\/P\/X\/f7\/q\/3+\/o6qqPvX\/f7+cqqq+AAAAAPX\/f79vqqojo6qqvvX\/f7+cqqo+"},{"colour":[0.2,0.2,0.2],"dark":[0.2,0.2,0.2],"opacity":1.0,"ink":true,"mesh":true,"width":-1,"counts":[8,8],"points":"9f9\/vwAAAABvqqojo6oqvwAAAAAljuM9o6qqvgAAAABKHEcjAAAAAAAAAAAljuM9jaqqIwAAAAAljuM9o6qqPgAAAABKHEejo6oqPwAAAAAljuM99f9\/PwAAAABvqqqjAAAAAPX\/f79vqqojAAAAAKOqKr8ljuM9AAAAAKOqqr5KHEcjAAAAAI2qqqMljuM9AAAAAAAAAAAljuM9AAAAAKOqqj5KHEejAAAAAKOqKj8ljuM9AAAAAPX\/fz9vqqqj"}],"dots":[],"solids":[]},"tex":"","text":"Graphics3D","messages":[],"seconds":1.81}
    """#.utf8)

    private static func floats(_ values: [Float]) -> String {
        values.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    private static func indices(_ values: [UInt32]) -> String {
        values.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    /// One triangle, one curve, two points and a sphere and an arrow, in a box from 0 to 2 each way.
    private func handMade(triangles: [UInt32] = [0, 1, 2]) -> JSONValue {
        let surface: JSONValue = .object([
            "colour": .array([0.2, 0.3, 0.6].map(JSONValue.number)), "dark": .array([0.6, 0.7, 1].map(JSONValue.number)), "opacity": .number(1),
            "points": .string(Self.floats([0, 0, 0, 2, 0, 0, 0, 2, 1])), "normals": .string(""), "colours": .string(""),
            "triangles": .string(Self.indices(triangles))])
        let lines: JSONValue = .object([
            "colour": .array([0, 0, 0].map(JSONValue.number)), "dark": .array([1, 1, 1].map(JSONValue.number)), "opacity": .number(1),
            "ink": .bool(true), "mesh": .bool(false), "width": .number(-1), "counts": .array([.number(3)]),
            "points": .string(Self.floats([0, 0, 0, 1, 1, 1, 2, 2, 2]))])
        let dots: JSONValue = .object([
            "colour": .array([0.8, 0.2, 0.2].map(JSONValue.number)), "dark": .array([1, 0.6, 0.5].map(JSONValue.number)),
            "ink": .bool(false), "size": .number(0.02), "points": .string(Self.floats([1, 1, 1, 0.5, 0.5, 0.5]))])
        let solids: JSONValue = .object([
            "colour": .array([0.2, 0.6, 0.3].map(JSONValue.number)), "dark": .array([0.5, 0.9, 0.6].map(JSONValue.number)),
            "opacity": .number(1), "head": .number(0.045),
            "shapes": .array([.object(["kind": .string("sphere"), "points": .array([1, 1, 1].map(JSONValue.number)), "radius": .number(0.3)]),
                              .object(["kind": .string("arrow"), "points": .array([0, 0, 0, 1, 1, 0].map(JSONValue.number)), "radius": .number(-1)]),
                              .object(["kind": .string("teapot"), "points": .array([])])])])
        return .object(["x": .array([.number(0), .number(2)]), "y": .array([.number(0), .number(2)]), "z": .array([.number(0), .number(2)]),
                        "ratios": .array([1, 1, 1].map(JSONValue.number)), "box": .bool(true), "axes": .bool(true),
                        "labels": .array([.string("x"), .string(""), .string("height")]),
                        "surfaces": .array([surface]), "lines": .array([lines]), "dots": .array([dots]), "solids": .array([solids])])
    }

    func testTheHostsModelIsReadWithItsSurfaceMeshBoxAndLabels() throws {
        let result = try WolframHost.parse(plot3D, status: 200)
        XCTAssertTrue(result.isPlot, "a plot, which can't go in the panel")
        XCTAssertNil(result.plot)
        XCTAssertNil(result.picture)
        let mesh = try XCTUnwrap(WolframMesh(data: try XCTUnwrap(result.model).json))
        XCTAssertEqual(mesh.x, -1...1)
        XCTAssertEqual(mesh.ratios, SIMD3(1, 1, 0.4))
        XCTAssertEqual(mesh.labels, ["x", "y", "z"])
        XCTAssertTrue(mesh.box)
        XCTAssertTrue(mesh.axes)
        XCTAssertEqual(mesh.surfaces.count, 1)
        let surface = mesh.surfaces[0]
        XCTAssertEqual(surface.triangles.count % 3, 0)
        XCTAssertGreaterThan(surface.triangles.count, 0)
        XCTAssertEqual(surface.normals.count, surface.points.count, "Wolfram's own normals")
        XCTAssertEqual(surface.colour.light.x, 0.184, accuracy: 0.01, "cobalt")
        XCTAssertEqual(surface.colour.dark.z, 1, accuracy: 0.01, "and its dark twin")
        // Corners Wolfram added where the mesh splits a polygon are interpolated, so they lie near the surface, not on it.
        XCTAssertTrue(surface.points.allSatisfy { abs($0.x) <= 1.0001 && abs($0.z - $0.x * $0.y) < 0.2 }, "on z = x y, its axes in order")
        XCTAssertGreaterThan(surface.points.filter { abs($0.z - $0.x * $0.y) < 1e-4 }.count, surface.points.count / 2)
        XCTAssertTrue(mesh.lines.contains { $0.mesh && $0.ink }, "its mesh, in ink")
    }

    func testAHandMadeModelKeepsEveryKindOfPartAndDropsWhatItDoesntKnow() throws {
        let mesh = try XCTUnwrap(WolframMesh(handMade()))
        XCTAssertEqual(mesh.surfaces[0].points.count, 3)
        XCTAssertEqual(mesh.lines[0].runs.map(\.count), [3])
        XCTAssertNil(mesh.lines[0].width, "-1 is Wolfram's default")
        XCTAssertEqual(mesh.dots[0].points.count, 2)
        XCTAssertEqual(mesh.solids[0].shapes.map(\.kind), [.sphere, .arrow], "a teapot isn't drawn")
        XCTAssertEqual(mesh.solids[0].shapes[0].radius, 0.3)
        XCTAssertNil(mesh.solids[0].shapes[1].radius)
        XCTAssertEqual(mesh.labels, ["x", "", "height"])
        XCTAssertFalse(mesh.spoken.isEmpty)
    }

    func testABrokenModelIsRefusedNotDrawnWrong() {
        XCTAssertNil(WolframMesh(handMade(triangles: [0, 1, 7])), "a corner that isn't there")
        XCTAssertNil(WolframMesh(handMade(triangles: [0, 1])), "half a triangle")
        let broken = #"{"ok":true,"tex":"","text":"Graphics3D","model":{"x":[0,1],"y":[0,1],"z":[0,1],"surfaces":[]}}"#
        XCTAssertThrowsError(try WolframHost.parse(Data(broken.utf8), status: 200), "nothing to draw is an error, not an empty plot")
    }

    func testAModelKeepsItsFileCodeAndViewThroughSaving() throws {
        let model = WolframModel(file: "m.json", code: "Plot3D[x y, {x, -1, 1}, {y, -1, 1}]", view: .init(azimuth: 30, elevation: 20))
        let item = PageItem(content: .model(model), center: CGPoint(x: 200, y: 200), size: WolframModel.defaultSize)
        let read = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(read.model, model)
        XCTAssertEqual(read.wolframCode, model.code, "it shows the Wolfram flag")
        XCTAssertTrue(read.isWolframPlot)
        XCTAssertFalse(ItemClipboard.canCopy(item), "its file belongs to its own notebook")
        XCTAssertTrue(ItemSelectionView.turnsApart(item))
        // One saved before a view was set is seen as Wolfram sees it first.
        var object = try XCTUnwrap(item.json.objectValue)
        object["view"] = nil
        XCTAssertEqual(PageItem(json: .object(object))?.model?.view, .standard)
    }

    func testTurningWrapsRoundAndStopsShortOfStraightDown() {
        let view = WolframModel.View(azimuth: 170, elevation: 80)
        let turned = view.dragged(dx: -50, dy: 100)
        XCTAssertEqual(turned.azimuth, -170, accuracy: 1e-9, "round past 180 to the other side")
        XCTAssertEqual(turned.elevation, WolframModel.View.steepest)
        XCTAssertEqual(simd_length(WolframModel.View.standard.eye), 1, accuracy: 1e-9)
        // Wolfram's ViewPoint {1.3, -2.4, 2}.
        let eye = WolframModel.View.standard.eye
        XCTAssertEqual(eye.y / eye.x, -2.4 / 1.3, accuracy: 0.01)
        XCTAssertEqual(eye.z / (eye.x * eye.x + eye.y * eye.y).squareRoot(), 2 / (1.3 * 1.3 + 2.4 * 2.4).squareRoot(), accuracy: 0.01)
    }

    func testTicksGoOnTheEdgesNearestTheEye() {
        let half = SIMD3<Float>(0.5, 0.5, 0.2)
        // In front, to the right and above: the floor's front and right edges, the upright edge at the left.
        XCTAssertEqual(ModelScene.tickSides(for: .standard, half: half), [-1, -1, 1, -1, -1])
        // From behind and below: the top's back and left edges.
        let behind = WolframModel.View(azimuth: 120, elevation: -30)
        let sides = ModelScene.tickSides(for: behind, half: half)
        XCTAssertEqual(Array(sides.prefix(3)), [1, 1, -1])
    }

    func testTheSceneSetsTheBoxInThePlotsProportionsWithZUp() throws {
        let mesh = try XCTUnwrap(WolframMesh(handMade()))
        let scene = ModelScene(mesh: mesh, view: .standard, onDark: false, aspect: 1)
        XCTAssertEqual(scene.placed(SIMD3(1, 1, 1)), SIMD3(0, 0, 0), "the middle of the ranges is the middle of the scene")
        XCTAssertEqual(scene.placed(SIMD3(2, 1, 1)), SIMD3(0.5, 0, 0))
        XCTAssertEqual(scene.placed(SIMD3(1, 1, 2)), SIMD3(0, 0.5, 0), "the plot's z is up")
        XCTAssertEqual(scene.placed(SIMD3(1, 2, 1)), SIMD3(0, 0, -0.5), "the plot's y goes back into the screen")
        let normals = ModelScene.smoothNormals(points: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)], triangles: [0, 1, 2])
        XCTAssertEqual(normals[0], SIMD3(0, 0, 1))
    }

    func testTubesHaveARingOfSidesForEachSegment() {
        let built = ModelScene.tubes([[SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(1, 1, 0)]], radius: 0.1, sides: 6)
        XCTAssertEqual(built.points.count, 2 * 2 * 6 * 3, "two segments, two rings of six")
        XCTAssertEqual(built.triangles.count, 2 * 6 * 2 * 3)
        XCTAssertEqual(built.normals.count, built.points.count)
    }

    func testTheModelIsRenderedClearAroundItAndDifferentlyOnDarkPaper() throws {
        let result = try WolframHost.parse(plot3D, status: 200)
        let mesh = try XCTUnwrap(WolframMesh(data: try XCTUnwrap(result.model).json))
        let size = CGSize(width: 320, height: 256)
        let light = try XCTUnwrap(ModelArt.render(mesh, view: .standard, onDark: false, pixels: size))
        XCTAssertEqual(light.width, 320)
        XCTAssertEqual(light.height, 256)
        let lightPixels = try XCTUnwrap(pixels(light)), darkPixels = try XCTUnwrap(pixels(try XCTUnwrap(ModelArt.render(mesh, view: .standard, onDark: true, pixels: size))))
        XCTAssertEqual(alpha(lightPixels, x: 2, y: 2, width: 320), 0, "the paper shows through")
        let drawn = stride(from: 3, to: lightPixels.count, by: 4).filter { lightPixels[$0] > 200 }.count
        XCTAssertGreaterThan(drawn, 320 * 256 / 10, "the surface fills a good part of it")
        XCTAssertNotEqual(lightPixels, darkPixels, "dark paper gets the dark twins and light ink")
        let turned = try XCTUnwrap(ModelArt.render(mesh, view: .init(azimuth: 30, elevation: 10), onDark: false, pixels: size))
        XCTAssertNotEqual(try XCTUnwrap(pixels(turned)), lightPixels, "turning it changes the picture")
    }

    func testItIsRenderedInStepsOfPixelsUpToALimit() {
        XCTAssertEqual(ModelArt.size(for: CGSize(width: 100, height: 50), pixelsPerPoint: 2), CGSize(width: 224, height: 128))
        let huge = ModelArt.size(for: CGSize(width: 2000, height: 1000), pixelsPerPoint: 3)
        XCTAssertLessThanOrEqual(max(huge.width, huge.height), ModelArt.largest)
    }

    func testTheModelIsToldItCanPlot3D() {
        XCTAssertFalse(DeepThinker.wolframBrief.contains("can't be shown yet"))
        XCTAssertTrue(DeepThinker.wolframBrief.contains("Plot3D"))
        XCTAssertFalse(TutorSession.wolframInstructions.contains("3D plots can't be shown yet"))
    }

    private func pixels(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let context = CGContext(data: &data, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return data
    }

    private func alpha(_ pixels: [UInt8], x: Int, y: Int, width: Int) -> UInt8 { pixels[(y * width + x) * 4 + 3] }
}
