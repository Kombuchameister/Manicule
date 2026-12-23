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
        let steps = MathCheckService.parseVerificationOutput(output, planned: planned, assumptions: [])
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
        XCTAssertTrue(code.contains("With[{met = Quiet[assumAll /. rules]},\n    met =!= False"), "an undecided assumption doesn't rule a point out")
        XCTAssertFalse(code.contains("TrueQ[assumAll /. rules]"))

        let quotedInputForm = "\"STEP|1|COUNTEREXAMPLE:x -> 1.25|2.88|1.90\\nSTEP|2|VERIFIED\\nSTEP|3|VERIFIED\""
        let steps = MathCheckService.parseVerificationOutput(quotedInputForm, planned: planned, assumptions: [])
        XCTAssertEqual(steps.map(\.verdict), [.inconsistent, .verified, .verified])
    }

    // MARK: Trustworthy verdicts
    // The tagged lines below are what Mathematica 13.2's kernel answered to the generated script for these cases.

    private func step(_ lhs: String, _ rhs: String, approximation: Bool = false) -> MathCheckService.PlannedStep {
        step(1, lhs, rhs, approximation: approximation)
    }

    private func step(_ index: Int, _ lhs: String?, _ rhs: String?, predicate: String? = nil, approximation: Bool = false) -> MathCheckService.PlannedStep {
        MathCheckService.PlannedStep(index: index, fromTeX: "", toTeX: "", operation: "equality", lhsWL: lhs, rhsWL: rhs,
                                     predicateWL: predicate, isApproximation: approximation, note: "")
    }

    private func assume(_ predicates: String...) -> [MathAssumption] {
        predicates.map { MathAssumption(label: $0, wolfram: $0) }
    }

    private func judged(_ tag: String, _ step: MathCheckService.PlannedStep, _ assumptions: [MathAssumption] = []) throws -> DerivationCheck.Step {
        try XCTUnwrap(MathCheckService.parseVerificationOutput("STEP|1|" + tag, planned: [step], assumptions: assumptions).first)
    }

    func testAMismatchAwayFromThePositiveRealsIsNoPass() throws {
        let root = step("Sqrt[x^2]", "x")

        // Nothing is said of x: the step needs an assumption, which the note names.
        let unstated = try judged("CONDITIONAL:x -> -3.79|3.79|-3.79|HOLDS|x >= 0", root)
        XCTAssertEqual(unstated.verdict, .warning)
        XCTAssertEqual(unstated.note, "Holds for x >= 0, which no assumption states. It fails at x -> -3.79: LHS = 3.79, RHS = -3.79.")

        // x is stated to be real, so a negative x refutes the step as stated.
        let real = try judged("COUNTEREXAMPLE:x -> -13.2|13.2|-13.2|HOLDS|x >= 0", root, assume("Element[x, Reals]"))
        XCTAssertEqual(real.verdict, .inconsistent)
        XCTAssertTrue(real.note.hasPrefix("Counterexample at x -> -13.2: LHS = 13.2, RHS = -13.2."), real.note)
        XCTAssertTrue(real.note.contains("It holds for x >= 0, but not for every value the assumptions allow."), real.note)

        // Seen only at sampled points: the note doesn't claim more.
        let held = try judged("CONDITIONAL:z -> 1. + 2.*I|5.|-3. + 4.*I|HELD|Element[z, Reals]", step("Abs[z]^2", "z^2"))
        XCTAssertEqual(held.verdict, .warning)
        XCTAssertTrue(held.note.hasPrefix("Held at the sampled points with Element[z, Reals]"), held.note)

        let convergence = try judged("HOLDS_IF:Re[a] > 0", step("Integrate[Exp[-a x^2], {x, -Infinity, Infinity}]", "Sqrt[Pi/a]"))
        XCTAssertEqual(convergence.verdict, .warning)
        XCTAssertEqual(convergence.note, "Holds for Re[a] > 0, which no assumption states.")

        let positiveOnly = try judged("NUMERIC_OK:8|POSITIVE", root)
        XCTAssertEqual(positiveOnly.verdict, .numericallyConsistent)
        XCTAssertTrue(positiveOnly.note.contains("across 8 test point(s)"), positiveOnly.note)
        XCTAssertTrue(positiveOnly.note.hasSuffix("Only positive values could be evaluated."), positiveOnly.note)
    }

    func testTheScriptSamplesNegativeAndComplexValues() {
        let code = MathCheckService.buildBatchVerificationCode(steps: [step("Sqrt[x^2]", "x")], assumptions: [])
        XCTAssertTrue(code.contains("okSigned = sample[signed, {}]"), "real symbols of either sign are tried negative")
        XCTAssertTrue(code.contains("okReal = sample[Join[open, signed], {}]"), "symbols with no domain are tried negative")
        XCTAssertTrue(code.contains("okComplex = sample[signed, open]"), "and complex")
        XCTAssertTrue(code.contains("SeedRandom[1]"), "the same script gives the same verdict")
    }

    func testContradictoryAssumptionsAreTheirOwnProblem() async throws {
        let active = assume("x > 0")
        let plan = MathCheckService.DerivationPlan(equations: [], steps: [step("x", "x + 1")], assumptions: assume("x < 0"), problem: nil)
        let code = MathCheckService.Verification(plan: plan, active: active).code
        XCTAssertTrue(code.contains("assumAll = $Assumptions && (x > 0) && (x < 0);"), code)
        XCTAssertTrue(code.contains("If[assumState === \"clash\", Return[tag[\"CONTRADICTORY\"]]];"))

        do {
            _ = try await MathCheckService.verify(plan, active: active, run: { _, _ in "STEP|1|CONTRADICTORY" }, replan: { _ in nil })
            XCTFail("contradictory assumptions must not give a check")
        } catch let failure as MathCheckService.Failure {
            XCTAssertTrue(failure.message.contains("contradict each other"), failure.message)
            XCTAssertTrue(failure.message.contains("x > 0, x < 0"), failure.message)
            XCTAssertTrue(failure.message.hasSuffix("Read from the writing by the model: x < 0."), failure.message)
        }

        let alone = try judged("CONTRADICTORY", step("x", "x + 1"), assume("x > 0", "x < 0"))
        XCTAssertEqual(alone.verdict, .inconclusive)
        XCTAssertTrue(alone.note.contains("contradict each other"), alone.note)
    }

    func testTheCodeShownIsTheCodeThatGaveTheVerdict() throws {
        let planned = [step(1, "Sqrt[x^2]", "x"), step(2, "a + a", "2 a"), step(3, nil, nil, predicate: "x^2 > 0"), step(4, nil, nil)]
        let assumptions = assume("x > 0", "Element[a, Reals]")
        let steps = MathCheckService.parseVerificationOutput("STEP|1|VERIFIED\nSTEP|2|VERIFIED\nSTEP|3|VERIFIED", planned: planned, assumptions: assumptions)

        let shown = try XCTUnwrap(steps[0].wolframCode)
        XCTAssertEqual(shown, MathCheckService.buildBatchVerificationCode(steps: [planned[0]], assumptions: assumptions))
        XCTAssertTrue(shown.contains("(x > 0) && (Element[a, Reals])"), "the assumptions are in it")
        XCTAssertTrue(shown.contains("{1, True, Sqrt[x^2], x, None}"), "so are the two sides")
        XCTAssertFalse(shown.contains("a + a"), "and no other step")
        XCTAssertTrue(steps[2].wolframCode?.contains("{1, False, 0, 0, x^2 > 0}") == true)
        XCTAssertNil(steps[3].wolframCode, "nothing was checked, so there is no code")

        // Apart from the entries and how many there are, one step's script is the batch's own.
        let batch = MathCheckService.buildBatchVerificationCode(steps: planned, assumptions: assumptions)
        let rest = { (code: String) in code.components(separatedBy: "symHead = Head").last?.components(separatedBy: "StringRiffle[BlockRandom").first }
        XCTAssertEqual(rest(shown), rest(batch))
    }

    func testARetryIsCheckedAndRecordedUnderItsOwnAssumptions() async throws {
        let active = assume("m > 0")
        let first = MathCheckService.DerivationPlan(equations: ["old"], steps: [step("Sqrt[x^2", "x")], assumptions: assume("x < 0"), problem: nil)
        let fixed = MathCheckService.DerivationPlan(equations: ["new"], steps: [step("Sqrt[x^2]", "x")], assumptions: assume("x > 0"), problem: nil)
        var sent: [(code: String, assumptions: [String])] = []
        let result = try await MathCheckService.verify(first, active: active) { code, assumptions in
            sent.append((code, assumptions))
            if sent.count == 1 { throw WolframHost.Failure(message: "doesn't parse", fromCode: true) }
            return "STEP|1|VERIFIED"
        } replan: { failure in
            XCTAssertEqual(failure.message, "doesn't parse")
            return fixed
        }
        XCTAssertEqual(sent.map(\.assumptions), [["m > 0", "x < 0"], ["m > 0", "x > 0"]])
        XCTAssertTrue(sent[1].code.contains("(m > 0) && (x > 0)"))
        XCTAssertEqual(result.verification.assumptions.map(\.wolfram), ["m > 0", "x > 0"])
        XCTAssertEqual(result.verification.plan.equations, ["new"])
        XCTAssertEqual(result.steps.map(\.verdict), [.verified])
        XCTAssertTrue(result.steps[0].wolframCode?.contains("(m > 0) && (x > 0)") == true)
    }

    func testTheHeuristicZeroTestIsNoProof() throws {
        // PossibleZeroQ takes Erf[30] - 1 for zero, though it isn't.
        let zero = try judged("ZERO_TEST", step("f[x] Erf[30]", "f[x]"))
        XCTAssertEqual(zero.verdict, .numericallyConsistent)
        XCTAssertTrue(zero.note.contains("not a proof"), zero.note)
        XCTAssertEqual(try judged("ZERO_TEST", step("f[x] Erf[30]", "f[x]", approximation: true)).verdict, .warning)

        let code = MathCheckService.buildBatchVerificationCode(steps: [step("Erf[30]", "1")], assumptions: [])
        XCTAssertFalse(code.contains("PossibleZeroQ[diff], 2, False]], Return"))
        XCTAssertTrue(code.contains("PossibleZeroQ[diff], 2, False]], \"ZERO_TEST\""))
    }

    /// The kernel's own answers for these pairs, right and wrong at 10^-200 to 10^250 and against 0, are in the harness the
    /// script was tried with; this keeps the parts of the script they rest on.
    func testSidesAreComparedByTheirOwnSize() throws {
        let code = MathCheckService.buildBatchVerificationCode(steps: [step("6.6*^-34 x", "3.3*^-34 x")], assumptions: [])
        XCTAssertFalse(code.contains("Max[1."), "no floor under which everything agrees")
        XCTAssertTrue(code.contains("near[a_, b_, by_] := TrueQ[Abs[a - b] <= by * Max[Abs[a], Abs[b]]]"))
        XCTAssertTrue(code.contains("near[#[[1]], #[[2]], 10^-9] &], True"), "a gap of one in a million is no agreement")
        XCTAssertTrue(code.contains("Precision[larger] >= 10 && near[a, b, 10^-9], True"), "nor is it with more digits")
        XCTAssertTrue(code.contains("atPoint[#, exact] & /@ {numL, numR}"), "what may be rounding is worked out to more digits")
        XCTAssertTrue(code.contains("exactReal[r]"), "which takes exact decimals without Rationalize collapsing small values")
        XCTAssertTrue(code.contains("RealDigits[r, 10, 15]"))
        XCTAssertFalse(code.contains("r_Real :> Rationalize[r, 0]"))
        XCTAssertFalse(code.contains("If[got[[1]] === False, bad ="))

        let tiny = try judged("COUNTEREXAMPLE:x -> 7.5|4.98*^-33|2.49*^-33", step("6.6*^-34 x", "3.3*^-34 x"))
        XCTAssertEqual(tiny.verdict, .inconsistent)
        XCTAssertTrue(tiny.note.contains("LHS = 4.98*^-33, RHS = 2.49*^-33"), tiny.note)
    }

    func testStepNumbersAreKeptUnlessTheyRepeatOrSkip() throws {
        func numbers(_ given: [Int]) throws -> [Int] {
            let steps = given.map { #"{"index": \#($0), "lhs_wl": "x", "rhs_wl": "x"}"# }.joined(separator: ",")
            return try XCTUnwrap(MathCheckService.parseDerivationPlan(in: #"{"steps": [\#(steps)]}"#)).steps.map(\.index)
        }
        XCTAssertEqual(try numbers([1, 2, 3]), [1, 2, 3])
        XCTAssertEqual(try numbers([1, 1, 2]), [1, 2, 3])
        XCTAssertEqual(try numbers([0, 1]), [1, 2])

        // Verdicts go by position even if the numbers do repeat.
        let twins = [step(4, "x", "x + 1"), step(4, "y + y", "2 y")]
        let steps = MathCheckService.parseVerificationOutput("STEP|1|FALSE\nSTEP|2|VERIFIED", planned: twins, assumptions: [])
        XCTAssertEqual(steps.map(\.verdict), [.inconsistent, .verified])
    }

    func testStepsThatShareANumberKeepTheirOwnVerdicts() async throws {
        let reply = """
        {"equations": [], "assumptions": [], "steps": [
          {"index": 1, "from_tex": "a", "to_tex": "b", "operation": "first", "lhs_wl": "x", "rhs_wl": "x + 1"},
          {"index": 1, "from_tex": "b", "to_tex": "c", "operation": "second", "lhs_wl": "y + y", "rhs_wl": "2 y"}
        ]}
        """
        let plan = try XCTUnwrap(MathCheckService.parseDerivationPlan(in: reply))
        // Stands in for the kernel: answers the script's entries in order, under the numbers the script gives them.
        let result = try await MathCheckService.verify(plan, active: [], run: { code, _ in
            let entries = code.components(separatedBy: .newlines).compactMap { line -> String? in
                let parts = line.trimmingCharacters(in: .whitespaces).components(separatedBy: ", True, ")
                return parts.count > 1 && parts[0].hasPrefix("{") ? String(parts[0].dropFirst()) : nil
            }
            return zip(entries, ["FALSE", "VERIFIED"]).map { "STEP|\($0)|\($1)" }.joined(separator: "\n")
        }, replan: { _ in nil })
        XCTAssertEqual(result.steps.map(\.operation), ["first", "second"])
        XCTAssertEqual(result.steps.map(\.verdict), [.inconsistent, .verified])
        XCTAssertEqual(result.steps.map(\.index), [1, 2], "and they are shown under numbers of their own")
    }

    func testAProofUnderAssumptionsThatMayNotHoldTogetherIsNoPass() throws {
        // Wolfram can't tell whether BesselJ[1, x] > 2 is possible (it isn't), and the proof rests on it.
        let needs = step("Abs[BesselJ[1, x] - 2]", "BesselJ[1, x] - 2")
        let unsure = try judged("VERIFIED_UNSURE", needs, assume("x > 0", "BesselJ[1, x] > 2"))
        XCTAssertEqual(unsure.verdict, .warning)
        XCTAssertEqual(unsure.note, "Proved, but Wolfram couldn't confirm that the assumptions can all hold together.")

        let code = MathCheckService.buildBatchVerificationCode(steps: [step("x", "x + 1")], assumptions: assume("f[x] > g[x]", "g[x] > f[x]"))
        XCTAssertTrue(code.contains("If[assumState === \"fine\" || TrueQ[safely[]], \"VERIFIED\", \"VERIFIED_UNSURE\"]"))
        XCTAssertTrue(code.contains("plain[parts]"), "values of unknown functions stand as symbols of their own")
    }

    func testIntegralsAndSumsAreSampledAroundTheirOwnVariables() throws {
        let sum = step("Sum[1/(k^3 + k + Sin[k]), {k, 1, n}]", "Sum[1/(j^3 + j + Sin[j]), {j, 1, n}]")
        let code = MathCheckService.buildBatchVerificationCode(steps: [sum], assumptions: [])
        XCTAssertTrue(code.contains("!MemberQ[hidden, s]"), "a variable they run over is not one to sample")
        XCTAssertTrue(code.contains("s_Subscript /; AllTrue[hidden, FreeQ[s, #] &]"), "a subscript holding a bound variable is not one to sample")
        XCTAssertTrue(code.contains("DeleteCases[DeleteDuplicates[If[Head[assumAll] === And, List @@ assumAll, {assumAll}]], True]"), "assumptions are deduplicated")
        XCTAssertTrue(code.contains("assumAll = And @@ assumParts;"))
        XCTAssertTrue(code.contains("stopAt = AbsoluteTime[] + 25"), "the script ends before the host's 30 seconds")

        // Do and Table take their variable's name over from the user's own symbols, unless it is local to a Module.
        let loops = try NSRegularExpression(pattern: #"\{(\w+), (?:Length\[lists\]|assumParts)\}"#)
        let names = loops.matches(in: code, range: NSRange(code.startIndex..., in: code)).compactMap { Range($0.range(at: 1), in: code).map { String(code[$0]) } }
        XCTAssertEqual(Set(names), ["at", "oneOf"])
        XCTAssertTrue(code.contains("var, new, at}") && code.contains("trusted, oneOf,"), "both are local")

        let late = try judged("OUT_OF_TIME", sum)
        XCTAssertEqual(late.verdict, .inconclusive)
        XCTAssertTrue(late.note.contains("Check this step by itself"), late.note)
    }

    func testNumericalIntegralsAreHeldBackUntilTheyCanBeWorkedOutToMoreDigits() {
        let code = MathCheckService.buildBatchVerificationCode(steps: [step("NIntegrate[Exp[-t^2], {t, 0, 1}] - Sqrt[Pi]/2 Erf[1]", "0")], assumptions: [])
        for (numerical, exact) in [("NIntegrate", "Integrate"), ("NSum", "Sum"), ("NProduct", "Product")] {
            XCTAssertTrue(code.contains("HoldPattern[\(numerical)[body_, ranges__List, ___Rule]] :> \(exact)[body, ranges]"), numerical)
        }
        XCTAssertTrue(MathCheckService.derivationCheckBrief.contains("never NIntegrate, NSum, NProduct or N"))
    }
}
