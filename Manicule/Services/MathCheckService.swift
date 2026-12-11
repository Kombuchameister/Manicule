import Foundation
import CoreGraphics

/// Silent AI + Wolfram workflows for checking equations/derivations, computing selected ink,
/// and extracting assumptions from handwritten notes.
enum MathCheckService {
    struct PlannedStep: Sendable, Equatable {
        var index: Int
        var fromTeX: String
        var toTeX: String
        var operation: String
        var lhsWL: String?
        var rhsWL: String?
        var predicateWL: String?
        var isApproximation: Bool
        var note: String

        var standaloneCode: String? {
            if let lhs = lhsWL?.trimmingCharacters(in: .whitespacesAndNewlines), !lhs.isEmpty,
               let rhs = rhsWL?.trimmingCharacters(in: .whitespacesAndNewlines), !rhs.isEmpty {
                return "FullSimplify[(\(lhs)) == (\(rhs))]"
            }
            if let pred = predicateWL?.trimmingCharacters(in: .whitespacesAndNewlines), !pred.isEmpty {
                return "FullSimplify[\(pred)]"
            }
            return nil
        }
    }

    struct DerivationPlan: Sendable, Equatable {
        var equations: [String]
        var steps: [PlannedStep]
        var assumptions: [MathAssumption]
        var problem: String?
    }

    struct ComputeOutput: Sendable, Equatable {
        var plan: DeepThinker.WolframPlan
        var result: WolframHost.Result
        var newAssumptions: [MathAssumption]
        var model: String = ""
    }

    struct AssumptionsOutput: Sendable, Equatable {
        var assumptions: [MathAssumption]
        var model: String? = nil
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: Prompts

    static let assumptionsExtractBrief = """
    You read handwritten mathematical assumptions or definitions from physics/maths notes and turn them into Wolfram Language \
    domain predicates. Reply with only one JSON object: {"assumptions": [{"label": "…", "wolfram": "…"}]}.
    - label: clean TeX without dollar signs, e.g. "m > 0", "n \\\\in \\\\mathbb{Z}", "0 < x < 1".
    - wolfram: valid Wolfram Language predicate using the writer's exact symbols (Greek letters as \\[Alpha], \\[Omega], \
    \\[CapitalLambda], subscripts as Subscript[k, "E"]), e.g. "m > 0", "Element[n, Integers]", "0 < x < 1".
    Only include domain/inequality/set-membership conditions, not value assignments like c = 1 unless it's a constraint.
    Split comma-separated declarations like "m, \\omega > 0" into separate items ("m > 0" and "\\omega > 0").
    If there are no domain assumptions, return {"assumptions": []}.
    """

    static let derivationCheckBrief = """
    You inspect handwritten maths (equations or a multi-line derivation) for a physicist and break every transition into \
    small, self-contained Wolfram Language equivalence checks.
    Reply with ONLY one JSON object:
    {"equations": ["…"], "assumptions": [{"label": "…", "wolfram": "…"}], "steps": [
      {"index": 1, "from_tex": "…", "to_tex": "…", "operation": "…", "lhs_wl": "…", "rhs_wl": "…", "predicate_wl": null, "is_approximation": false, "note": "…"}
    ]}
    Or if the writing is unreadable or not an equation/derivation: {"problem": "what is unclear"}.
    Rules:
    - If there is a single equation A = B, emit one step (index 1, from_tex: A, to_tex: B, operation: "equality", lhs_wl: A in WL, rhs_wl: B in WL).
    - If there are multiple lines E_1, E_2, …, E_n, emit steps 1..(n-1) checking each transition E_i -> E_{i+1}.
    - For an algebraic/calculus manipulation where both sides should be equal (or where applying the stated operation such as differentiating both sides, substituting an earlier equation, integrating, or factoring produces the next line), write lhs_wl and rhs_wl as two Wolfram Language expressions that MUST be equal if the transition is valid (for example, if line 2 differentiates line 1 with respect to x, set lhs_wl to D[line1_lhs, x] - D[line1_rhs, x] and rhs_wl to line2_lhs - line2_rhs, or compare the transformed expression to the next line's expression).
    - If a step is an approximation (e.g. dropping O(epsilon^2), Taylor truncation, small-angle approximation), set "is_approximation": true and explain the approximation in "note", while setting lhs_wl to the truncated/expanded form and rhs_wl to the written expression if checkable.
    - Use exact Wolfram Language symbol names matching any active assumptions listed in the prompt (Greek letters as \\[Omega], \\[CapitalLambda], subscripts as Subscript[k, "E"]). Never use blocked functions (no Import, Export, ToExpression, Symbol, Context, Print).
    """

    // MARK: Extract Assumptions

    static func extractAssumptions(latex: String, ink: [Data]) async throws -> AssumptionsOutput {
        if let local = MathAssumptions.parseLocalStrict(latex) {
            return AssumptionsOutput(assumptions: local, model: nil)
        }
        var prompt = "Extract the domain assumptions from these notes."
        if !latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt += "\nRecognized TeX:\n\(latex)"
        }
        let reply = try await DeepThinker.askForWolfram(
            question: prompt,
            pictures: ink,
            seen: ink.isEmpty ? "" : "The picture shows the handwritten assumptions.",
            brief: assumptionsExtractBrief
        )
        guard let obj = AIClient.jsonObject(in: reply.text),
              let list = obj["assumptions"]?.arrayValue else {
            return AssumptionsOutput(assumptions: [], model: reply.model)
        }
        return AssumptionsOutput(
            assumptions: MathAssumptions.merged(list.compactMap(MathAssumption.init(json:))),
            model: reply.model
        )
    }

    // MARK: Silent Compute

    static func compute(latex: String, ink: [Data], assumptions: [MathAssumption]) async throws -> ComputeOutput {
        guard WolframHost.isSetUp else {
            throw Failure(message: String(localized: "Set up your Wolfram host in Settings › Wolfram first."))
        }
        let active = assumptions.filter(\.enabled)
        var base = "Compute or evaluate the expression in this handwritten selection."
        let cleanTeX = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTeX.isEmpty { base += "\nConfirmed TeX:\n\(cleanTeX)" }
        let context = MathAssumptions.promptContext(active)
        if !context.isEmpty { base += "\n\n\(context)" }

        let seen = ink.isEmpty ? "" : "The picture shows the handwritten selection."
        var asked = base
        var lastProblem = ""

        for _ in 1...3 {
            let reply = try await DeepThinker.askForWolfram(question: asked, pictures: ink, seen: seen, brief: DeepThinker.wolframBrief)
            switch DeepThinker.wolframAnswer(in: reply.text) {
            case .problem(let problem):
                throw Failure(message: problem)
            case nil:
                lastProblem = String(localized: "The model didn't return valid Wolfram JSON.")
                asked = base + "\n\nReply with the JSON object only."
            case .plan(let plan):
                do {
                    var result = try await WolframHost.run(plan.code, assumptions: active.map(\.wolfram))
                    if result.tex.isEmpty && !result.isPlot {
                        lastProblem = String(localized: "The Wolfram code produced no value.")
                        asked = base + "\n\nYour code was:\n\(plan.code)\nIt gave no value. End it in the value to compute."
                        continue
                    }
                    if !result.isPlot {
                        result.tex = MathAssumptions.appendUnstatedConditions(
                            to: result.tex, condition: result.condition, planAssumptions: plan.assumptions, active: active
                        )
                    }
                    let activeKeys = Set(active.map { MathAssumptions.normalizedKey($0.wolfram) })
                    let extra = MathAssumptions.merged(plan.assumptions + (result.condition.map { [$0] } ?? []))
                        .filter { !activeKeys.contains(MathAssumptions.normalizedKey($0.wolfram)) }
                    return ComputeOutput(plan: plan, result: result, newAssumptions: extra, model: reply.model)
                } catch let failure as WolframHost.Failure where failure.fromCode {
                    lastProblem = failure.message
                    asked = base + "\n\nYour code was:\n\(plan.code)\nWolfram answered: \(failure.message)\nFix the code and answer with JSON only."
                }
            }
        }
        throw Failure(message: lastProblem.isEmpty ? String(localized: "Couldn't compute this selection.") : lastProblem)
    }

    // MARK: Derivation Verification

    static func parseDerivationPlan(in text: String) -> DerivationPlan? {
        guard let object = AIClient.jsonObject(in: text) else { return nil }
        if let problem = object["problem"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !problem.isEmpty {
            return DerivationPlan(equations: [], steps: [], assumptions: [], problem: problem)
        }
        let equations = object["equations"]?.arrayValue?.compactMap(\.stringValue).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty } ?? []
        let assumptions = MathAssumptions.merged(object["assumptions"]?.arrayValue?.compactMap(MathAssumption.init(json:)) ?? [])
        let rawSteps = object["steps"]?.arrayValue ?? []
        var steps: [PlannedStep] = []
        for (offset, item) in rawSteps.enumerated() {
            guard let obj = item.objectValue else { continue }
            let index = obj["index"]?.intValue ?? (offset + 1)
            let fromTeX = obj["from_tex"]?.stringValue ?? obj["fromTeX"]?.stringValue ?? ""
            let toTeX = obj["to_tex"]?.stringValue ?? obj["toTeX"]?.stringValue ?? ""
            let operation = obj["operation"]?.stringValue ?? "step"
            let lhsWL = obj["lhs_wl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rhsWL = obj["rhs_wl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let predWL = obj["predicate_wl"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isApprox = obj["is_approximation"]?.boolValue ?? false
            let note = obj["note"]?.stringValue ?? ""
            steps.append(PlannedStep(
                index: index,
                fromTeX: fromTeX,
                toTeX: toTeX,
                operation: operation,
                lhsWL: lhsWL?.isEmpty == false ? lhsWL : nil,
                rhsWL: rhsWL?.isEmpty == false ? rhsWL : nil,
                predicateWL: predWL?.isEmpty == false ? predWL : nil,
                isApproximation: isApprox,
                note: note
            ))
        }
        return DerivationPlan(equations: equations, steps: steps, assumptions: assumptions, problem: nil)
    }

    /// Generates self-contained Wolfram Language (using only unblocked symbols) to verify one `(lhs, rhs)` pair
    /// symbolically with a 6s timeout and numerically across 8 domain-valid sample points.
    static func buildStepVerificationCode(lhs: String, rhs: String, assumptions: [MathAssumption]) -> String {
        buildBatchVerificationCode(steps: [
            PlannedStep(index: 1, fromTeX: "", toTeX: "", operation: "equality",
                        lhsWL: lhs, rhsWL: rhs, predicateWL: nil, isApproximation: false, note: "")
        ], assumptions: assumptions)
    }

    /// Generates one batched Wolfram Language script returning one tagged line per planned step:
    /// `STEP|<index>|<VERIFIED|FALSE|COUNTEREXAMPLE:...|NUMERIC_OK:<n>|INCONCLUSIVE>`.
    static func buildBatchVerificationCode(steps: [PlannedStep], assumptions: [MathAssumption]) -> String {
        let stepEntries = steps.map { step -> String in
            let lhs = step.lhsWL ?? "0"
            let rhs = step.rhsWL ?? "0"
            let pred = step.predicateWL ?? "None"
            let hasExpr = (step.lhsWL != nil && step.rhsWL != nil) ? "True" : "False"
            return "{\(step.index), \(hasExpr), \(lhs), \(rhs), \(pred)}"
        }.joined(separator: ", ")

        let active = assumptions.filter(\.enabled).map(\.wolfram).filter { !$0.isEmpty }
        let localAssump = active.isEmpty ? "$Assumptions" : (active.count == 1 ? "($Assumptions && (\(active[0])))" : "($Assumptions && And[\(active.joined(separator: ", "))])")

        // Uses zero blocked symbols (`Symbol`, `Context`, `Attributes`, `ToExpression`, `Export`, `Import` are avoided).
        return """
        Module[{dummySym, symHead, assum, sampleVal, checkOne, entries},
          symHead = Head[Unevaluated[dummySym]];
          assum = \(localAssump);
          sampleVal[v_] := Which[
            !FreeQ[assum, Element[v, PositiveIntegers]], RandomInteger[{1, 7}],
            !FreeQ[assum, Element[v, Integers]], RandomChoice[{-5, -3, -2, -1, 1, 2, 3, 5}],
            !FreeQ[assum, v < 0] || !FreeQ[assum, 0 > v], -RandomReal[{0.4, 4.3}],
            !FreeQ[assum, v > 0] || !FreeQ[assum, v >= 0] || !FreeQ[assum, 0 < v], RandomReal[{0.4, 4.3}],
            True, RandomReal[{0.35, 4.65}]
          ];
          checkOne[idx_, hasExpr_, lhs_, rhs_, pred_] := Module[{diff, simp, subVars, noSub, symVars, vars, okPts = 0, tries = 0, rules, lv, rv, err, scale, bad = None},
            If[!TrueQ[hasExpr],
              If[pred === None, Return["STEP|" <> ToString[idx] <> "|INCONCLUSIVE"]];
              simp = Quiet@TimeConstrained[FullSimplify[pred, assum], 6, $Aborted];
              Return["STEP|" <> ToString[idx] <> "|" <> Which[TrueQ[simp], "VERIFIED", simp === False, "FALSE", True, "INCONCLUSIVE"]]
            ];
            diff = lhs - rhs;
            simp = Quiet@TimeConstrained[FullSimplify[diff == 0, assum], 6, $Aborted];
            If[TrueQ[simp], Return["STEP|" <> ToString[idx] <> "|VERIFIED"]];
            If[Quiet@TrueQ[TimeConstrained[PossibleZeroQ[diff], 2, False]], Return["STEP|" <> ToString[idx] <> "|VERIFIED"]];
            If[simp === False, Return["STEP|" <> ToString[idx] <> "|FALSE"]];
            subVars = DeleteDuplicates@Cases[{lhs, rhs}, _Subscript, {0, Infinity}];
            noSub = {lhs, rhs} /. _Subscript :> 1;
            symVars = DeleteDuplicates@Cases[noSub, s_ /; Head[Unevaluated[s]] === symHead && !NumericQ[s] && !MemberQ[{True, False, None, Null, Reals, Integers, PositiveIntegers, Complexes, Rationals, Infinity, Indeterminate}, s], {0, Infinity}];
            vars = Join[subVars, symVars];
            If[vars === {},
              lv = Quiet[N[lhs]]; rv = Quiet[N[rhs]];
              If[AllTrue[Flatten[{lv, rv}], NumericQ],
                err = Quiet@Check[Norm[Flatten[{lv - rv}]], Infinity];
                scale = Max[1., Quiet@Check[Norm[Flatten[{lv}]], 1.], Quiet@Check[Norm[Flatten[{rv}]], 1.]];
                Return["STEP|" <> ToString[idx] <> "|" <> If[NumericQ[err] && err <= 10^-6 * scale, "NUMERIC_OK:1", "COUNTEREXAMPLE:const|" <> ToString[lv, InputForm] <> "|" <> ToString[rv, InputForm]]]
              ];
              Return["STEP|" <> ToString[idx] <> "|INCONCLUSIVE"]
            ];
            While[okPts < 8 && tries < 24 && bad === None,
              tries++;
              rules = Thread[vars -> (sampleVal /@ vars)];
              If[assum === True || Quiet[(assum /. rules) =!= False],
                lv = Quiet[N[lhs /. rules]];
                rv = Quiet[N[rhs /. rules]];
                If[AllTrue[Flatten[{lv, rv}], NumericQ],
                  err = Quiet@Check[Norm[Flatten[{lv - rv}]], Infinity];
                  scale = Max[1., Quiet@Check[Norm[Flatten[{lv}]], 1.], Quiet@Check[Norm[Flatten[{rv}]], 1.]];
                  If[NumericQ[err] && err > 10^-5 * scale,
                    bad = StringRiffle[ToString[#, InputForm] & /@ rules, ", "] <> "|" <> ToString[lv, InputForm] <> "|" <> ToString[rv, InputForm],
                    okPts++
                  ]
                ]
              ]
            ];
            If[bad =!= None, Return["STEP|" <> ToString[idx] <> "|COUNTEREXAMPLE:" <> bad]];
            If[okPts >= 1, "STEP|" <> ToString[idx] <> "|NUMERIC_OK:" <> ToString[okPts], "STEP|" <> ToString[idx] <> "|INCONCLUSIVE"]
          ];
          entries = {\(stepEntries)};
          StringRiffle[checkOne @@@ entries, "\\n"]
        ]
        """
    }

    static func parseVerificationOutput(_ text: String, planned: [PlannedStep]) -> [DerivationCheck.Step] {
        var normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("\""), normalized.hasSuffix("\""), normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        normalized = normalized
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")

        var tagsByIndex: [Int: String] = [:]
        for rawLine in normalized.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard line.hasPrefix("STEP|") else { continue }
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let idx = Int(parts[1]) else { continue }
            tagsByIndex[idx] = String(parts[2])
        }

        return planned.map { step in
            let tag = tagsByIndex[step.index] ?? "INCONCLUSIVE"
            let verdict: DerivationCheck.Verdict
            var note = step.note

            if tag == "VERIFIED" {
                verdict = step.isApproximation ? .warning : .verified
                if step.isApproximation && note.isEmpty {
                    note = String(localized: "Approximation step.")
                }
            } else if tag == "FALSE" {
                verdict = .inconsistent
                if note.isEmpty {
                    note = String(localized: "Expression is not algebraically equivalent under the active assumptions.")
                }
            } else if tag.hasPrefix("COUNTEREXAMPLE:") {
                verdict = .inconsistent
                let payload = String(tag.dropFirst("COUNTEREXAMPLE:".count))
                let fields = payload.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                if fields.count == 3 {
                    let cex = String(localized: "Counterexample at \(fields[0]): LHS = \(fields[1]), RHS = \(fields[2]).")
                    note = note.isEmpty ? cex : "\(note) \(cex)"
                }
            } else if tag.hasPrefix("NUMERIC_OK:") {
                if step.isApproximation {
                    verdict = .warning
                    if note.isEmpty { note = String(localized: "Approximation step.") }
                } else {
                    verdict = .numericallyConsistent
                    let count = String(tag.dropFirst("NUMERIC_OK:".count))
                    let msg = String(localized: "Numerically consistent across \(count) test point(s); symbolic simplification inconclusive.")
                    note = note.isEmpty ? msg : "\(note) \(msg)"
                }
            } else if step.isApproximation {
                verdict = .warning
                if note.isEmpty { note = String(localized: "Approximation step (not algebraically exact).") }
            } else {
                verdict = .inconclusive
                if note.isEmpty { note = String(localized: "Could not verify symbolically or numerically.") }
            }

            return DerivationCheck.Step(
                index: step.index,
                fromTeX: step.fromTeX,
                toTeX: step.toTeX,
                operation: step.operation,
                verdict: verdict,
                note: note,
                wolframCode: step.standaloneCode
            )
        }
    }

    static func checkDerivation(latex: String, ink: [Data], assumptions: [MathAssumption],
                                region: CGRect, fingerprint: String) async throws -> DerivationCheck {
        guard WolframHost.isSetUp else {
            throw Failure(message: String(localized: "Set up your Wolfram host in Settings › Wolfram first."))
        }
        let active = assumptions.filter(\.enabled)
        var base = "Check this handwritten maths or derivation step by step."
        let cleanTeX = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTeX.isEmpty { base += "\nConfirmed TeX:\n\(cleanTeX)" }
        let context = MathAssumptions.promptContext(active)
        if !context.isEmpty { base += "\n\n\(context)" }

        let seen = ink.isEmpty ? "" : "The picture shows the handwritten maths."
        var asked = base
        var plan: DerivationPlan?
        var wolframModel: String?

        for attempt in 1...2 {
            let reply = try await DeepThinker.askForWolfram(question: asked, pictures: ink, seen: seen, brief: derivationCheckBrief)
            wolframModel = reply.model
            guard let parsed = parseDerivationPlan(in: reply.text) else {
                if attempt == 1 {
                    asked = base + "\n\nReply with the JSON object only."
                    continue
                }
                throw Failure(message: String(localized: "Couldn't break the writing into checkable steps."))
            }
            if let problem = parsed.problem {
                throw Failure(message: problem)
            }
            guard !parsed.steps.isEmpty else {
                throw Failure(message: String(localized: "No equations or transitions found to check."))
            }
            plan = parsed
            break
        }

        guard var resolvedPlan = plan else {
            throw Failure(message: String(localized: "Couldn't parse the derivation."))
        }

        let combinedAssumptions = MathAssumptions.merged(active + resolvedPlan.assumptions)
        let activeStrings = combinedAssumptions.filter(\.enabled).map(\.wolfram)
        var batchCode = buildBatchVerificationCode(steps: resolvedPlan.steps, assumptions: combinedAssumptions)

        var wolframOutput = ""
        do {
            let res = try await WolframHost.run(batchCode, assumptions: activeStrings)
            wolframOutput = res.text
        } catch let failure as WolframHost.Failure where failure.fromCode {
            // Ask the thinking model once to fix any malformed Wolfram expressions in the planned steps.
            let retryPrompt = base + "\n\nYour planned expressions failed in Wolfram: \(failure.message)\nFix lhs_wl / rhs_wl / predicate_wl and reply with JSON only."
            let retryReply = try await DeepThinker.askForWolfram(question: retryPrompt, pictures: ink, seen: seen, brief: derivationCheckBrief)
            wolframModel = retryReply.model
            if let fixed = parseDerivationPlan(in: retryReply.text), fixed.problem == nil, !fixed.steps.isEmpty {
                resolvedPlan = fixed
                batchCode = buildBatchVerificationCode(steps: fixed.steps, assumptions: MathAssumptions.merged(active + fixed.assumptions))
                let res = try await WolframHost.run(batchCode, assumptions: activeStrings)
                wolframOutput = res.text
            } else {
                throw failure
            }
        }

        let verifiedSteps = parseVerificationOutput(wolframOutput, planned: resolvedPlan.steps)
        return DerivationCheck(
            equations: resolvedPlan.equations,
            steps: verifiedSteps,
            assumptions: combinedAssumptions,
            inkRegion: region,
            inkFingerprint: fingerprint,
            checkedAt: .now,
            wolframModel: wolframModel
        )
    }
}
