import XCTest
@testable import Manicule

@MainActor
final class MathAssumptionsTests: XCTestCase {
    private let paper = PageDefaults(template: .narrowRuled, paperColor: .white, pageSize: .letter)

    private func makeDocument() async throws -> NotebookDocument {
        let root = temporaryRoot(self)
        let manifest = NotebookManifest(title: "Physics", defaults: paper, pages: [paper.newPage()])
        try await NotebookPackage(root: root, id: manifest.id).create(manifest)
        let document = try await NotebookDocument.open(manifest.id, root: root)
        document.saveDelay = .milliseconds(20)
        return document
    }

    func testManifestAndPageRoundTripPreservingUnknownEntries() throws {
        var manifest = NotebookManifest(title: "QFT", defaults: paper, pages: [paper.newPage()])
        let nbAssump = [
            MathAssumption(label: "m > 0", wolfram: "m > 0"),
            MathAssumption(label: "n \\in \\mathbb{Z}", wolfram: "Element[n, Integers]", enabled: false),
        ]
        manifest.assumptions = nbAssump
        manifest.pages[0].assumptions = [MathAssumption(label: "\\Lambda > 0", wolfram: "\\[CapitalLambda] > 0")]

        // Simulate an unreadable entry from a newer app version.
        if case .array(var rawArr)? = manifest.pages[0].extra["assumptions"] {
            rawArr.append(.object(["future": .bool(true)]))
            manifest.pages[0].extra["assumptions"] = .array(rawArr)
        }

        let data = try ManifestCodec.encode(manifest)
        let decoded = try ManifestCodec.decode(data, fallbackID: manifest.id).manifest

        XCTAssertEqual(decoded.assumptions, nbAssump)
        XCTAssertEqual(decoded.pages[0].assumptions.map(\.wolfram), ["\\[CapitalLambda] > 0"])
        XCTAssertEqual(decoded.pages[0].extra["assumptions"]?.arrayValue?.count, 2, "unknown entry stays untouched")

        // Clearing assumptions removes the array when only known entries exist, or keeps unknown entries.
        var page = decoded.pages[0]
        page.assumptions = []
        XCTAssertEqual(page.extra["assumptions"]?.arrayValue?.count, 1)

        var plainPage = paper.newPage()
        plainPage.assumptions = [MathAssumption(label: "x > 0", wolfram: "x > 0")]
        plainPage.assumptions = []
        XCTAssertNil(plainPage.extra["assumptions"])
    }

    func testSymbolPredicateAndFreeformParsing() {
        let built = MathAssumptions.build(symbols: "m, omega, Lambda, k_E", predicate: .positive)
        XCTAssertEqual(built.map(\.label), ["m > 0", "\\omega > 0", "\\Lambda > 0", "k_{E} > 0"])
        XCTAssertEqual(built.map(\.wolfram), ["m > 0", "\\[Omega] > 0", "\\[CapitalLambda] > 0", "Subscript[k, \"E\"] > 0"])

        let ineq = MathAssumptions.fromFreeform("0 < x < 1")
        XCTAssertEqual(ineq?.label, "0 < x < 1")
        XCTAssertEqual(ineq?.wolfram, "0 < x < 1")

        let unicode = MathAssumptions.fromFreeform("ω ≥ 0")
        XCTAssertEqual(unicode?.label, "\\omega \\ge 0")
        XCTAssertEqual(unicode?.wolfram, "\\[Omega] >= 0")

        let local = MathAssumptions.parseLocal("Let m, ω > 0; n ∈ ℤ\na ≠ 0")
        XCTAssertEqual(local.map(\.wolfram), ["m > 0", "\\[Omega] > 0", "Element[n, Integers]", "a != 0"])

        let latexWrapped = MathAssumptions.parseLocal("\\text{Let } m, \\omega > 0 ; n \\in \\mathbb{Z}")
        XCTAssertEqual(latexWrapped.map(\.wolfram), ["m > 0", "\\[Omega] > 0", "Element[n, Integers]"])
        XCTAssertEqual(
            MathAssumptions.parseLocalStrict("\\text{Let } m, \\omega > 0 ; n \\in \\mathbb{Z}")?.map(\.wolfram),
            ["m > 0", "\\[Omega] > 0", "Element[n, Integers]"]
        )

        let multiLine = MathAssumptions.parseLocal("\\text{Assume } x, y \\ge 0 \\\\ \\text{and } k_E \\in \\mathbb{R}_{>0}")
        XCTAssertEqual(multiLine.map(\.wolfram), ["x >= 0", "y >= 0", "Subscript[k, \"E\"] > 0"])

        XCTAssertNil(MathAssumptions.parseLocalStrict("foo bar, \\omega > 0"),
                     "strict parser must not silently drop unrecognized tokens")
        XCTAssertEqual(MathAssumptions.fromFreeform("0 < \\omega < 1")?.wolfram, "0 < \\[Omega] < 1")
    }

    func testEffectiveDeduplicationAndCopyWrapper() {
        let nb = [
            MathAssumption(label: "m > 0", wolfram: "m > 0"),
            MathAssumption(label: "k > 0", wolfram: "k > 0", enabled: false),
        ]
        let pg = [
            MathAssumption(label: "m > 0", wolfram: "m  >  0"),
            MathAssumption(label: "n \\in \\mathbb{N}", wolfram: "Element[n, PositiveIntegers]"),
        ]
        let eff = MathAssumptions.effective(notebook: nb, page: pg)
        XCTAssertEqual(eff.map(\.wolfram), ["m > 0", "Element[n, PositiveIntegers]"])

        let wrapped = MathAssumptions.wrappedForCopy(code: "Integrate[Exp[-m x^2], {x, -Infinity, Infinity}]", assumptions: eff)
        XCTAssertEqual(wrapped, "Assuming[{m > 0, Element[n, PositiveIntegers]}, Integrate[Exp[-m x^2], {x, -Infinity, Infinity}]]")

        let already = "Assuming[a > 0, Sqrt[a^2]]"
        XCTAssertEqual(MathAssumptions.wrappedForCopy(code: already, assumptions: eff), already)
    }

    func testDocumentAssumptionsUndoAndRedo() async throws {
        let doc = try await makeDocument()
        doc.undoManager.groupsByEvent = false
        let pageID = doc.pages[0].id

        doc.undoManager.beginUndoGrouping()
        doc.setNotebookAssumptions([MathAssumption(label: "m > 0", wolfram: "m > 0")])
        doc.undoManager.endUndoGrouping()

        doc.undoManager.beginUndoGrouping()
        doc.setPageAssumptions([MathAssumption(label: "x \\in \\mathbb{R}", wolfram: "Element[x, Reals]")], forPage: pageID)
        doc.undoManager.endUndoGrouping()

        XCTAssertEqual(doc.effectiveAssumptions(forPage: pageID).count, 2)

        doc.undoManager.undo()
        XCTAssertEqual(doc.effectiveAssumptions(forPage: pageID).map(\.wolfram), ["m > 0"])

        doc.undoManager.undo()
        XCTAssertTrue(doc.effectiveAssumptions(forPage: pageID).isEmpty)

        doc.undoManager.redo()
        doc.undoManager.redo()
        XCTAssertEqual(doc.effectiveAssumptions(forPage: pageID).count, 2)
    }
}
