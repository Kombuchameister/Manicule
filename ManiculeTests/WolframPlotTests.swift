import XCTest
@testable import Manicule

/// Plots the Wolfram Engine computes and the app draws as its own graphs.
@MainActor
final class WolframPlotTests: XCTestCase {
    /// As the host answers for ContourPlot[{x^2 + y^2 == 1, y == x}, …]: two curves, the first in two pieces.
    private let answer = Data(#"""
    {"ok":true,"tex":"","text":"Graphics","messages":[],"seconds":0.4,
     "plot":{"curves":[{"segments":[[0,1,1,0,0,-1],[-1,0,0,1]],"dots":[]},{"segments":[[-2,-2,2,2]],"dots":[0.5,0.5]}],
             "x":[-2,2],"y":[-2.5,2.5],"aspect":1.0}}
    """#.utf8)

    func testAPlotIsReadAsCurvesOfPointsWithItsRanges() throws {
        let result = try WolframHost.parse(answer, status: 200)
        XCTAssertEqual(result.tex, "")
        let plot = try XCTUnwrap(result.plot)
        XCTAssertEqual(plot.curves.count, 2)
        XCTAssertEqual(plot.curves[0].segments.map(\.count), [3, 2], "broken where Wolfram broke it")
        XCTAssertEqual(plot.curves[0].segments[0][1], CGPoint(x: 1, y: 0))
        XCTAssertEqual(plot.curves[1].dots, [CGPoint(x: 0.5, y: 0.5)])
        XCTAssertEqual(plot.x, -2...2)
        XCTAssertEqual(plot.y, -2.5...2.5)
        XCTAssertEqual(plot.aspect, 1)
    }

    func testAPlotThatCantBeReadIsAnErrorNotAnEmptyResult() {
        let empty = Data(#"{"ok":true,"tex":"","text":"Graphics","plot":{"curves":[],"x":[0,1],"y":[0,1],"aspect":1}}"#.utf8)
        XCTAssertThrowsError(try WolframHost.parse(empty, status: 200))
        let backwards = Data(#"{"ok":true,"tex":"","text":"Graphics","plot":{"curves":[{"segments":[[0,0,1,1]]}],"x":[1,0],"y":[0,1],"aspect":1}}"#.utf8)
        XCTAssertThrowsError(try WolframHost.parse(backwards, status: 200))
        // A formula has no plot.
        XCTAssertNil(try WolframHost.parse(Data(#"{"ok":true,"tex":"x","text":"x"}"#.utf8), status: 200).plot)
    }

    func testAWolframGraphKeepsItsPointsNamesAndCodeThroughSaving() throws {
        let plot = try XCTUnwrap(WolframHost.parse(answer, status: 200).plot)
        let code = "ContourPlot[{x^2 + y^2 == 1, y == x}, {x, -2, 2}, {y, -2, 2}]"
        let graph = FunctionGraph(wolfram: plot, labels: ["x² + y² = 1"], code: code)
        XCTAssertEqual(graph.curves.map(\.expression), ["x² + y² = 1", ""], "a curve the model didn't name has no name")
        XCTAssertEqual(graph.curves.map(\.tint), [.cobalt, .tomato])
        XCTAssertEqual(graph.fixedYRange, -2.5...2.5, "Wolfram's ranges are kept")
        XCTAssertTrue(graph.plottable.isEmpty, "the names aren't parsed as functions of x")
        XCTAssertEqual(graph.sampled.count, 2)
        XCTAssertTrue(graph.isDrawable)

        let item = PageItem(content: .graph(graph), center: CGPoint(x: 200, y: 200), size: FunctionGraph.size(aspect: plot.aspect))
        XCTAssertEqual(item.wolframCode, code, "the graph shows the Wolfram flag")
        let read = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(read.graph, graph)
        XCTAssertEqual(read.graph?.curves[1].samples?.dots, [0.5, 0.5])
        XCTAssertEqual(read.wolframCode, code)

        let typed = PageItem(content: .graph(FunctionGraph(expressions: ["x^2"])), center: .zero, size: FunctionGraph.defaultSize)
        XCTAssertNil(typed.json["wolfram"], "a graph of typed functions is saved as before")
        XCTAssertNil(typed.wolframCode)
    }

    func testAFittedYRangeTakesInWolframsPoints() throws {
        var graph = FunctionGraph(wolfram: try XCTUnwrap(WolframHost.parse(answer, status: 200).plot), labels: [], code: "c")
        graph.yMin = nil
        graph.yMax = nil
        XCTAssertLessThanOrEqual(graph.yRange.lowerBound, -2)
        XCTAssertGreaterThanOrEqual(graph.yRange.upperBound, 2)
    }

    func testAWolframCurveIsDrawnInItsPiecesAndItsDots() throws {
        let graph = FunctionGraph(wolfram: try XCTUnwrap(WolframHost.parse(answer, status: 200).plot), labels: [], code: "c")
        let samples = try XCTUnwrap(graph.curves[0].samples)
        let path = GraphArt.path(of: samples, xs: -2...2, ys: -2...2, plot: CGRect(x: 0, y: 0, width: 100, height: 100))
        var moves = 0, lines = 0
        path.applyWithBlock { element in
            if element.pointee.type == .moveToPoint { moves += 1 }
            if element.pointee.type == .addLineToPoint { lines += 1 }
        }
        XCTAssertEqual(moves, 2)
        XCTAssertEqual(lines, 3)
        // A point far off the plot is drawn just beyond its edge.
        XCTAssertEqual(GraphArt.place(0, 1e300, xs: -1...1, ys: -1...1, plot: CGRect(x: 0, y: 0, width: 100, height: 100)).y, -200)

        let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 320)).image { context in
            GraphArt.draw(graph, in: context.cgContext, rect: CGRect(x: 0, y: 0, width: 320, height: 320), onDark: false)
        }
        XCTAssertEqual(image.size.width, 320)
    }

    func testAPlotIsPlacedAboutAsWolframShapedIt() {
        XCTAssertEqual(FunctionGraph.size(aspect: 1), CGSize(width: 320, height: 320))
        XCTAssertEqual(FunctionGraph.size(aspect: 0.618).height, 198)
        XCTAssertEqual(FunctionGraph.size(aspect: 0.05).height, 160, "not a sliver")
        XCTAssertEqual(FunctionGraph.size(aspect: 20).height, 448, "not a tower")
    }

    func testThePlotsCurveNamesAreReadFromTheThinkersAnswer() {
        let answer = #"{"code": "PolarPlot[1 + Cos[t], {t, 0, 2 Pi}]", "labels": [" r = 1 + cos θ "]}"#
        XCTAssertEqual(DeepThinker.wolframAnswer(in: answer),
                       .plan(DeepThinker.WolframPlan(code: "PolarPlot[1 + Cos[t], {t, 0, 2 Pi}]", labels: ["r = 1 + cos θ"])))
        XCTAssertTrue(DeepThinker.wolframBrief.contains("labels"))
        XCTAssertFalse(DeepThinker.wolframBrief.contains("no plots"))
    }

    func testARerunKeepsColoursNamesAndTheUsersOwnFunctions() throws {
        let plot = try XCTUnwrap(WolframHost.parse(answer, status: 200).plot)
        var graph = FunctionGraph(wolfram: plot, labels: ["circle", "line"], code: "old")
        graph.curves[0].tint = .plum
        graph.showsGrid = false
        graph.curves.append(FunctionGraph.Curve(expression: "x/2", tint: .moss))

        let rerun = graph.replotted(plot, labels: nil, code: "new")
        XCTAssertEqual(rerun.wolframCode, "new")
        XCTAssertEqual(rerun.curves.map(\.expression), ["circle", "line", "x/2"], "the typed function stays, after Wolfram's")
        XCTAssertEqual(rerun.curves.map(\.tint), [.plum, .tomato, .moss])
        XCTAssertNil(rerun.curves[2].samples)
        XCTAssertFalse(rerun.showsGrid)
        XCTAssertEqual(rerun.plottable.map(\.curve.expression), ["x/2"])

        XCTAssertEqual(graph.replotted(plot, labels: ["a", "b"], code: "c").curves.prefix(2).map(\.expression), ["a", "b"],
                       "new names from the model replace the old ones")
        // A typed function whose colour a Wolfram curve now has takes a free one.
        graph.curves[2].tint = .tomato
        XCTAssertNotEqual(graph.replotted(plot, labels: nil, code: "c").curves[2].tint, .tomato)
    }

    func testTheWolframFlagIsLargeEnoughToSeeAndTap() {
        XCTAssertGreaterThanOrEqual(WolframFlagArt.side, 22)
        let flag = WolframFlagArt.rect(itemSize: CGSize(width: 320, height: 240))
        XCTAssertGreaterThan(flag.minX, 320, "outside the item, beside its top right corner")
        XCTAssertEqual(flag.minY, 0)
    }

    /// A one-page PDF `width` by `height`, as the host sends.
    private func pdf(width: CGFloat, height: CGFloat) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: width, height: height)).pdfData { context in
            context.beginPage()
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 10, y: 10, width: 20, height: 20))
        }
    }

    func testAPictureIsReadAsTwoPDFs() throws {
        let light = pdf(width: 360, height: 180), dark = pdf(width: 360, height: 180)
        let body = #"{"ok":true,"tex":"","text":"Graphics","picture":{"light":""# + light.base64EncodedString()
            + #"","dark":""# + dark.base64EncodedString() + #""}}"#
        let result = try WolframHost.parse(Data(body.utf8), status: 200)
        let picture = try XCTUnwrap(result.picture)
        XCTAssertEqual(picture.light, light)
        XCTAssertEqual(picture.aspect, 0.5, accuracy: 0.001)
        XCTAssertNil(result.plot)

        let broken = #"{"ok":true,"tex":"","text":"Graphics","picture":{"light":"bm90IGEgcGRm","dark":"bm90IGEgcGRm"}}"#
        XCTAssertThrowsError(try WolframHost.parse(Data(broken.utf8), status: 200), "something that isn't a PDF is refused")
    }

    func testAFigureKeepsItsFilesAndCodeThroughSaving() throws {
        let figure = WolframFigure(light: "a.pdf", dark: "b.pdf", code: "StreamPlot[{-y, x}, {x, -2, 2}, {y, -2, 2}]")
        let item = PageItem(content: .figure(figure), center: CGPoint(x: 200, y: 200), size: CGSize(width: 320, height: 320))
        let read = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(read.figure, figure)
        XCTAssertEqual(read.wolframCode, figure.code, "it shows the Wolfram flag")
        XCTAssertTrue(read.isWolframPlot, "its code window has no left side")
        XCTAssertEqual(figure.file(onDark: true), "b.pdf")
        XCTAssertFalse(ItemClipboard.canCopy(item), "its files belong to its own notebook")
        XCTAssertTrue(ItemSelectionView.turnsApart(item), "its labels don't tip as it grows")
    }

    func testAFigureIsDrawnInItsOwnProportions() throws {
        let page = try XCTUnwrap(FigureArt.page(pdf(width: 200, height: 100)))
        XCTAssertEqual(FigureArt.frame(of: page, in: CGRect(x: 0, y: 0, width: 300, height: 300)), CGRect(x: 0, y: 75, width: 300, height: 150))
        XCTAssertEqual(FigureArt.frame(of: page, in: CGRect(x: 0, y: 0, width: 400, height: 100)), CGRect(x: 100, y: 0, width: 200, height: 100))

        let url = FileManager.default.temporaryDirectory.appending(path: "figure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        try pdf(width: 100, height: 100).write(to: url.appending(path: "light.pdf"))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { context in
            FigureArt.draw(WolframFigure(light: "light.pdf", dark: "missing.pdf", code: "c"), assets: url, in: context.cgContext,
                           rect: CGRect(x: 0, y: 0, width: 100, height: 100), onDark: false)
        }
        let pixel = try XCTUnwrap(image.cgImage?.dataProvider?.data as Data?)
        XCTAssertFalse(pixel.isEmpty)
    }

    func testTheAppSendsItsColoursAndTellsTheModelToUseThem() throws {
        let style = WolframHost.style
        XCTAssertEqual(style["ink"]?.arrayValue?.count, 2)
        let palette = try XCTUnwrap(style["palette"]?.arrayValue)
        XCTAssertEqual(palette.count, WolframHost.palette.count)
        XCTAssertEqual(palette.first?.arrayValue?.compactMap(\.stringValue), ["#2f4da0", "#a6bbff"], "cobalt, light then dark")
        XCTAssertTrue(DeepThinker.wolframBrief.contains("RGBColor[\"#2f4da0\"]"))
        XCTAssertTrue(TutorSession.wolframInstructions.contains("vector-field"))
    }

    func testTheAssistantIsToldWhichGraphsGoToWolfram() {
        XCTAssertTrue(TutorSession.wolframInstructions.contains("plot_graph can't draw"))
    }

    /// On 2026-12-10 the voice model said "I will calculate and plot the vector field" and ended its turn without
    /// calling run_wolfram, then blamed the wait on 3D plots taking time. It is told to call first, and to own up.
    func testTheAssistantIsToldToCallWolframInTheTurnItPromisesIt() {
        let instructions = TutorSession.wolframInstructions
        XCTAssertTrue(instructions.contains("Call run_wolfram as soon as you know what to ask for, in the same turn"))
        XCTAssertTrue(instructions.contains("unless you have called the tool for it in that turn"))
        XCTAssertTrue(instructions.contains("tell the user plainly that you didn't start it"))
        XCTAssertFalse(instructions.contains("so say in a few words that you're on it"), "no longer told to speak first")
    }
}
