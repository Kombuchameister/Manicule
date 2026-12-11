import Foundation

/// Where an assumption lives: only on one page, or across the whole notebook.
enum AssumptionScope: String, Sendable, Hashable, CaseIterable {
    case page, notebook
}

/// One mathematical assumption attached to a page or notebook, carrying both a TeX label for display and a
/// Wolfram Language predicate for computation and verification.
struct MathAssumption: Sendable, Hashable, Identifiable {
    var id: UUID = UUID()
    /// TeX display without dollar signs, e.g. `"m > 0"` or `"n \\in \\mathbb{Z}"`.
    var label: String
    /// Wolfram Language predicate, e.g. `"m > 0"` or `"Element[n, Integers]"`.
    var wolfram: String
    var enabled: Bool = true

    init(id: UUID = UUID(), label: String, wolfram: String, enabled: Bool = true) {
        self.id = id
        self.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        self.wolfram = wolfram.trimmingCharacters(in: .whitespacesAndNewlines)
        self.enabled = enabled
    }

    init?(json: JSONValue) {
        guard let object = json.objectValue,
              let label = object["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty,
              let wolfram = object["wolfram"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !wolfram.isEmpty else {
            return nil
        }
        self.id = object["id"]?.uuidValue ?? UUID()
        self.label = label
        self.wolfram = wolfram
        self.enabled = object["enabled"]?.boolValue ?? true
    }

    var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id.uuidString),
            "label": .string(label),
            "wolfram": .string(wolfram),
        ]
        if !enabled { object["enabled"] = .bool(false) }
        return .object(object)
    }

    /// The label wrapped for `TeXText`, e.g. `"$m > 0$"`.
    var tex: String { "$\(label)$" }
}

/// Helpers for storing, deduplicating, parsing, and formatting `MathAssumption` lists.
enum MathAssumptions {
    private static let storageKey = "assumptions"

    enum Predicate: String, CaseIterable, Identifiable, Sendable {
        case positive
        case nonNegative
        case real
        case integer
        case natural
        case nonZero
        case negative

        var id: String { rawValue }

        var title: String {
            switch self {
            case .positive: "> 0"
            case .nonNegative: "≥ 0"
            case .real: "∈ ℝ"
            case .integer: "∈ ℤ"
            case .natural: "∈ ℕ"
            case .nonZero: "≠ 0"
            case .negative: "< 0"
            }
        }

        func assumption(tex: String, wolfram: String) -> MathAssumption {
            switch self {
            case .positive:
                MathAssumption(label: "\(tex) > 0", wolfram: "\(wolfram) > 0")
            case .nonNegative:
                MathAssumption(label: "\(tex) \\ge 0", wolfram: "\(wolfram) >= 0")
            case .real:
                MathAssumption(label: "\(tex) \\in \\mathbb{R}", wolfram: "Element[\(wolfram), Reals]")
            case .integer:
                MathAssumption(label: "\(tex) \\in \\mathbb{Z}", wolfram: "Element[\(wolfram), Integers]")
            case .natural:
                MathAssumption(label: "\(tex) \\in \\mathbb{N}", wolfram: "Element[\(wolfram), PositiveIntegers]")
            case .nonZero:
                MathAssumption(label: "\(tex) \\neq 0", wolfram: "\(wolfram) != 0")
            case .negative:
                MathAssumption(label: "\(tex) < 0", wolfram: "\(wolfram) < 0")
            }
        }
    }

    /// Reads assumptions from a manifest or page `extra` dictionary.
    static func read(_ extra: [String: JSONValue]) -> [MathAssumption] {
        guard let values = extra[storageKey]?.arrayValue else { return [] }
        return merged(values.compactMap(MathAssumption.init(json:)))
    }

    /// Writes assumptions back into `extra`, keeping any unreadable entries from newer versions untouched.
    static func write(_ list: [MathAssumption], to extra: inout [String: JSONValue]) {
        let cleaned = merged(list)
        if let current = extra[storageKey], current.arrayValue == nil, cleaned.isEmpty { return }
        let unreadable = extra[storageKey]?.arrayValue?.filter { MathAssumption(json: $0) == nil } ?? []
        let all = cleaned.map(\.json) + unreadable
        extra[storageKey] = all.isEmpty ? nil : .array(all)
    }

    /// Canonical key for deduplicating two assumptions with identical Wolfram predicates.
    static func normalizedKey(_ wolfram: String) -> String {
        wolfram.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Deduplicates by `normalizedKey`, keeping the first occurrence and dropping empty entries.
    static func merged(_ list: [MathAssumption]) -> [MathAssumption] {
        var seen = Set<String>()
        var result: [MathAssumption] = []
        for item in list {
            let label = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let wolfram = item.wolfram.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !wolfram.isEmpty else { continue }
            let key = normalizedKey(wolfram)
            guard seen.insert(key).inserted else { continue }
            result.append(MathAssumption(id: item.id, label: label, wolfram: wolfram, enabled: item.enabled))
        }
        return result
    }

    /// Enabled notebook and page assumptions combined, page entries overriding duplicates if needed.
    static func effective(notebook: [MathAssumption], page: [MathAssumption]) -> [MathAssumption] {
        merged((notebook + page).filter(\.enabled))
    }

    // MARK: Symbol & Freeform Parsing

    private static let greekTable: [(word: String, unicode: String, tex: String, wl: String)] = [
        ("alpha", "α", "\\alpha", "\\[Alpha]"),
        ("beta", "β", "\\beta", "\\[Beta]"),
        ("gamma", "γ", "\\gamma", "\\[Gamma]"),
        ("delta", "δ", "\\delta", "\\[Delta]"),
        ("epsilon", "ε", "\\epsilon", "\\[Epsilon]"),
        ("varepsilon", "ϵ", "\\varepsilon", "\\[CurlyEpsilon]"),
        ("zeta", "ζ", "\\zeta", "\\[Zeta]"),
        ("eta", "η", "\\eta", "\\[Eta]"),
        ("theta", "θ", "\\theta", "\\[Theta]"),
        ("iota", "ι", "\\iota", "\\[Iota]"),
        ("kappa", "κ", "\\kappa", "\\[Kappa]"),
        ("lambda", "λ", "\\lambda", "\\[Lambda]"),
        ("mu", "μ", "\\mu", "\\[Mu]"),
        ("nu", "ν", "\\nu", "\\[Nu]"),
        ("xi", "ξ", "\\xi", "\\[Xi]"),
        ("pi", "π", "\\pi", "\\[Pi]"),
        ("rho", "ρ", "\\rho", "\\[Rho]"),
        ("sigma", "σ", "\\sigma", "\\[Sigma]"),
        ("tau", "τ", "\\tau", "\\[Tau]"),
        ("upsilon", "υ", "\\upsilon", "\\[Upsilon]"),
        ("phi", "φ", "\\phi", "\\[Phi]"),
        ("varphi", "ϕ", "\\varphi", "\\[CurlyPhi]"),
        ("chi", "χ", "\\chi", "\\[Chi]"),
        ("psi", "ψ", "\\psi", "\\[Psi]"),
        ("omega", "ω", "\\omega", "\\[Omega]"),
        ("Gamma", "Γ", "\\Gamma", "\\[CapitalGamma]"),
        ("Delta", "Δ", "\\Delta", "\\[CapitalDelta]"),
        ("Theta", "Θ", "\\Theta", "\\[CapitalTheta]"),
        ("Lambda", "Λ", "\\Lambda", "\\[CapitalLambda]"),
        ("Xi", "Ξ", "\\Xi", "\\[CapitalXi]"),
        ("Pi", "Π", "\\Pi", "\\[CapitalPi]"),
        ("Sigma", "Σ", "\\Sigma", "\\[CapitalSigma]"),
        ("Phi", "Φ", "\\Phi", "\\[CapitalPhi]"),
        ("Psi", "Ψ", "\\Psi", "\\[CapitalPsi]"),
        ("Omega", "Ω", "\\Omega", "\\[CapitalOmega]"),
        ("hbar", "ħ", "\\hbar", "\\[HBar]"),
    ]

    /// Parses comma- or semicolon-separated symbol names (`m, omega, Lambda, k_E`) into `(tex, wolfram)` pairs.
    static func parseSymbols(_ raw: String) -> [(tex: String, wolfram: String)] {
        raw.split { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .compactMap(parseSingleSymbol)
    }

    /// Strict symbol-list parser: replaces `" and "` / `", and "` with `","` and returns `nil` if any token fails.
    private static func parseAllSymbols(_ raw: String) -> [(tex: String, wolfram: String)]? {
        var normalized = raw
        for pattern in [#"(?i)\s*,\s*and\s+"#, #"(?i)\s+and\s+"#] {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: (normalized as NSString).length)
                normalized = regex.stringByReplacingMatches(in: normalized, range: range, withTemplate: ",")
            }
        }
        let segments = normalized.split(omittingEmptySubsequences: false) { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty }) else { return nil }
        var pairs: [(tex: String, wolfram: String)] = []
        pairs.reserveCapacity(segments.count)
        for segment in segments {
            guard let pair = parseSingleSymbol(segment) else { return nil }
            pairs.append(pair)
        }
        return pairs
    }

    static func parseSingleSymbol(_ token: String) -> (tex: String, wolfram: String)? {
        var s = token.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("$") && s.hasSuffix("$") && s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty else { return nil }

        // Split subscript if present: e.g. k_E or k_{E} or \omega_0
        if let underscore = s.firstIndex(of: "_"), underscore > s.startIndex, s.index(after: underscore) < s.endIndex {
            let baseRaw = String(s[..<underscore]).trimmingCharacters(in: .whitespacesAndNewlines)
            var subRaw = String(s[s.index(after: underscore)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if subRaw.hasPrefix("{"), subRaw.hasSuffix("}"), subRaw.count >= 2 {
                subRaw = String(subRaw.dropFirst().dropLast())
            }
            guard let base = mapAtom(baseRaw), !subRaw.isEmpty else { return nil }
            let cleanSub = subRaw.replacingOccurrences(of: "\"", with: "")
            let wlSub = Int(cleanSub) != nil ? cleanSub : "\"\(cleanSub)\""
            return ("\(base.tex)_{\(subRaw)}", "Subscript[\(base.wolfram), \(wlSub)]")
        }

        return mapAtom(s)
    }

    private static func mapAtom(_ raw: String) -> (tex: String, wolfram: String)? {
        let stripped = raw.hasPrefix("\\") ? String(raw.dropFirst()) : raw
        if let entry = greekTable.first(where: { $0.word == stripped || $0.unicode == raw }) {
            return (entry.tex, entry.wl)
        }
        // Only allow plain identifier characters so invalid syntax isn't turned into a symbol.
        let allowed = CharacterSet.alphanumerics
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return (raw, raw)
    }

    /// Builds one `MathAssumption` per symbol in `symbols` with `predicate`.
    static func build(symbols: String, predicate: Predicate) -> [MathAssumption] {
        parseSymbols(symbols).map { predicate.assumption(tex: $0.tex, wolfram: $0.wolfram) }
    }

    /// Parses a direct inequality or element expression (`0 < x < 1`, `a >= b`, `x ≠ 0`, `n ∈ ℤ`) into a `MathAssumption`.
    static func fromFreeform(_ raw: String) -> MathAssumption? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("$") && text.hasSuffix("$") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, !text.contains(","), !text.contains(";") else { return nil }

        // Check `symbols <op> 0` or `symbols ∈ set` shorthand first (e.g. "m, ω > 0", "n ∈ ℤ").
        if let shorthand = parseShorthandStatement(text) {
            return shorthand.count == 1 ? shorthand.first : nil
        }

        // Direct relational expression like "0 < x < 1" or "a ≥ b".
        let relOperators = ["<=", ">=", "!=", "==", "\\le", "\\ge", "\\neq", "≤", "≥", "≠", "<", ">"]
        guard relOperators.contains(where: { text.contains($0) }) else { return nil }

        var label = text
            .replacingOccurrences(of: ">=", with: "\\ge")
            .replacingOccurrences(of: "<=", with: "\\le")
            .replacingOccurrences(of: "!=", with: "\\neq")
            .replacingOccurrences(of: "≥", with: "\\ge")
            .replacingOccurrences(of: "≤", with: "\\le")
            .replacingOccurrences(of: "≠", with: "\\neq")

        var wolfram = text
            .replacingOccurrences(of: "\\ge", with: ">=")
            .replacingOccurrences(of: "\\le", with: "<=")
            .replacingOccurrences(of: "\\neq", with: "!=")
            .replacingOccurrences(of: "≥", with: ">=")
            .replacingOccurrences(of: "≤", with: "<=")
            .replacingOccurrences(of: "≠", with: "!=")

        for entry in greekTable {
            label = label.replacingOccurrences(of: entry.unicode, with: entry.tex)
            wolfram = wolfram.replacingOccurrences(of: entry.unicode, with: entry.wl)
            wolfram = replaceLaTeXCommand(entry.word, in: wolfram, with: entry.wl)
            wolfram = replaceStandaloneWord(entry.word, in: wolfram, with: entry.wl)
        }

        // Convert simple `k_E` tokens inside wolfram form to Subscript[k, "E"]
        wolfram = replaceSubscripts(in: wolfram)

        return MathAssumption(label: label, wolfram: wolfram)
    }

    /// Parses comma- or newline-separated assumption lines locally; tolerates unparsed trailing/extra clauses.
    static func parseLocal(_ text: String) -> [MathAssumption] {
        parseLocalCore(text).assumptions
    }

    /// Strict local parser for `MathCheckService`: returns `nil` unless every non-empty clause parsed completely.
    static func parseLocalStrict(_ text: String) -> [MathAssumption]? {
        let result = parseLocalCore(text)
        return result.complete && !result.assumptions.isEmpty ? result.assumptions : nil
    }

    private static func parseLocalCore(_ text: String) -> (assumptions: [MathAssumption], complete: Bool) {
        let cleaned = stripLaTeXBoilerplate(text)
        let roughParts = cleaned
            .components(separatedBy: CharacterSet(charactersIn: "\n;"))
            .map { stripLeadInWords($0) }
            .filter { !$0.isEmpty }

        guard !roughParts.isEmpty else { return ([], false) }

        var out: [MathAssumption] = []
        var complete = true
        for part in roughParts {
            if let multi = parseShorthandStatement(part) {
                out.append(contentsOf: multi)
            } else if let single = fromFreeform(part) {
                out.append(single)
            } else {
                // Maybe comma-separated standalone statements like "a > 0, b < 1"
                let commaParts = part.split(separator: ",")
                    .map { stripLeadInWords(String($0)) }
                    .filter { !$0.isEmpty }
                if commaParts.count > 1 {
                    var parsedSub: [MathAssumption] = []
                    var allOK = true
                    for sub in commaParts {
                        if let m = parseShorthandStatement(sub) {
                            parsedSub.append(contentsOf: m)
                        } else if let f = fromFreeform(sub) {
                            parsedSub.append(f)
                        } else {
                            allOK = false
                        }
                    }
                    if allOK, !parsedSub.isEmpty {
                        out.append(contentsOf: parsedSub)
                    } else {
                        complete = false
                    }
                } else {
                    complete = false
                }
            }
        }
        return (merged(out), complete)
    }

    private static func stripLaTeXBoilerplate(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")] {
            if s.hasPrefix(open) && s.hasSuffix(close) && s.count > open.count + close.count {
                s = String(s.dropFirst(open.count).dropLast(close.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for env in ["\\begin{aligned}", "\\end{aligned}", "\\begin{align*}", "\\end{align*}", "\\begin{align}", "\\end{align}"] {
            s = s.replacingOccurrences(of: env, with: "\n")
        }
        s = s.replacingOccurrences(of: "&", with: " ")

        // Replace LaTeX line breaks (`\\` or `\\[4pt]`) with newlines, without touching single-backslash commands like `\omega`.
        if let brRegex = try? NSRegularExpression(pattern: #"\\\\(?:\[[^\]]*\])?"#) {
            let range = NSRange(location: 0, length: (s as NSString).length)
            s = brRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "\n")
        }

        // Strip LaTeX spacing commands BEFORE splitting on semicolons so `\;` is not treated as `;`.
        for spacing in ["\\qquad", "\\quad", "\\;", "\\:", "\\,", "\\!", "~"] {
            s = s.replacingOccurrences(of: spacing, with: " ")
        }

        // Unwrap `\text{...}` / `\textrm{...}` / `\mathrm{...}` / `\textbf{...}` / `\mbox{...}` lead-ins and connectors.
        if let textRegex = try? NSRegularExpression(pattern: #"\\(?:text|textrm|mathrm|textbf|mbox)\{([^{}]*)\}"#) {
            let ns = s as NSString
            let matches = textRegex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                let leadStarts = ["let ", "assume ", "suppose ", "where ", "given ", "for ", "with ", "take ", "set "]
                let leadExact = Set(["let", "assume", "suppose", "where", "given", "for", "for all", "with", "take", "set", "such that", ",", ":", ""])
                let mutable = NSMutableString(string: s)
                for match in matches.reversed() {
                    let inner = ns.substring(with: match.range(at: 1))
                    let trimmed = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = trimmed.lowercased()
                    if lower == "and" || trimmed == ";" {
                        mutable.replaceCharacters(in: match.range, with: " ; ")
                    } else if leadExact.contains(lower) || leadStarts.contains(where: { lower.hasPrefix($0) }) {
                        mutable.replaceCharacters(in: match.range, with: " \(trimmed) ")
                    }
                }
                s = mutable as String
            }
        }
        return s
    }

    private static func stripLeadInWords(_ clause: String) -> String {
        var s = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["for all ", "such that ", "let ", "assume ", "suppose ", "where ", "given ", "for ", "with ", "take ", "set ", "and "]
        var changed = true
        while changed {
            changed = false
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            for sym in ["\\forall", "∀", ":", ",", ";"] {
                if s.hasPrefix(sym) {
                    s = String(s.dropFirst(sym.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
            let lower = s.lowercased()
            for prefix in prefixes where lower.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
            if s.hasSuffix(".") || s.hasSuffix(",") {
                s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }
        return s
    }

    private static func parseShorthandStatement(_ text: String) -> [MathAssumption]? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("$") && s.hasSuffix("$") && s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        s = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        s = s.replacingOccurrences(of: "\\in\\mathbb", with: "\\in \\mathbb")

        let suffixes: [(patterns: [String], predicate: Predicate)] = [
            (["\\in \\mathbb{R}_{> 0}", "\\in \\mathbb{R}_{>0}", "\\in \\mathbb{R}^{+}", "\\in \\mathbb{R}^+", "\\in \\mathbb{R}_{+}", "\\in \\mathbb{R}_+", "> 0", ">0"], .positive),
            (["\\in \\mathbb{R}_{\\geq 0}", "\\in \\mathbb{R}_{\\ge 0}", "\\geq 0", "\\ge 0", ">= 0", ">=0", "≥ 0", "≥0"], .nonNegative),
            (["\\in \\mathbb{R}_{< 0}", "\\in \\mathbb{R}_{<0}", "< 0", "<0"], .negative),
            (["\\neq 0", "\\ne 0", "!= 0", "!=0", "≠ 0", "≠0"], .nonZero),
            (["\\in \\mathbb{Z}_{> 0}", "\\in \\mathbb{Z}_{>0}", "\\in \\mathbb{Z}^{+}", "\\in \\mathbb{Z}^+", "\\in \\mathbb{N}", "\\in \\mathbb N", "\\in N", "∈ ℕ"], .natural),
            (["\\in \\mathbb{R}", "\\in \\mathbb R", "\\in R", "∈ ℝ"], .real),
            (["\\in \\mathbb{Z}", "\\in \\mathbb Z", "\\in Z", "∈ ℤ"], .integer),
        ]
        for (patterns, predicate) in suffixes {
            for pat in patterns where s.hasSuffix(pat) {
                let head = String(s.dropLast(pat.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let pairs = parseAllSymbols(head) {
                    return pairs.map { predicate.assumption(tex: $0.tex, wolfram: $0.wolfram) }
                }
            }
        }
        return nil
    }

    private static func replaceLaTeXCommand(_ word: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\\\\\Q\(word)\\E(?![A-Za-z0-9])") else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }

    private static func replaceStandaloneWord(_ word: String, in text: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9\\\\\\[])\\Q\(word)\\E(?![A-Za-z0-9\\]])") else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }

    private static func replaceSubscripts(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\\b([A-Za-z]+)_(\\{[^}]+\\}|[A-Za-z0-9]+)") else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let base = ns.substring(with: match.range(at: 1))
            var sub = ns.substring(with: match.range(at: 2))
            if sub.hasPrefix("{"), sub.hasSuffix("}"), sub.count >= 2 {
                sub = String(sub.dropFirst().dropLast())
            }
            let wlSub = Int(sub) != nil ? sub : "\"\(sub)\""
            mutable.replaceCharacters(in: match.range, with: "Subscript[\(base), \(wlSub)]")
        }
        return mutable as String
    }

    // MARK: Prompt & Copy Helpers

    /// Concise prompt context listing active assumptions for `DeepThinker` / `MathCheckService`.
    static func promptContext(_ assumptions: [MathAssumption]) -> String {
        let active = assumptions.filter(\.enabled)
        guard !active.isEmpty else { return "" }
        let items = active.map { "\($0.label) (Wolfram: \($0.wolfram))" }.joined(separator: "; ")
        return "Active assumptions for this page/notebook (already active in Wolfram's $Assumptions; match these symbol names): \(items)."
    }

    /// Wraps standalone Wolfram Language with `Assuming[{...}, code]` when copied out to Mathematica.
    static func wrappedForCopy(code: String, assumptions: [MathAssumption]) -> String {
        let active = assumptions.filter(\.enabled).map(\.wolfram).filter { !$0.isEmpty }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !active.isEmpty, !trimmed.isEmpty, !trimmed.hasPrefix("Assuming[") else { return code }
        let preds = active.count == 1 ? active[0] : "{\(active.joined(separator: ", "))}"
        return "Assuming[\(preds), \(trimmed)]"
    }

    /// Appends unstated plan assumptions onto a result's TeX when Wolfram did not already emit a `ConditionalExpression`.
    static func appendUnstatedConditions(to tex: String, condition: MathAssumption?,
                                         planAssumptions: [MathAssumption], active: [MathAssumption]) -> String {
        let trimmed = tex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, condition == nil, !trimmed.contains("\\text{for ") else { return tex }
        let activeKeys = Set(active.filter(\.enabled).map { normalizedKey($0.wolfram) })
        let unstated = merged(planAssumptions).filter { !activeKeys.contains(normalizedKey($0.wolfram)) }
        guard !unstated.isEmpty else { return tex }
        let condText = unstated.map(\.label).joined(separator: ",\\; ")
        return "\(trimmed)\\quad \\text{for } \(condText)"
    }
}

// MARK: - Manifest, Page & Document Extensions

extension NotebookManifest {
    /// Domain assumptions shared across the notebook.
    var assumptions: [MathAssumption] {
        get { MathAssumptions.read(extra) }
        set { MathAssumptions.write(newValue, to: &extra) }
    }
}

extension NotebookPage {
    /// Domain assumptions scoped to this page.
    var assumptions: [MathAssumption] {
        get { MathAssumptions.read(extra) }
        set { MathAssumptions.write(newValue, to: &extra) }
    }
}
