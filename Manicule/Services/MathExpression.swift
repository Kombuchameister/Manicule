import Foundation

/// A function of x, read from what a person types or writes: `x^2 - 4`, `2sin(3x)`, `y = e^(-x)`, `f(x) = |x| - 1`.
/// Multiplication may be left out between a number, x, a constant, a function or a bracket. Thread-safe.
struct MathExpression: Sendable, Hashable {
    indirect enum Node: Sendable, Hashable {
        case number(Double)
        case x
        case negate(Node)
        case binary(Character, Node, Node)
        case function(String, Node)
    }

    let source: String
    let root: Node

    struct ParseError: Error, Equatable {
        let message: String
    }

    static let functions: [String: @Sendable (Double) -> Double] = [
        "sin": sin, "cos": cos, "tan": tan,
        "sec": { 1 / cos($0) }, "csc": { 1 / sin($0) }, "cot": { 1 / tan($0) },
        "asin": asin, "acos": acos, "atan": atan, "arcsin": asin, "arccos": acos, "arctan": atan,
        "sinh": sinh, "cosh": cosh, "tanh": tanh,
        "exp": exp, "ln": log, "log": log10, "log10": log10, "log2": log2, "lg": log10,
        "sqrt": { $0.squareRoot() }, "cbrt": cbrt, "abs": abs, "floor": { $0.rounded(.down) }, "ceil": { $0.rounded(.up) },
        "sign": { $0 > 0 ? 1 : $0 < 0 ? -1 : 0 }, "sgn": { $0 > 0 ? 1 : $0 < 0 ? -1 : 0 },
    ]
    static let constants: [String: Double] = ["pi": .pi, "e": M_E, "tau": 2 * .pi]
    /// Every name, longest first, so a run of letters splits into the longest names that fit: `xsinx` is x·sin(x).
    private static let names = (Array(functions.keys) + Array(constants.keys) + ["x"]).sorted { $0.count > $1.count }

    init(_ text: String) throws {
        let body = Self.rightSide(of: Self.normalized(text))
        var parser = Parser(tokens: try Self.tokens(body))
        root = try parser.parse()
        source = body.trimmingCharacters(in: .whitespaces)
    }

    func callAsFunction(_ x: Double) -> Double { Self.evaluate(root, x) }

    private static func evaluate(_ node: Node, _ x: Double) -> Double {
        switch node {
        case .number(let value): return value
        case .x: return x
        case .negate(let inner): return -evaluate(inner, x)
        case .function(let name, let inner): return functions[name]?(evaluate(inner, x)) ?? .nan
        case .binary(let op, let a, let b):
            let left = evaluate(a, x), right = evaluate(b, x)
            switch op {
            case "+": return left + right
            case "-": return left - right
            case "*": return left * right
            case "/": return left / right
            case "^":
                // A negative number to an odd root's power, as in x^(1/3), is real.
                if left < 0, right.rounded() != right, let odd = oddRoot(right) { return -pow(-left, odd) }
                return pow(left, right)
            default: return .nan
            }
        }
    }

    /// The power again when it is p/q with q odd, so a negative base has a real result.
    private static func oddRoot(_ power: Double) -> Double? {
        for q in stride(from: 3, through: 15, by: 2) {
            let p = power * Double(q)
            if abs(p - p.rounded()) < 1e-9 { return power }
        }
        return nil
    }

    // MARK: Reading

    /// Signs and symbols as people write them, made into the ones the parser reads.
    static func normalized(_ text: String) -> String {
        var text = text
        let swaps: [(String, String)] = [("−", "-"), ("–", "-"), ("·", "*"), ("×", "*"), ("÷", "/"), ("²", "^2"), ("³", "^3"),
                                          ("√", "sqrt"), ("π", "pi"), ("∗", "*"), ("**", "^"), ("⁻¹", "^(-1)")]
        for (from, to) in swaps { text = text.replacingOccurrences(of: from, with: to) }
        return text
    }

    /// `y = …`, `f(x) = …` or `… = y` keeps only the side that is the function.
    static func rightSide(of text: String) -> String {
        let sides = text.split(separator: "=", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard sides.count == 2 else { return text }
        let named = #"^([A-Za-z][A-Za-z0-9]*(\s*\(\s*x\s*\))?|y)$"#
        if sides[0].range(of: named, options: .regularExpression) != nil { return sides[1] }
        if sides[1].range(of: named, options: .regularExpression) != nil { return sides[0] }
        return text
    }

    /// The function's name, as in `g` for `g(x) = x - 2`, or nil.
    static func name(in text: String) -> String? {
        let sides = normalized(text).split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
        guard sides.count == 2, let match = sides[0].range(of: #"^[A-Za-z][A-Za-z0-9]*(?=\s*\(\s*x\s*\)$)"#, options: .regularExpression) else { return nil }
        return String(sides[0][match])
    }

    enum Token: Equatable {
        case number(Double)
        case name(String)
        case symbol(Character)
    }

    static func tokens(_ text: String) throws -> [Token] {
        var tokens: [Token] = []
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let c = characters[index]
            if c.isWhitespace { index += 1; continue }
            if c.isNumber || c == "." {
                var end = index
                while end < characters.count, characters[end].isNumber || characters[end] == "." { end += 1 }
                // 1e-3, but not 2e (two times e).
                if end + 1 < characters.count, characters[end] == "e" || characters[end] == "E" {
                    var exponent = end + 1
                    if exponent < characters.count, characters[exponent] == "-" || characters[exponent] == "+" { exponent += 1 }
                    if exponent < characters.count, characters[exponent].isNumber {
                        while exponent < characters.count, characters[exponent].isNumber { exponent += 1 }
                        end = exponent
                    }
                }
                guard let value = Double(String(characters[index..<end])) else { throw ParseError(message: "Can't read the number \(String(characters[index..<end])).") }
                tokens.append(.number(value))
                index = end
                continue
            }
            if c.isLetter {
                var end = index
                while end < characters.count, characters[end].isLetter { end += 1 }
                // log10 and log2 are names with digits in them.
                if String(characters[index..<end]).lowercased().hasSuffix("log") {
                    while end < characters.count, characters[end].isNumber { end += 1 }
                }
                var word = String(characters[index..<end]).lowercased()[...]
                while !word.isEmpty {
                    guard let name = names.first(where: { word.hasPrefix($0) }) else {
                        throw ParseError(message: String(localized: "\(String(word.prefix(1))) isn't x, a constant or a function I know."))
                    }
                    tokens.append(.name(name))
                    word = word.dropFirst(name.count)
                }
                index = end
                continue
            }
            if "+-*/^()|[]{},".contains(c) {
                tokens.append(.symbol(c == "[" || c == "{" ? "(" : c == "]" || c == "}" ? ")" : c))
                index += 1
                continue
            }
            throw ParseError(message: String(localized: "\(String(c)) can't be read in a function."))
        }
        return tokens
    }

    private struct Parser {
        let tokens: [Token]
        var index = 0
        /// Inside |…| a bar closes rather than opens.
        var bars = 0

        init(tokens: [Token]) { self.tokens = tokens }

        var next: Token? { index < tokens.count ? tokens[index] : nil }

        mutating func parse() throws -> Node {
            guard !tokens.isEmpty else { throw ParseError(message: String(localized: "There's no function to plot.")) }
            let node = try sum()
            guard next == nil else { throw ParseError(message: String(localized: "Something after the function can't be read.")) }
            return node
        }

        mutating func sum() throws -> Node {
            var node = try product()
            while case .symbol(let op)? = next, op == "+" || op == "-" {
                index += 1
                node = .binary(op, node, try product())
            }
            return node
        }

        /// Whether the next token starts a factor, so two side by side are multiplied.
        var startsFactor: Bool {
            switch next {
            case .number?, .name?: true
            case .symbol(let c)?: c == "(" || (c == "|" && bars == 0)
            case nil: false
            }
        }

        mutating func product() throws -> Node {
            var node = try unary()
            while true {
                if case .symbol(let op)? = next, op == "*" || op == "/" {
                    index += 1
                    node = .binary(op, node, try unary())
                } else if startsFactor {
                    node = .binary("*", node, try power())
                } else {
                    return node
                }
            }
        }

        mutating func unary() throws -> Node {
            if case .symbol("-")? = next { index += 1; return .negate(try unary()) }
            if case .symbol("+")? = next { index += 1; return try unary() }
            return try power()
        }

        mutating func power() throws -> Node {
            let base = try primary()
            if case .symbol("^")? = next {
                index += 1
                return .binary("^", base, try unary())
            }
            return base
        }

        mutating func primary() throws -> Node {
            guard let token = next else { throw ParseError(message: String(localized: "The function ends too soon.")) }
            index += 1
            switch token {
            case .number(let value):
                return .number(value)
            case .name(let name):
                if name == "x" { return .x }
                if let value = MathExpression.constants[name] { return .number(value) }
                // sin^2(x) is (sin x)^2.
                var exponent: Node?
                if case .symbol("^")? = next {
                    index += 1
                    exponent = try primary()
                }
                // A function takes what is in brackets after it, or the next factor: sin 2x is sin(2x), as people write it.
                let argument: Node
                if case .symbol("(")? = next {
                    argument = try primary()
                } else {
                    var term = try power()
                    while startsFactor, case .name(let following)? = next, MathExpression.functions[following] == nil {
                        term = .binary("*", term, try power())
                    }
                    argument = term
                }
                let call = Node.function(name, argument)
                return exponent.map { .binary("^", call, $0) } ?? call
            case .symbol("("):
                let inner = try sum()
                guard case .symbol(")")? = next else { throw ParseError(message: String(localized: "A bracket isn't closed.")) }
                index += 1
                return inner
            case .symbol("|"):
                bars += 1
                let inner = try sum()
                bars -= 1
                guard case .symbol("|")? = next else { throw ParseError(message: String(localized: "An absolute value isn't closed.")) }
                index += 1
                return .function("abs", inner)
            case .symbol(let c):
                throw ParseError(message: String(localized: "\(String(c)) is out of place."))
            }
        }
    }
}

// MARK: From TeX

extension MathExpression {
    /// TeX as the maths reader or a text box writes it, made into what `MathExpression` reads:
    /// `\frac{1}{2}x^{2}` becomes `((1)/(2))x^(2)`.
    static func plain(fromTeX tex: String) -> String {
        var text = tex
        for drop in ["\\left", "\\right", "\\displaystyle", "\\,", "\\;", "\\!", "\\:", "\\ ", "&", "\\quad", "\\qquad"] {
            text = text.replacingOccurrences(of: drop, with: drop.hasPrefix("\\q") ? " " : "")
        }
        let swaps: [(String, String)] = [("\\cdot", "*"), ("\\times", "*"), ("\\div", "/"), ("\\pi", "pi"), ("\\infty", "inf"),
                                          ("\\lvert", "|"), ("\\rvert", "|"), ("\\vert", "|"), ("\\mid", "|"), ("\\{", "("), ("\\}", ")")]
        for (from, to) in swaps { text = text.replacingOccurrences(of: from, with: to) }
        text = text.replacingOccurrences(of: #"\\log_\{?10\}?"#, with: "log10", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\\log_\{?2\}?"#, with: "log2", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\\(?:operatorname|mathrm|text|mathit)\{([^{}]*)\}"#, with: "$1", options: .regularExpression)
        let characters = Array(text)
        var out = ""
        var index = 0
        /// The group at `index`, its braces taken off, or the next character on its own.
        func group() -> String {
            while index < characters.count, characters[index] == " " { index += 1 }
            guard index < characters.count else { return "" }
            if characters[index] == "{" {
                var depth = 0, end = index
                repeat {
                    if characters[end] == "{" { depth += 1 } else if characters[end] == "}" { depth -= 1 }
                    end += 1
                } while depth > 0 && end < characters.count
                let inner = String(characters[(index + 1)..<max(end - 1, index + 1)])
                index = end
                return plain(fromTeX: inner)
            }
            if characters[index] == "\\" {
                var end = index + 1
                while end < characters.count, characters[end].isLetter { end += 1 }
                let command = String(characters[index..<end])
                index = end
                return plain(fromTeX: command)
            }
            defer { index += 1 }
            return String(characters[index])
        }
        while index < characters.count {
            let c = characters[index]
            if c == "\\" {
                var end = index + 1
                while end < characters.count, characters[end].isLetter { end += 1 }
                let command = String(characters[(index + 1)..<end])
                index = end
                switch command {
                case "frac", "dfrac", "tfrac":
                    let top = group(), bottom = group()
                    out += "((\(top))/(\(bottom)))"
                case "sqrt":
                    if index < characters.count, characters[index] == "[" {
                        guard let close = characters[index...].firstIndex(of: "]") else { break }
                        let degree = plain(fromTeX: String(characters[(index + 1)..<close]))
                        index = close + 1
                        out += "((\(group()))^(1/(\(degree))))"
                    } else {
                        out += "sqrt(\(group()))"
                    }
                case "":
                    // A backslash before something that isn't a letter.
                    if index < characters.count { index += 1 }
                default:
                    out += " \(command) "
                }
                continue
            }
            if c == "^" {
                index += 1
                out += "^(\(group()))"
                continue
            }
            if c == "_" {
                // Subscripts name things (x_0); they don't change the function.
                index += 1
                _ = group()
                continue
            }
            if c == "{" { out += "("; index += 1; continue }
            if c == "}" { out += ")"; index += 1; continue }
            out.append(c)
            index += 1
        }
        return out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    /// Every function of x in some TeX or typed text: one per line, per `\\`, or per formula between dollar signs.
    /// Lines that aren't a function of x, such as an equation in x and y, are left out.
    static func functions(in text: String) -> [String] {
        var pieces: [String] = []
        let runs = MathRun.find(in: text as NSString).filter { !$0.isEscape }
        let sources = runs.isEmpty ? [text] : runs.map(\.source)
        for source in sources {
            for line in source.components(separatedBy: "\\\\").flatMap({ $0.components(separatedBy: .newlines) }) {
                for part in line.components(separatedBy: ";") {
                    let trimmed = part.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { continue }
                    let looksTeX = trimmed.contains("\\") || trimmed.contains("{")
                    let typed = looksTeX ? plain(fromTeX: trimmed) : trimmed
                    let named = name(in: typed)
                    guard (try? MathExpression(typed)) != nil else { continue }
                    let body = rightSide(of: normalized(typed)).trimmingCharacters(in: .whitespaces)
                    // A bare number is a value, not something worth a graph.
                    if Double(body) != nil { continue }
                    pieces.append(named.map { "\($0)(x) = \(body)" } ?? body)
                }
            }
        }
        var seen = Set<String>()
        return pieces.filter { seen.insert($0).inserted }
    }
}
