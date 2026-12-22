import Foundation
import CoreGraphics
import PencilKit

/// A persisted symbolic + numerical check anchored to a handwritten derivation region on a page.
struct DerivationCheck: Sendable, Hashable {
    enum Verdict: String, Sendable, Hashable, CaseIterable {
        case verified
        case numericallyConsistent
        case warning
        case inconsistent
        case inconclusive

        var label: String {
            switch self {
            case .verified: String(localized: "Verified")
            case .numericallyConsistent: String(localized: "Numerically Consistent")
            case .warning: String(localized: "Approximate or Conditional")
            case .inconsistent: String(localized: "Inconsistent")
            case .inconclusive: String(localized: "Inconclusive")
            }
        }

        var systemImage: String {
            switch self {
            case .verified: "checkmark.seal.fill"
            case .numericallyConsistent: "equal.circle.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .inconsistent: "xmark.octagon.fill"
            case .inconclusive: "questionmark.circle"
            }
        }
    }

    struct Step: Sendable, Hashable, Identifiable {
        var id: UUID = UUID()
        /// 1-based step index.
        var index: Int
        var fromTeX: String
        var toTeX: String
        var operation: String
        var verdict: Verdict
        var note: String
        var wolframCode: String?

        init(id: UUID = UUID(), index: Int, fromTeX: String, toTeX: String, operation: String,
             verdict: Verdict, note: String = "", wolframCode: String? = nil) {
            self.id = id
            self.index = index
            self.fromTeX = fromTeX
            self.toTeX = toTeX
            self.operation = operation
            self.verdict = verdict
            self.note = note
            self.wolframCode = wolframCode
        }

        init?(json: JSONValue) {
            guard let object = json.objectValue,
                  let index = object["index"]?.intValue,
                  let fromTeX = object["fromTeX"]?.stringValue,
                  let toTeX = object["toTeX"]?.stringValue,
                  let operation = object["operation"]?.stringValue,
                  let verdictRaw = object["verdict"]?.stringValue,
                  let verdict = Verdict(rawValue: verdictRaw) else {
                return nil
            }
            self.id = object["id"]?.uuidValue ?? UUID()
            self.index = index
            self.fromTeX = fromTeX
            self.toTeX = toTeX
            self.operation = operation
            self.verdict = verdict
            self.note = object["note"]?.stringValue ?? ""
            self.wolframCode = object["wolframCode"]?.stringValue
        }

        var json: JSONValue {
            var object: [String: JSONValue] = [
                "id": .string(id.uuidString),
                "index": .number(Double(index)),
                "fromTeX": .string(fromTeX),
                "toTeX": .string(toTeX),
                "operation": .string(operation),
                "verdict": .string(verdict.rawValue),
            ]
            if !note.isEmpty { object["note"] = .string(note) }
            if let wolframCode, !wolframCode.isEmpty { object["wolframCode"] = .string(wolframCode) }
            return .object(object)
        }
    }

    var equations: [String]
    var steps: [Step]
    var assumptions: [MathAssumption]
    /// Bounding box in page points of the handwritten ink this check covers.
    var inkRegion: CGRect
    /// Deterministic digest of the strokes inside `inkRegion` when the check ran.
    var inkFingerprint: String
    var checkedAt: Date
    /// AI provider/model that planned and orchestrated the Wolfram check, if recorded.
    var wolframModel: String?

    init(equations: [String], steps: [Step], assumptions: [MathAssumption],
         inkRegion: CGRect, inkFingerprint: String, checkedAt: Date = .now, wolframModel: String? = nil) {
        self.equations = equations
        self.steps = steps
        self.assumptions = assumptions
        self.inkRegion = inkRegion
        self.inkFingerprint = inkFingerprint
        self.checkedAt = checkedAt
        self.wolframModel = wolframModel?.isEmpty == true ? nil : wolframModel
    }

    static let badgeSize = CGSize(width: 124, height: 34)

    var overall: Verdict {
        if steps.contains(where: { $0.verdict == .inconsistent }) { return .inconsistent }
        if steps.contains(where: { $0.verdict == .warning }) { return .warning }
        if steps.contains(where: { $0.verdict == .inconclusive }) { return .inconclusive }
        if steps.contains(where: { $0.verdict == .numericallyConsistent }) { return .numericallyConsistent }
        return steps.isEmpty ? .inconclusive : .verified
    }

    /// The 1-based step index of the first problem or caveat, if any.
    var firstIssueStep: Int? {
        steps.first(where: { $0.verdict == .inconsistent })?.index
            ?? steps.first(where: { $0.verdict == .warning })?.index
            ?? steps.first(where: { $0.verdict == .inconclusive })?.index
    }

    /// Short title painted on the compact canvas pill.
    var badgeTitle: String {
        switch overall {
        case .verified:
            return String(localized: "Verified")
        case .numericallyConsistent:
            return String(localized: "Consistent")
        case .warning:
            return firstIssueStep.map { String(localized: "Step \($0) ?") } ?? String(localized: "Caution")
        case .inconsistent:
            return firstIssueStep.map { String(localized: "Step \($0) ✗") } ?? String(localized: "Error")
        case .inconclusive:
            return firstIssueStep.map { String(localized: "Step \($0) ?") } ?? String(localized: "Unclear")
        }
    }

    // MARK: Ink Anchoring

    private static let regionSlack: CGFloat = 4

    /// Returns a drawing containing only the strokes whose render bounds intersect `region`.
    static func strokes(of drawing: PKDrawing, in region: CGRect) -> PKDrawing {
        guard !region.isNull, !region.isEmpty else { return PKDrawing() }
        let hit = region.insetBy(dx: -regionSlack, dy: -regionSlack)
        return PKDrawing(strokes: drawing.strokes.filter { $0.renderBounds.intersects(hit) })
    }

    /// Stable FNV-1a digest over strokes intersecting `region`, resilient to unrelated ink elsewhere on the page.
    static func fingerprint(of drawing: PKDrawing, in region: CGRect) -> String {
        let relevant = strokes(of: drawing, in: region).strokes.sorted { a, b in
            let ta = a.path.creationDate.timeIntervalSinceReferenceDate
            let tb = b.path.creationDate.timeIntervalSinceReferenceDate
            if ta != tb { return ta < tb }
            let ra = a.renderBounds, rb = b.renderBounds
            if ra.minX != rb.minX { return ra.minX < rb.minX }
            return ra.minY < rb.minY
        }
        guard !relevant.isEmpty else { return "empty" }
        var parts: [String] = []
        parts.reserveCapacity(relevant.count)
        for stroke in relevant {
            let b = stroke.renderBounds
            let t = stroke.transform
            let count = stroke.path.count
            let first = stroke.path.first?.location ?? .zero
            let mid = count > 0 ? stroke.path[count / 2].location : .zero
            let last = stroke.path.last?.location ?? .zero
            let line = String(
                format: "%.4f|%d|%.1f,%.1f,%.1f,%.1f|%.3f,%.3f,%.3f,%.3f,%.1f,%.1f|%.1f,%.1f|%.1f,%.1f|%.1f,%.1f",
                stroke.path.creationDate.timeIntervalSinceReferenceDate,
                count,
                b.minX, b.minY, b.width, b.height,
                t.a, t.b, t.c, t.d, t.tx, t.ty,
                first.x, first.y,
                mid.x, mid.y,
                last.x, last.y
            )
            parts.append(line)
        }
        return String(fnv1a(parts.joined(separator: ";")), radix: 16)
    }

    /// True when strokes inside `inkRegion` have changed since `checkedAt`.
    func isStale(for drawing: PKDrawing) -> Bool {
        Self.fingerprint(of: drawing, in: inkRegion) != inkFingerprint
    }

    // MARK: JSON

    func write(into object: inout [String: JSONValue]) {
        object["kind"] = .string("check")
        object["equations"] = .array(equations.map(JSONValue.string))
        object["steps"] = .array(steps.map(\.json))
        object["assumptions"] = .array(assumptions.map(\.json))
        object["inkRegion"] = .array([
            .number(Double(inkRegion.minX)),
            .number(Double(inkRegion.minY)),
            .number(Double(inkRegion.width)),
            .number(Double(inkRegion.height)),
        ])
        object["inkFingerprint"] = .string(inkFingerprint)
        object["checkedAt"] = .number(checkedAt.timeIntervalSinceReferenceDate)
        if let wolframModel, !wolframModel.isEmpty { object["wolframModel"] = .string(wolframModel) }
    }

    init?(object: [String: JSONValue]) {
        guard let equations = object["equations"]?.arrayValue?.compactMap(\.stringValue),
              let rawSteps = object["steps"]?.arrayValue,
              let regionValues = object["inkRegion"]?.arrayValue?.compactMap(\.doubleValue),
              regionValues.count == 4, regionValues.allSatisfy(\.isFinite),
              let fingerprint = object["inkFingerprint"]?.stringValue else {
            return nil
        }
        let steps = rawSteps.compactMap(Step.init(json:))
        guard steps.count == rawSteps.count else { return nil }
        let assumptions = object["assumptions"]?.arrayValue?.compactMap(MathAssumption.init(json:)) ?? []
        let region = CGRect(x: regionValues[0], y: regionValues[1], width: regionValues[2], height: regionValues[3])
        let checkedAt = object["checkedAt"]?.doubleValue.map(Date.init(timeIntervalSinceReferenceDate:)) ?? .now
        let wolframModel = object["wolframModel"]?.stringValue
        self.init(
            equations: equations,
            steps: steps,
            assumptions: assumptions,
            inkRegion: region,
            inkFingerprint: fingerprint,
            checkedAt: checkedAt,
            wolframModel: wolframModel
        )
    }
}
