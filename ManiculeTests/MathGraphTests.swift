import XCTest
@testable import Manicule

final class MathGraphTests: XCTestCase {
    private func value(_ text: String, at x: Double) throws -> Double {
        try MathExpression(text)(x)
    }

    func testFunctionsReadAsWrittenOnPaper() throws {
        XCTAssertEqual(try value("x^2 - 4", at: 3), 5)
        XCTAssertEqual(try value("2x + 1", at: 2), 5)
        XCTAssertEqual(try value("-x^2", at: 3), -9)
        XCTAssertEqual(try value("2^3^2", at: 0), 512)
        XCTAssertEqual(try value("3(x+1)(x-1)", at: 2), 9)
        XCTAssertEqual(try value("|x| - 1", at: -3), 2)
        XCTAssertEqual(try value("sqrt(x)", at: 9), 3)
        XCTAssertEqual(try value("x²", at: 4), 16)
        XCTAssertEqual(try value("1e-3 x", at: 1000), 1, accuracy: 1e-12)
        XCTAssertEqual(try value("2e", at: 0), 2 * M_E, accuracy: 1e-12)
        XCTAssertEqual(try value("2pi x", at: 1), 2 * .pi, accuracy: 1e-12)
        XCTAssertEqual(try value("sin 2x", at: 0.25), sin(0.5), accuracy: 1e-12)
        XCTAssertEqual(try value("sin x cos x", at: 0.3), sin(0.3) * cos(0.3), accuracy: 1e-12)
        XCTAssertEqual(try value("sin^2(x)", at: 0.4), pow(sin(0.4), 2), accuracy: 1e-12)
        XCTAssertEqual(try value("xsinx", at: 2), 2 * sin(2), accuracy: 1e-12)
        XCTAssertEqual(try value("ln x", at: M_E), 1, accuracy: 1e-12)
        XCTAssertEqual(try value("x^(1/3)", at: -8), -2, accuracy: 1e-9)
    }

    func testANamedFunctionOrAnEquationInYKeepsItsRightSide() throws {
        XCTAssertEqual(try value("f(x) = x^2 - 4", at: 2), 0)
        XCTAssertEqual(try value("y = 3x", at: 2), 6)
        XCTAssertEqual(try value("x - 2 = y", at: 5), 3)
        XCTAssertEqual(MathExpression.name(in: "g(x) = x - 2"), "g")
        XCTAssertNil(MathExpression.name(in: "y = x"))
    }

    func testWhatIsNotAFunctionOfXIsRefused() {
        XCTAssertThrowsError(try MathExpression("x + q"))
        XCTAssertThrowsError(try MathExpression("(x + 1"))
        XCTAssertThrowsError(try MathExpression(""))
        XCTAssertThrowsError(try MathExpression("x +"))
    }

    func testTeXBecomesSomethingThatPlots() throws {
        let plain = MathExpression.plain(fromTeX: "\\frac{1}{2}x^{2} - \\sqrt{x} + \\left|x\\right|")
        let function = try MathExpression(plain)
        XCTAssertEqual(function(4), 0.5 * 16 - 2 + 4, accuracy: 1e-12)
        XCTAssertEqual(try MathExpression(MathExpression.plain(fromTeX: "\\sqrt[3]{x}"))(27), 3, accuracy: 1e-9)
        XCTAssertEqual(try MathExpression(MathExpression.plain(fromTeX: "e^{-x}\\cdot\\sin(\\pi x)"))(0.5), exp(-0.5), accuracy: 1e-12)
        XCTAssertEqual(try MathExpression(MathExpression.plain(fromTeX: "\\log_{10} x"))(100), 2, accuracy: 1e-12)
    }

    func testTheFunctionsInAReadingAreFoundLineByLine() {
        let found = MathExpression.functions(in: "f(x) = x^{2} - 4\ng(x) = x - 2\nx^2 + y^2 = 1\nx = 3")
        XCTAssertEqual(found, ["f(x) = x^(2) - 4", "g(x) = x - 2"])
        XCTAssertEqual(MathExpression.functions(in: "The line $y = 2x + 1$ and $$\\frac{1}{x}$$"), ["2x + 1", "((1)/(x))"])
    }

    func testAGraphFitsItsYRangeToTheCurvesAndIgnoresPoles() {
        let parabola = FunctionGraph(expressions: ["x^2 - 4"])
        let range = parabola.yRange
        XCTAssertLessThan(range.lowerBound, -4)
        XCTAssertGreaterThan(range.upperBound, 20)
        let tangent = FunctionGraph(expressions: ["tan x"]).yRange
        XCTAssertLessThan(tangent.upperBound - tangent.lowerBound, 200, "the poles don't stretch the view")
        var fixed = parabola
        fixed.yMin = -1
        fixed.yMax = 1
        XCTAssertEqual(fixed.yRange, -1...1)
    }

    func testTicksAreRoundNumbers() {
        XCTAssertEqual(FunctionGraph.tickStep(span: 10), 2)
        XCTAssertEqual(FunctionGraph.tickStep(span: 1), 0.2, accuracy: 1e-12)
        XCTAssertEqual(FunctionGraph.ticks(in: -5...5, step: 2), [-4, -2, 0, 2, 4])
        XCTAssertEqual(FunctionGraph.label(-2, step: 2), "−2")
        XCTAssertEqual(FunctionGraph.label(0.5, step: 0.5), "0.5")
    }

    func testAGraphIsStoredOnItsPageAndReadBack() throws {
        var graph = FunctionGraph(expressions: ["x^2 - 4", "x - 2"], xMin: -3, xMax: 4)
        graph.yMin = -5
        graph.yMax = 5
        graph.showsGrid = false
        let item = PageItem(content: .graph(graph), center: CGPoint(x: 100, y: 100), size: FunctionGraph.defaultSize)
        let read = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(read.graph, graph)
        XCTAssertEqual(read.graph?.curves.map(\.tint), [.cobalt, .tomato])
        XCTAssertEqual(read.graph?.showsGrid, false)
    }

    func testACurveBreaksAtAPoleInsteadOfJoiningAcrossIt() throws {
        let function = try MathExpression("1/x")
        let path = GraphArt.path(of: function, xs: -1...1, ys: -5...5, plot: CGRect(x: 0, y: 0, width: 200, height: 200), samples: 201)
        var moves = 0
        path.applyWithBlock { if $0.pointee.type == .moveToPoint { moves += 1 } }
        XCTAssertGreaterThanOrEqual(moves, 2)
    }

    func testAReadingIsTakenFromTheModelsJSONOrItsBareTeX() {
        let reply = "```json\n{\"latex\": \"f(x) = x^{2} - 4\", \"functions\": [\"f(x) = x^2 - 4\", \"not a function of q\"]}\n```"
        let reading = InkMath.parse(reply, model: "Test")
        XCTAssertEqual(reading.latex, "f(x) = x^{2} - 4")
        XCTAssertEqual(reading.functions, ["f(x) = x^2 - 4"])
        let bare = InkMath.parse("$$y = 2x$$", model: "Test")
        XCTAssertEqual(bare.latex, "y = 2x")
        XCTAssertEqual(bare.functions, ["2x"])
        XCTAssertEqual(InkMath.boxText("a = b\n\nc = d"), "$$a = b$$\n$$c = d$$")
    }
}
