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

        /// Whether there is anything for Wolfram to check: a pair of expressions, or a statement.
        var isCheckable: Bool { (lhsWL != nil && rhsWL != nil) || predicateWL != nil }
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
    - Write integrals, sums and products exactly, with Integrate, Sum and Product, never NIntegrate, NSum, NProduct or N: the numbers are worked out afterwards.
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
        // The user finds a step by its number, so a plan whose numbers repeat or don't count from 1 is numbered in order.
        if steps.map(\.index) != Array(1...max(1, steps.count)) {
            for offset in steps.indices { steps[offset].index = offset + 1 }
        }
        return DerivationPlan(equations: equations, steps: steps, assumptions: assumptions, problem: nil)
    }

    /// Generates one self-contained Wolfram Language script that judges every planned step and returns one tagged line for
    /// each, `STEP|<position>|<tag>`, with the assumptions and expressions at its top. The position counts from 1 in `steps`,
    /// since the model can give two steps the same `index`. The script for a single step is also what
    /// the app shows for it, and random draws are seeded, so running that again gives the same verdict.
    ///
    /// Tags, with `|` between their fields:
    /// - `VERIFIED`: proved symbolically under the assumptions.
    /// - `VERIFIED_UNSURE`: proved, but only with assumptions that Wolfram couldn't confirm to hold together.
    /// - `FALSE`: disproved symbolically under the assumptions.
    /// - `COUNTEREXAMPLE:<point>|<lhs>|<rhs>[|HOLDS or HELD|<condition>]`: fails at a point the assumptions allow.
    /// - `CONDITIONAL:<point>|<lhs>|<rhs>|HOLDS or HELD|<condition>`: agrees where symbols with no stated domain are positive
    ///   (or real) and fails where they aren't. `HOLDS`: proved under the condition. `HELD`: seen only at the sampled points.
    /// - `HOLDS_IF:<condition>`: Wolfram proved it under a condition that the assumptions don't give, e.g. for convergence.
    /// - `NUMERIC_OK:<n>[|POSITIVE or |REAL]`: agrees at n points; the last field says that only such values gave numbers.
    /// - `ZERO_TEST`: no point gave numbers, but `PossibleZeroQ`, which may go by a heuristic, takes the difference for zero.
    /// - `CONTRADICTORY`: no values meet the assumptions, so anything would follow from them. Nothing was checked.
    /// - `OUT_OF_TIME`: the steps before it used up the time the host gives a script.
    /// - `INCONCLUSIVE`
    static func buildBatchVerificationCode(steps: [PlannedStep], assumptions: [MathAssumption]) -> String {
        let stepEntries = steps.enumerated().map { offset, step -> String in
            let lhs = step.lhsWL ?? "0"
            let rhs = step.rhsWL ?? "0"
            let pred = step.predicateWL ?? "None"
            let hasExpr = (step.lhsWL != nil && step.rhsWL != nil) ? "True" : "False"
            return "{\(offset + 1), \(hasExpr), \(lhs), \(rhs), \(pred)}"
        }.joined(separator: ",\n    ")

        let active = assumptions.filter(\.enabled).map(\.wolfram).filter { !$0.isEmpty }
        let localAssump = active.isEmpty ? "$Assumptions" : "$Assumptions && " + active.map { "(\($0))" }.joined(separator: " && ")

        // Uses zero blocked symbols (`Symbol`, `Context`, `Attributes`, `ToExpression`, `Export`, `Import` are avoided).
        return """
        Module[{assumAll, exactReal, checkHeld, dummySym, symHead, domainNames, varsOf, unknownQ, assumParts, holdTogether, assumState, trusted, oneOf, allowedQ,
            stopAt, within, areaOf, sumOf, productOf, inert, hidden, apart, atPoint, checkOne},
          assumAll = \(localAssump);
          (* {position, is it an equation, left side, right side, statement}. Decimals are read as the exact numbers they stand
             for, so that both sides can be worked out to as many digits as it takes to tell them apart. *)
          exactReal[r_Real] := Which[
            r == 0, 0,
            Precision[r] =!= MachinePrecision, Sign[r] * FromDigits[RealDigits[r]],
            True, With[{d = RealDigits[r, 10, 15]}, Sign[r] * Round[FromDigits[d[[1]]] / 10] * 10^(d[[2]] - 14)]];
          checkHeld = Function[raw, Hold[raw] /. r_Real :> exactReal[r], HoldFirst][{
            \(stepEntries)}];
          symHead = Head[Unevaluated[dummySym]];
          (* What is asked for numerically is held back as well: worked out at once, it would be rounded to 16 digits. *)
          checkHeld = checkHeld //. {
            HoldPattern[NIntegrate[body_, ranges__List, ___Rule]] :> Integrate[body, ranges],
            HoldPattern[NSum[body_, ranges__List, ___Rule]] :> Sum[body, ranges],
            HoldPattern[NProduct[body_, ranges__List, ___Rule]] :> Product[body, ranges]};
          (* The host stops a script at 30 seconds, so everything here ends before that. *)
          stopAt = AbsoluteTime[] + 25;
          within = Function[{work, seconds, otherwise}, TimeConstrained[work, Max[0.05, Min[seconds, stopAt - AbsoluteTime[]]], otherwise], HoldAll];
          hidden = {};
          domainNames = {True, False, None, Null, Infinity, Indeterminate, Reals, Integers, Rationals, Complexes, Algebraics, Primes, Booleans,
            PositiveReals, NegativeReals, NonNegativeReals, NonPositiveReals, PositiveIntegers, NegativeIntegers, NonNegativeIntegers,
            NonPositiveIntegers, PositiveRationals, NegativeRationals, NonNegativeRationals, NonPositiveRationals};
          varsOf[expr_] := Join[
            DeleteDuplicates@Cases[{expr}, s_Subscript /; AllTrue[hidden, FreeQ[s, #] &], {0, Infinity}],
            DeleteDuplicates@Cases[{expr} /. _Subscript :> 1,
              s_ /; Head[Unevaluated[s]] === symHead && !NumericQ[s] && !MemberQ[domainNames, s] && !MemberQ[hidden, s], {0, Infinity}]];
          (* Can the assumptions hold together at all? If not, everything would follow from them. Each value of an unknown function,
             such as f[x], stands as a symbol of its own, with f[x] == f[y] wherever x == y. That loses nothing, so the answer is
             certain where Wolfram finds one: "clash", "fine" or else "unknown". *)
          assumParts = DeleteCases[DeleteDuplicates[If[Head[assumAll] === And, List @@ assumAll, {assumAll}]], True];
          assumAll = And @@ assumParts;
          unknownQ[e_] := !AtomQ[e] && With[{h = Head[e]}, If[Head[h] === symHead, !NameQ["System`" <> ToString[h]], Head[h] =!= Function]];
          holdTogether[parts_] := Module[{values, names, plain, links, all, vs, found},
            values = DeleteDuplicates@Cases[parts, _?unknownQ, {0, Infinity}];
            names = Table[Module[{value}, value], {Length[values]}];
            plain[e_] := e /. Thread[values -> names];
            links = If[Head[values[[#1]]] === Head[values[[#2]]] && Length[values[[#1]]] === Length[values[[#2]]],
              Or @@ Append[MapThread[Unequal, {plain[List @@ values[[#1]]], plain[List @@ values[[#2]]]}], names[[#1]] == names[[#2]]],
              True] & @@@ Subsets[Range[Length[values]], {2}];
            all = And @@ Join[plain[parts], links];
            Which[all === True, "fine", all === False, "clash", True,
              vs = varsOf[all];
              found = If[vs === {}, None, Quiet[FindInstance[all, vs]]];
              Which[found === {}, "clash", MatchQ[found, {{__Rule}}], "fine", True, "unknown"]]];
          assumState = TimeConstrained[holdTogether[assumParts], 2, "unknown"];
          If[assumState === "unknown" && TrueQ[TimeConstrained[AnyTrue[Subsets[assumParts, {1, 3}], holdTogether[#] === "clash" &], 2, False]],
            assumState = "clash"];
          (* Where that stays unknown, the assumptions that Wolfram can confirm together are the ones a proof may rest on. *)
          trusted = {};
          (* The loop's variable is one of the names above, as every one here must be, or it would take over a symbol of the user's. *)
          If[assumState === "unknown", TimeConstrained[
            Do[If[TimeConstrained[holdTogether[Append[trusted, oneOf]], 1, "unknown"] === "fine", AppendTo[trusted, oneOf]], {oneOf, assumParts}], 3]];
          allowedQ[rules_] := With[{met = Quiet[assumAll /. rules]},
            met =!= False && FreeQ[met, (Less | LessEqual | Greater | GreaterEqual | Inequality)[___, _Complex, ___]]];
          (* Integrals, sums and products that Wolfram leaves as they are. They are kept inert until every free symbol has its value,
             with a name of its own for each variable they run over, so that no value is put in for it. *)
          inert = {Integrate -> areaOf, Sum -> sumOf, Product -> productOf};
          apart[e_?AtomQ] := e;
          apart[h_[inner_, ranges__List, ___Rule]] := Module[{body = inner, lists = {ranges}, var, new, at},
            While[MatchQ[body, h[_, __List, ___Rule]], lists = Join[lists, Cases[List @@ Rest[body], _List]]; body = First[body]];
            Do[
              var = First[lists[[at]]]; new = Module[{bound}, bound]; AppendTo[hidden, new];
              body = body /. var -> new;
              lists = Join[Take[lists, at - 1], {ReplacePart[lists[[at]], 1 -> new]}, Drop[lists, at] /. var -> new],
              {at, Length[lists]}];
            h[apart[body], Sequence @@ (apart /@ lists)]] /; MemberQ[{areaOf, sumOf, productOf}, h];
          apart[e_] := apart /@ e;
          (* Their values, to 40 digits (20 over several variables). One that Wolfram warns about gives no number. *)
          atPoint[e_, rules_] := N[e /. rules /. {
            areaOf -> (Check[Quiet[NIntegrate[##, WorkingPrecision -> If[Length[{##}] == 2, 40, 20]], {NIntegrate::slwcon, NIntegrate::inumr}], Indeterminate] &),
            sumOf -> (If[FreeQ[{##}, DirectedInfinity], Sum[##], Check[NSum[##, WorkingPrecision -> 40], Indeterminate]] &),
            productOf -> (If[FreeQ[{##}, DirectedInfinity], Product[##], Check[NProduct[##, WorkingPrecision -> 40], Indeterminate]] &)}, 30];
          checkOne[step_] := Module[
            {tag, text, entry, isEquation, lhs, rhs, claim, safely, side, diff, numL, numR, rough, counted, size, sizes, simp, own, vars, given, reals, ints, negOnly, posOnly, signed, open, draw, near, same, paired,
              quick, settle, sample, point, under, bad = None, okPos = 0, okSigned = 0, okReal = 0, okComplex = 0},
            tag[t_] := "STEP|" <> ToString[step] <> "|" <> t;
            text[e_] := ToString[e, InputForm];
            If[assumState === "clash", Return[tag["CONTRADICTORY"]]];
            If[AbsoluteTime[] > stopAt, Return[tag["OUT_OF_TIME"]]];
            entry[k_, given_] := Block[{$Assumptions = given}, Quiet[ReleaseHold[Extract[checkHeld, {1, step, k}, Hold]]]];
            (* The same question under the trusted assumptions alone: that answer stands even if the others can't be met. *)
            safely[] := With[{given = And @@ trusted}, Quiet@within[
              FullSimplify[If[isEquation, entry[3, given] - entry[4, given] == 0, entry[5, given]], Assumptions -> given], 6, $Aborted]];
            isEquation = TrueQ[entry[2, True]];
            If[!isEquation,
              claim = entry[5, assumAll];
              If[claim === None, Return[tag["INCONCLUSIVE"]]];
              simp = Quiet@within[FullSimplify[claim, assumAll], 6, $Aborted];
              Return[tag[Which[
                TrueQ[simp], If[assumState === "fine" || TrueQ[safely[]], "VERIFIED", "VERIFIED_UNSURE"],
                simp === False && (assumState === "fine" || safely[] === False), "FALSE",
                True, "INCONCLUSIVE"]]]];
            (* An integral or sum that takes Wolfram too long is left inert too, for the numerical check. *)
            side[k_] := within[entry[k, assumAll], 8, Quiet[ReleaseHold[Extract[checkHeld, {1, step, k}, Hold] /. inert]]];
            lhs = side[3];
            rhs = side[4];
            diff = lhs - rhs;
            simp = Quiet@within[FullSimplify[diff == 0, assumAll], 6, $Aborted];
            If[TrueQ[simp], Return[tag[If[assumState === "fine" || TrueQ[safely[]], "VERIFIED", "VERIFIED_UNSURE"]]]];
            If[MatchQ[simp, ConditionalExpression[True, _]], Return[tag["HOLDS_IF:" <> text[Last[simp]]]]];
            (* With inexact numbers left, such as NIntegrate's, False may be down to rounding. *)
            If[simp === False && Precision[diff] === Infinity && (assumState === "fine" || safely[] === False), Return[tag["FALSE"]]];
            (* What the assumptions say of each symbol. "open" ones have no domain stated; "signed" ones are real, of either sign. *)
            {numL, numR} = apart /@ ({lhs, rhs} /. inert);
            rough = !FreeQ[{numL, numR}, areaOf | sumOf | productOf];
            own = varsOf[{numL, numR}];
            (* A sum or product runs up to a whole number. *)
            counted = Intersection[own, varsOf[Cases[{numL, numR}, (sumOf | productOf)[_, ranges__] :> {ranges}, {0, Infinity}]]];
            vars = DeleteDuplicates@Join[own, varsOf[assumParts]];
            given[c_] := Quiet@within[Simplify[c, assumAll], 1, c];
            reals = Select[vars, TrueQ[given[Element[#, Reals]]] &];
            ints = Select[vars, MemberQ[counted, #] || TrueQ[given[Element[#, Integers]]] &];
            negOnly = Select[vars, given[# > 0] === False &];
            posOnly = Select[vars, given[# < 0] === False &];
            open = Select[own, !MemberQ[reals, #] && !MemberQ[counted, #] &];
            signed = Select[own, MemberQ[reals, #] && !MemberQ[counted, #] && !MemberQ[negOnly, #] && !MemberQ[posOnly, #] &];
            draw[v_, flipped_, turned_] := If[MemberQ[ints, v], RandomInteger[{1, 7}], RandomReal[RandomChoice[{2, 1, 1} -> {{0.35, 4.65}, {0.02, 0.98}, {4., 20.}}]]] *
              Which[MemberQ[turned, v], Exp[I RandomReal[{-Pi, Pi}]], MemberQ[flipped, v] || MemberQ[negOnly, v], -1, True, 1];
            (* Two numbers agree when they differ by little next to their own size, however small or large that is. *)
            near[a_, b_, by_] := TrueQ[Abs[a - b] <= by * Max[Abs[a], Abs[b]]];
            (* The numbers to compare: item by item for lists, or every item with a single number such as 0. None if they aren't numbers. *)
            paired[a_, b_] := If[!AllTrue[Flatten[{a, b}], NumericQ], None, Which[
              Dimensions[a] === Dimensions[b], Transpose[{Flatten[{a}], Flatten[{b}]}],
              NumericQ[b], {#, b} & /@ Flatten[a],
              NumericQ[a], {a, #} & /@ Flatten[b],
              True, None]];
            (* At machine precision: True if every pair clearly agrees, False if one clearly doesn't, None if there are no numbers,
               and "unsure" where rounding may be to blame: for a small gap, or a side that may only be what is left of larger terms. *)
            quick[rules_] := Module[{lv = Quiet[N[numL /. rules]], rv = Quiet[N[numR /. rules]], pairs, clear},
              pairs = paired[lv, rv];
              If[pairs === None, Return[{None, lv, rv}]];
              clear = Select[pairs, Max[Abs[#]] > 10^-10 &];
              {Which[!AllTrue[clear, near[#[[1]], #[[2]], 10^-5] &], False,
                AllTrue[pairs, Min[Abs[#]] > 10^-10 && near[#[[1]], #[[2]], 10^-9] &], True,
                True, "unsure"], lv, rv}];
            (* The same pair to 30 digits. A difference with no digits left is zero as far as Wolfram can work it out. *)
            same[a_, b_] := With[{gap = Abs[a - b], larger = Max[Abs[a], Abs[b]]}, Which[
              a === b, True,
              Precision[larger] >= 10 && near[a, b, 10^-9], True,
              Precision[gap] === MachinePrecision, If[larger > 10^-10 && !near[a, b, 10^-5], False, None],
              Precision[gap] < 1, If[Accuracy[gap] >= 60, True, None],
              True, False]];
            (* What a side is made of, before its terms cancel: integrals and sums worked out numerically are off by a little next to that. *)
            size[e_Plus, rules_] := Total[size[#, rules] & /@ List @@ e];
            size[e_Times, rules_] := Times @@ (size[#, rules] & /@ List @@ e);
            size[e_, rules_] := Abs[atPoint[e, rules]];
            sizes[e_, rules_] := If[ListQ[e], sizes[#, rules] & /@ e, size[e, rules]];
            settle[rules_, {first_, lv_, rv_}] := Module[{exact = Rationalize[rules, 0], fine, pairs, found, scales},
              fine = Quiet@within[Block[{$MaxExtraPrecision = 400}, atPoint[#, exact] & /@ {numL, numR}], If[rough, 4, 1], None];
              pairs = If[fine === None, None, paired @@ fine];
              If[pairs === None, Return[{If[first === False, False, None], lv, rv}]];
              found = same @@ # & /@ pairs;
              If[rough && !AllTrue[found, TrueQ],
                scales = Quiet@within[paired[sizes[numL, exact], sizes[numR, exact]], 3, None];
                If[scales === None || Length[scales] =!= Length[pairs], Return[{None, lv, rv}]];
                found = MapThread[#1 === True || TrueQ[Abs[#2[[1]] - #2[[2]]] <= 10^-9 * Total[#3]] || (#1 /. True -> False) &, {found, pairs, scales}]];
              {Which[MemberQ[found, False], False, MemberQ[found, None], None, True, True], N[fine[[1]]], N[fine[[2]]]}];
            (* Counts the points where both sides agree and stops at the first where they don't. The symbols in "flips" are made
               negative one at a time, then together, then in random groups; those in "turned" take complex values. *)
            sample[flips_, turned_] := Module[{groups, count = 0, tries = 0, flipped, rules, got},
              groups = If[flips === {}, {{}}, Join[List /@ flips, {flips}, Table[RandomSample[flips, RandomInteger[{1, Length[flips]}]], 3]]];
              within[
                While[bad === None && count < If[own === {}, 1, Max[If[rough, 4, 8], Length[groups]]] && tries < 120,
                  tries++;
                  flipped = groups[[Mod[tries - 1, Length[groups]] + 1]];
                  rules = (# -> draw[#, flipped, turned]) & /@ vars;
                  If[allowedQ[rules],
                    got = If[rough, settle[rules, {None, None, None}], quick[rules]];
                    If[!rough && got[[1]] =!= None && got[[1]] =!= True, got = settle[rules, got]];
                    bad = If[got[[1]] === False, {rules, flipped, got[[2]], got[[3]]}, None];
                    If[got[[1]] === True, count++]]],
                If[rough, 5, 2], Null];
              count];
            point[] := If[own === {}, "const", StringRiffle[text /@ Select[bad[[1]], MemberQ[own, First[#]] &], ", "]] <>
              "|" <> text[bad[[3]]] <> "|" <> text[bad[[4]]];
            under[conds_] := With[{proved = SelectFirst[conds, TrueQ[Quiet@within[FullSimplify[diff == 0, assumAll && #], 2, False]] &, None]},
              If[proved === None, "|HELD|" <> text[Last[conds]], "|HOLDS|" <> text[proved]]];
            (* 1. Positive values, unless an assumption makes a symbol negative. *)
            okPos = sample[{}, {}];
            If[bad =!= None, Return[tag["COUNTEREXAMPLE:" <> point[]]]];
            (* 2. Both signs, for symbols stated to be real: a mismatch there breaks what the step claims. *)
            If[signed =!= {}, okSigned = sample[signed, {}]];
            If[bad =!= None, Return[tag["COUNTEREXAMPLE:" <> point[] <>
              If[okPos == 0, "", under[{And @@ (# >= 0 & /@ bad[[2]]), And @@ (# > 0 & /@ bad[[2]])}]]]]];
            (* 3. Negative, then complex values for symbols with no domain stated: a mismatch means that an assumption is missing. *)
            If[open =!= {}, okReal = sample[Join[open, signed], {}]];
            If[bad =!= None, Return[If[okPos + okSigned == 0, tag["COUNTEREXAMPLE:" <> point[]],
              With[{blamed = Replace[Select[bad[[2]], MemberQ[open, #] &], {} -> bad[[2]]]},
                tag["CONDITIONAL:" <> point[] <> under[{And @@ (# >= 0 & /@ blamed), And @@ (# > 0 & /@ blamed)}]]]]]];
            If[open =!= {}, okComplex = sample[signed, open]];
            If[bad =!= None, Return[If[okPos + okSigned + okReal == 0, tag["COUNTEREXAMPLE:" <> point[]],
              tag["CONDITIONAL:" <> point[] <> under[{And @@ (Element[#, Reals] & /@ open)}]]]]];
            tag[Which[
              okPos + okSigned + okReal + okComplex > 0,
                "NUMERIC_OK:" <> ToString[okPos + okSigned + okReal + okComplex] <> Which[
                  (signed =!= {} && okSigned == 0) || (open =!= {} && okReal == 0), "|POSITIVE",
                  open =!= {} && okComplex == 0, "|REAL",
                  True, ""],
              Quiet@TrueQ[within[PossibleZeroQ[diff], 2, False]], "ZERO_TEST",
              True, "INCONCLUSIVE"]]
          ];
          StringRiffle[BlockRandom[SeedRandom[1]; checkOne[#]] & /@ Range[\(steps.count)], "\\n"]
        ]
        """
    }

    /// Reads the script's answer into one verdict per planned step.
    ///
    /// A step passes only if it holds under the assumptions as stated. A mismatch at a point they allow makes it inconsistent,
    /// so with x ∈ ℝ, √(x²) = x is wrong at x = -2. A mismatch that needs a value the writer never spoke of, such as a negative
    /// x when nothing is said of x, makes it a warning that names the missing assumption: the step may well be right as meant.
    static func parseVerificationOutput(_ text: String, planned: [PlannedStep], assumptions: [MathAssumption]) -> [DerivationCheck.Step] {
        var normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("\""), normalized.hasSuffix("\""), normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast())
        }
        normalized = normalized
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")

        var tagsByPosition: [Int: String] = [:]
        for rawLine in normalized.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard line.hasPrefix("STEP|") else { continue }
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let position = Int(parts[1]) else { continue }
            tagsByPosition[position] = String(parts[2])
        }

        return planned.enumerated().map { offset, step in
            let tag = tagsByPosition[offset + 1] ?? "INCONCLUSIVE"
            let verdict: DerivationCheck.Verdict
            var note = step.note
            func add(_ message: String) { note = note.isEmpty ? message : "\(note) \(message)" }

            if tag == "VERIFIED" {
                verdict = step.isApproximation ? .warning : .verified
                if step.isApproximation && note.isEmpty {
                    note = String(localized: "Approximation step.")
                }
            } else if tag == "VERIFIED_UNSURE" {
                verdict = .warning
                add(String(localized: "Proved, but Wolfram couldn't confirm that the assumptions can all hold together."))
            } else if tag == "FALSE" {
                verdict = .inconsistent
                if note.isEmpty {
                    note = String(localized: "Expression is not algebraically equivalent under the active assumptions.")
                }
            } else if tag.hasPrefix("COUNTEREXAMPLE:") {
                verdict = .inconsistent
                let fields = fields(of: tag)
                if fields.count >= 3 {
                    add(String(localized: "Counterexample at \(fields[0]): LHS = \(fields[1]), RHS = \(fields[2])."))
                }
                if fields.count == 5 {
                    add(fields[3] == "HOLDS"
                        ? String(localized: "It holds for \(fields[4]), but not for every value the assumptions allow.")
                        : String(localized: "It held at the sampled points with \(fields[4]), but not for every value the assumptions allow."))
                }
            } else if tag.hasPrefix("CONDITIONAL:") {
                verdict = .warning
                let fields = fields(of: tag)
                if fields.count == 5 {
                    add(fields[3] == "HOLDS"
                        ? String(localized: "Holds for \(fields[4]), which no assumption states.")
                        : String(localized: "Held at the sampled points with \(fields[4]), which no assumption states."))
                    add(String(localized: "It fails at \(fields[0]): LHS = \(fields[1]), RHS = \(fields[2])."))
                }
            } else if tag.hasPrefix("HOLDS_IF:") {
                verdict = .warning
                add(String(localized: "Holds for \(fields(of: tag).joined(separator: "|")), which no assumption states."))
            } else if tag == "OUT_OF_TIME" {
                verdict = .inconclusive
                add(String(localized: "The steps before it used up the time Wolfram gets for one check. Check this step by itself."))
            } else if tag == "CONTRADICTORY" {
                verdict = .inconclusive
                add(String(localized: "The assumptions contradict each other, so nothing was checked."))
            } else if tag.hasPrefix("NUMERIC_OK:") || tag == "ZERO_TEST" {
                if step.isApproximation {
                    verdict = .warning
                    if note.isEmpty { note = String(localized: "Approximation step.") }
                } else {
                    verdict = .numericallyConsistent
                    if tag == "ZERO_TEST" {
                        add(String(localized: "Wolfram's zero test, which can go by a heuristic, finds no difference; this is not a proof."))
                    } else {
                        let fields = fields(of: tag)
                        add(String(localized: "Numerically consistent across \(fields[0]) test point(s); symbolic simplification inconclusive."))
                        if fields.last == "POSITIVE" {
                            add(String(localized: "Only positive values could be evaluated."))
                        } else if fields.last == "REAL" {
                            add(String(localized: "Only real values could be evaluated."))
                        }
                    }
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
                wolframCode: step.isCheckable ? buildBatchVerificationCode(steps: [step], assumptions: assumptions) : nil
            )
        }
    }

    /// The `|`-separated fields after a tag's name.
    private static func fields(of tag: String) -> [String] {
        guard let colon = tag.firstIndex(of: ":") else { return [] }
        return tag[tag.index(after: colon)...].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    }

    /// A plan's steps and what they are checked under. The script, what the host is sent and what the result records are all
    /// read from here, so they can't come from different plans.
    struct Verification: Sendable {
        let plan: DerivationPlan
        /// The user's own assumptions, then the ones the plan adds.
        let assumptions: [MathAssumption]
        let code: String
        var hostAssumptions: [String] { assumptions.map(\.wolfram) }

        init(plan: DerivationPlan, active: [MathAssumption]) {
            self.plan = plan
            assumptions = MathAssumptions.merged(active + plan.assumptions).filter(\.enabled)
            code = MathCheckService.buildBatchVerificationCode(steps: plan.steps, assumptions: assumptions)
        }
    }

    /// Runs a plan's checks with `run`. If its expressions fail in Wolfram, asks `replan` once for a fixed plan and checks that
    /// under its own assumptions. Throws when the assumptions contradict each other.
    static func verify(_ plan: DerivationPlan, active: [MathAssumption],
                       isolation: isolated (any Actor)? = #isolation,
                       run: (_ code: String, _ assumptions: [String]) async throws -> String,
                       replan: (WolframHost.Failure) async throws -> DerivationPlan?) async throws -> (verification: Verification, steps: [DerivationCheck.Step]) {
        var verification = Verification(plan: plan, active: active)
        var output: String
        do {
            output = try await run(verification.code, verification.hostAssumptions)
        } catch let failure as WolframHost.Failure where failure.fromCode {
            guard let fixed = try await replan(failure), fixed.problem == nil, !fixed.steps.isEmpty else { throw failure }
            verification = Verification(plan: fixed, active: active)
            output = try await run(verification.code, verification.hostAssumptions)
        }
        if output.contains("|CONTRADICTORY") {
            throw Failure(message: contradictionMessage(verification.assumptions, active: active))
        }
        let steps = parseVerificationOutput(output, planned: verification.plan.steps, assumptions: verification.assumptions)
        return (verification, steps)
    }

    /// Names the assumptions that can't all hold, and which of them the model added, since the user has not seen those.
    static func contradictionMessage(_ assumptions: [MathAssumption], active: [MathAssumption]) -> String {
        let own = Set(active.map { MathAssumptions.normalizedKey($0.wolfram) })
        let list = assumptions.map(\.wolfram).joined(separator: ", ")
        let added = assumptions.map(\.wolfram).filter { !own.contains(MathAssumptions.normalizedKey($0)) }
        var message = String(localized: "The assumptions contradict each other, so any step would pass. Nothing was checked. Assumptions: \(list).")
        if !added.isEmpty {
            message += " " + String(localized: "Read from the writing by the model: \(added.joined(separator: ", ")).")
        }
        return message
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

        guard let plan else {
            throw Failure(message: String(localized: "Couldn't parse the derivation."))
        }

        let (verification, steps) = try await verify(plan, active: active) { code, assumptions in
            try await WolframHost.run(code, assumptions: assumptions).text
        } replan: { failure in
            // Ask the thinking model once to fix any malformed Wolfram expressions in the planned steps.
            let prompt = base + "\n\nYour planned expressions failed in Wolfram: \(failure.message)\nFix lhs_wl / rhs_wl / predicate_wl and reply with JSON only."
            let reply = try await DeepThinker.askForWolfram(question: prompt, pictures: ink, seen: seen, brief: derivationCheckBrief)
            wolframModel = reply.model
            return parseDerivationPlan(in: reply.text)
        }

        return DerivationCheck(
            equations: verification.plan.equations,
            steps: steps,
            assumptions: verification.assumptions,
            inkRegion: region,
            inkFingerprint: fingerprint,
            checkedAt: .now,
            wolframModel: wolframModel
        )
    }
}
