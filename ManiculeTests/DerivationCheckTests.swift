import XCTest
import PencilKit
@testable import Manicule

@MainActor
final class DerivationCheckTests: XCTestCase {
    private func stroke(from a: CGPoint, to b: CGPoint, at date: Date = Date(timeIntervalSinceReferenceDate: 1000)) -> PKStroke {
        let pts = [
            PKStrokePoint(location: a, timeOffset: 0, size: CGSize(width: 2, height: 2), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
            PKStrokePoint(location: b, timeOffset: 0.1, size: CGSize(width: 2, height: 2), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2),
        ]
        return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: pts, creationDate: date))
    }

    func testCheckItemJSONRoundTrip() throws {
        let check = DerivationCheck(
            equations: ["(a+b)^2", "a^2 + 2ab + b^2"],
            steps: [
                DerivationCheck.Step(
                    index: 1,
                    fromTeX: "(a+b)^2",
                    toTeX: "a^2 + 2ab + b^2",
                    operation: "expansion",
                    verdict: .verified,
                    note: "",
                    wolframCode: "FullSimplify[((a + b)^2) == (a^2 + 2 a b + b^2)]"
                ),
            ],
            assumptions: [MathAssumption(label: "a \\in \\mathbb{R}", wolfram: "Element[a, Reals]")],
            inkRegion: CGRect(x: 40, y: 80, width: 240, height: 110),
            inkFingerprint: "deadbeef",
            checkedAt: Date(timeIntervalSinceReferenceDate: 123456),
            wolframModel: "Gemini · gemini-2.5-flash"
        )
        let item = PageItem(content: .check(check), center: CGPoint(x: 340, y: 100), size: CheckBadgeArt.size(for: check))
        let decoded = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(decoded.check, check)
        XCTAssertEqual(decoded.check?.wolframModel, "Gemini · gemini-2.5-flash")
        XCTAssertEqual(decoded.check?.overall, .verified)
        XCTAssertEqual(decoded.check?.badgeTitle, "Verified")

        // Legacy JSON without wolframModel still decodes cleanly.
        var legacyJSON = item.json
        if case .object(var obj) = legacyJSON {
            obj["wolframModel"] = nil
            legacyJSON = .object(obj)
        }
        let legacyDecoded = try XCTUnwrap(PageItem(json: legacyJSON))
        XCTAssertNil(legacyDecoded.check?.wolframModel)
    }

    func testFingerprintDetectsEditsInsideRegionOnly() {
        let region = CGRect(x: 50, y: 50, width: 150, height: 80)
        let inside1 = stroke(from: CGPoint(x: 60, y: 70), to: CGPoint(x: 160, y: 70), at: Date(timeIntervalSinceReferenceDate: 10))
        let outside = stroke(from: CGPoint(x: 300, y: 300), to: CGPoint(x: 400, y: 300), at: Date(timeIntervalSinceReferenceDate: 20))
        let inside2 = stroke(from: CGPoint(x: 60, y: 100), to: CGPoint(x: 140, y: 100), at: Date(timeIntervalSinceReferenceDate: 30))

        let base = PKDrawing(strokes: [inside1])
        let fpBase = DerivationCheck.fingerprint(of: base, in: region)

        let withUnrelated = PKDrawing(strokes: [inside1, outside])
        XCTAssertEqual(DerivationCheck.fingerprint(of: withUnrelated, in: region), fpBase,
                       "ink outside the checked region must not mark the check stale")

        let withEditedInside = PKDrawing(strokes: [inside1, outside, inside2])
        XCTAssertNotEqual(DerivationCheck.fingerprint(of: withEditedInside, in: region), fpBase)
    }

    func testBatchVerificationCodeUsesNoBlockedSymbolsAndParsesAllVerdicts() {
        let planned = [
            MathCheckService.PlannedStep(index: 1, fromTeX: "(x+1)^2", toTeX: "x^2+2x+1", operation: "expand",
                                         lhsWL: "(x+1)^2", rhsWL: "x^2+2x+1", predicateWL: nil, isApproximation: false, note: ""),
            MathCheckService.PlannedStep(index: 2, fromTeX: "(x+1)^2", toTeX: "x^2+1", operation: "expand",
                                         lhsWL: "(x+1)^2", rhsWL: "x^2+1", predicateWL: nil, isApproximation: false, note: ""),
            MathCheckService.PlannedStep(index: 3, fromTeX: "f", toTeX: "g", operation: "identity",
                                         lhsWL: "Sin[x]^2+Cos[x]^2", rhsWL: "1", predicateWL: nil, isApproximation: false, note: ""),
            MathCheckService.PlannedStep(index: 4, fromTeX: "\\sin x", toTeX: "x", operation: "small angle",
                                         lhsWL: "Sin[x]", rhsWL: "x", predicateWL: nil, isApproximation: true, note: "O(x^3) dropped"),
            MathCheckService.PlannedStep(index: 5, fromTeX: "A", toTeX: "B", operation: "claim",
                                         lhsWL: nil, rhsWL: nil, predicateWL: nil, isApproximation: false, note: ""),
        ]
        let code = MathCheckService.buildBatchVerificationCode(steps: planned, assumptions: [MathAssumption(label: "x > 0", wolfram: "x > 0")])
        for forbidden in ["ToExpression", "Symbol", "Context", "Import", "Export", "Attributes"] {
            XCTAssertFalse(code.contains(forbidden), "generated WL must not contain blocked symbol \(forbidden)")
        }

        let output = """
        STEP|1|VERIFIED
        STEP|2|COUNTEREXAMPLE:x -> 1.5|6.25|3.25
        STEP|3|NUMERIC_OK:8
        STEP|4|INCONCLUSIVE
        STEP|5|INCONCLUSIVE
        """
        let steps = MathCheckService.parseVerificationOutput(output, planned: planned)
        XCTAssertEqual(steps.map(\.verdict), [.verified, .inconsistent, .numericallyConsistent, .warning, .inconclusive])
        XCTAssertTrue(steps[1].note.contains("6.25"))
        XCTAssertTrue(steps[2].note.contains("8"))

        let check = DerivationCheck(equations: [], steps: steps, assumptions: [], inkRegion: .zero, inkFingerprint: "x", checkedAt: .now)
        XCTAssertEqual(check.overall, .inconsistent)
        XCTAssertEqual(check.firstIssueStep, 2)
        XCTAssertEqual(check.badgeTitle, "Step 2 ✗")
    }

    func testWolframPlanAndResultConditionParsing() throws {
        let json = """
        {"code": "Integrate[Exp[-a x^2], {x, -Infinity, Infinity}]", "lhs": "\\\\int_{-\\\\infty}^{\\\\infty} e^{-a x^2} dx",
         "assumptions": [{"label": "a > 0", "wolfram": "a > 0"}]}
        """
        guard case .plan(let plan) = DeepThinker.wolframAnswer(in: json) else {
            return XCTFail("expected plan")
        }
        XCTAssertEqual(plan.assumptions.map(\.wolfram), ["a > 0"])

        let payload = Data(#"""
        {"ok":true,"tex":"\\frac{\\sqrt{\\pi}}{\\sqrt{a}}","text":"ConditionalExpression[Sqrt[Pi]/Sqrt[a], Re[a] > 0]",
         "messages":[],"seconds":0.2,"condition":{"label":"\\text{Re}(a)>0","wolfram":"Re[a] > 0"}}
        """#.utf8)
        let res = try WolframHost.parse(payload, status: 200)
        XCTAssertEqual(res.condition?.wolfram, "Re[a] > 0")
    }

    func testPageItemWolframAssumptionsRoundTripAndUnstatedConditions() throws {
        var box = TextBox(string: "$$m$$")
        box.wolframCode = "FullSimplify[Sqrt[m^2]]"
        var item = PageItem(content: .text(box), center: CGPoint(x: 100, y: 100), size: CGSize(width: 80, height: 30))
        let suggested = [MathAssumption(label: "a > 0", wolfram: "a > 0")]
        item.wolframAssumptions = suggested
        item.wolframDisabledAssumptions = ["m  >  0"]

        let decoded = try XCTUnwrap(PageItem(json: item.json))
        XCTAssertEqual(decoded.wolframAssumptions, suggested)
        XCTAssertEqual(decoded.wolframDisabledAssumptions, ["m > 0"])

        var cleared = decoded
        cleared.wolframAssumptions = []
        cleared.wolframDisabledAssumptions = []
        let clearedJSON = cleared.json.objectValue
        XCTAssertNil(clearedJSON?["wolframAssumptions"])
        XCTAssertNil(clearedJSON?["wolframDisabledAssumptions"])

        let active = [MathAssumption(label: "m > 0", wolfram: "m > 0")]
        let planA = [MathAssumption(label: "a > 0", wolfram: "a > 0")]
        XCTAssertEqual(
            MathAssumptions.appendUnstatedConditions(to: "\\frac{\\sqrt{\\pi}}{\\sqrt{a}}", condition: nil, planAssumptions: planA, active: active),
            "\\frac{\\sqrt{\\pi}}{\\sqrt{a}}\\quad \\text{for } a > 0"
        )
        XCTAssertEqual(
            MathAssumptions.appendUnstatedConditions(
                to: "\\frac{\\sqrt{\\pi}}{\\sqrt{a}}\\quad \\text{for } \\text{Re}(a)>0",
                condition: MathAssumption(label: "\\text{Re}(a)>0", wolfram: "Re[a] > 0"),
                planAssumptions: planA,
                active: active
            ),
            "\\frac{\\sqrt{\\pi}}{\\sqrt{a}}\\quad \\text{for } \\text{Re}(a)>0"
        )
        XCTAssertEqual(
            MathAssumptions.appendUnstatedConditions(to: "m", condition: nil, planAssumptions: active, active: active),
            "m"
        )
    }

    func testCheckBadgeArtCompactSize() {
        let check = DerivationCheck(
            equations: ["a = a"],
            steps: [DerivationCheck.Step(index: 1, fromTeX: "a", toTeX: "a", operation: "eq", verdict: .verified)],
            assumptions: [],
            inkRegion: .zero,
            inkFingerprint: "abc",
            checkedAt: .now
        )
        XCTAssertEqual(CheckBadgeArt.size(for: check).height, 15)
    }

    func testVerificationOutputUnescapesInputFormAndAllowsUnrelatedAssumptions() {
        let planned = [
            MathCheckService.PlannedStep(index: 1, fromTeX: "\\frac{d}{dx}(x^2 \\sin x)", toTeX: "2x\\sin x - x^2\\cos x",
                                         operation: "equality", lhsWL: "D[x^2 Sin[x], x]", rhsWL: "2 x Sin[x] - x^2 Cos[x]",
                                         predicateWL: nil, isApproximation: false, note: ""),
            MathCheckService.PlannedStep(index: 2, fromTeX: "(a+b)^2", toTeX: "a^2+2ab+b^2",
                                         operation: "expand", lhsWL: "(a+b)^2", rhsWL: "a^2+2 a b+b^2",
                                         predicateWL: nil, isApproximation: false, note: ""),
            MathCheckService.PlannedStep(index: 3, fromTeX: "a^2+2ab+b^2", toTeX: "b^2+2ab+a^2",
                                         operation: "reorder", lhsWL: "a^2+2 a b+b^2", rhsWL: "b^2+2 a b+a^2",
                                         predicateWL: nil, isApproximation: false, note: ""),
        ]
        let code = MathCheckService.buildBatchVerificationCode(steps: planned, assumptions: [MathAssumption(label: "k > 0", wolfram: "k > 0")])
        XCTAssertTrue(code.contains("(assum /. rules) =!= False"))
        XCTAssertFalse(code.contains("TrueQ[assum /. rules]"))

        let quotedInputForm = "\"STEP|1|COUNTEREXAMPLE:x -> 1.25|2.88|1.90\\nSTEP|2|VERIFIED\\nSTEP|3|VERIFIED\""
        let steps = MathCheckService.parseVerificationOutput(quotedInputForm, planned: planned)
        XCTAssertEqual(steps.map(\.verdict), [.inconsistent, .verified, .verified])
    }
}
