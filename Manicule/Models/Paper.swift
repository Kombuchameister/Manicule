import Foundation
import CoreGraphics

enum PaperTemplate: String, Codable, CaseIterable, Identifiable {
    case blank, narrowRuled, wideRuled, grid, dotted, cornell, music
    case engineering, isometric, checklist, penmanship, dayPlanner, weekPlanner, storyboard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .blank: String(localized: "Blank")
        case .narrowRuled: String(localized: "Narrow Ruled")
        case .wideRuled: String(localized: "Wide Ruled")
        case .grid: String(localized: "Grid")
        case .dotted: String(localized: "Dotted")
        case .cornell: String(localized: "Cornell")
        case .music: String(localized: "Music Staff")
        case .engineering: String(localized: "Engineering")
        case .isometric: String(localized: "Isometric")
        case .checklist: String(localized: "Checklist")
        case .penmanship: String(localized: "Penmanship")
        case .dayPlanner: String(localized: "Day Planner")
        case .weekPlanner: String(localized: "Week Planner")
        case .storyboard: String(localized: "Storyboard")
        }
    }

    var family: PaperFamily { PaperFamily.allCases.first { $0.templates.contains(self) } ?? .writing }
}

/// How paper is grouped wherever it's listed.
enum PaperFamily: String, CaseIterable, Identifiable {
    case writing, grids, planning, creative

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .writing: String(localized: "Writing")
        case .grids: String(localized: "Grids")
        case .planning: String(localized: "Planning")
        case .creative: String(localized: "Creative")
        }
    }

    var templates: [PaperTemplate] {
        switch self {
        case .writing: [.blank, .narrowRuled, .wideRuled, .penmanship, .checklist]
        case .grids: [.grid, .engineering, .dotted, .isometric]
        case .planning: [.cornell, .dayPlanner, .weekPlanner]
        case .creative: [.music, .storyboard]
        }
    }
}

enum PaperColor: String, Codable, CaseIterable, Identifiable {
    case white, ivory, yellow, kraft, sage, blush, gray, charcoal, chalkboard

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .white: String(localized: "White")
        case .ivory: String(localized: "Ivory")
        case .yellow: String(localized: "Legal Pad")
        case .gray: String(localized: "Gray")
        case .charcoal: String(localized: "Charcoal")
        case .kraft: String(localized: "Kraft")
        case .sage: String(localized: "Sage")
        case .blush: String(localized: "Blush")
        case .chalkboard: String(localized: "Chalkboard")
        }
    }

    var rgb: (CGFloat, CGFloat, CGFloat) {
        switch self {
        case .white: (1, 1, 1)
        case .ivory: (0.992, 0.976, 0.925)
        case .yellow: (1, 0.973, 0.765)
        case .gray: (0.925, 0.929, 0.937)
        case .charcoal: (0.165, 0.169, 0.184)
        case .kraft: (0.851, 0.769, 0.627)
        case .sage: (0.867, 0.898, 0.843)
        case .blush: (0.965, 0.894, 0.878)
        case .chalkboard: (0.169, 0.243, 0.212)
        }
    }

    var isDark: Bool { self == .charcoal || self == .chalkboard }
}

enum PageSize: String, Codable, CaseIterable, Identifiable {
    case letter, a4, a5, widescreen

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .letter: String(localized: "US Letter")
        case .a4: String(localized: "A4")
        case .a5: String(localized: "A5")
        case .widescreen: String(localized: "Widescreen")
        }
    }

    var points: CGSize {
        switch self {
        case .letter: CGSize(width: 612, height: 792)
        case .a4: CGSize(width: 595.28, height: 841.89)
        case .a5: CGSize(width: 419.53, height: 595.28)
        case .widescreen: CGSize(width: 960, height: (960 * Self.widescreenShape).rounded())
        }
    }

    static let widescreenShapeKey = "paper.widescreenShape"
    /// A widescreen page's height over its width: that of the room the pages have in landscape on this device, so a
    /// page fitted to the width fills the height too; 16:9 until the editor has measured it. Pages keep the size they
    /// were made with.
    nonisolated(unsafe) static var widescreenShape: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: widescreenShapeKey)
        return saved > 0 ? saved : 9.0 / 16
    }()

    /// Measures the room the pages have in landscape, `width` by `height`, for new widescreen pages.
    static func fitWidescreen(width: CGFloat, height: CGFloat) {
        guard width > 0, height > 0 else { return }
        let shape = min(max(height / width, 0.5), 0.8)
        guard abs(shape - widescreenShape) > 0.002 else { return }
        widescreenShape = shape
        UserDefaults.standard.set(Double(shape), forKey: widescreenShapeKey)
    }
}

/// How far apart a template's lines, squares or dots are. Standard is the template's own spacing; the others scale it,
/// named for the squares they give Grid paper on an A4 page.
enum PatternSpacing: String, Codable, CaseIterable, Identifiable {
    // In December 2026 every step moved down one and a finer one came in; the raw values are what pages saved before,
    // so a page keeps its look. Extra Wide is the old Wide, kept for those pages but no longer offered.
    case extraNarrow = "fine", narrow = "extraNarrow", standard = "narrow", wide = "standard", extraWide = "wide"

    /// The steps a picker offers.
    static let offered: [PatternSpacing] = [.extraNarrow, .narrow, .standard, .wide]

    /// What a picker lists: the steps offered, and Extra Wide too while it's the one chosen.
    static func choices(keeping chosen: PatternSpacing) -> [PatternSpacing] { offered.contains(chosen) ? offered : offered + [chosen] }

    var id: String { rawValue }

    /// A Grid square at the template's own gap (now Wide) on an A4 page, in millimetres: 26 of the renderer's 800 units across 210 mm.
    static let standardMillimetres: CGFloat = 26 * 210 / 800

    /// What the template's own gap is multiplied by.
    var factor: CGFloat {
        switch self {
        case .extraNarrow: 3 / Self.standardMillimetres
        case .narrow: 4 / Self.standardMillimetres
        case .standard: 5 / Self.standardMillimetres
        case .wide: 1
        case .extraWide: 9 / Self.standardMillimetres
        }
    }

    var displayName: String {
        switch self {
        case .extraNarrow: String(localized: "Extra Narrow")
        case .narrow: String(localized: "Narrow")
        case .standard: String(localized: "Standard")
        case .wide: String(localized: "Wide")
        case .extraWide: String(localized: "Extra Wide")
        }
    }

    /// The size of a Grid square on A4, for a picker's caption.
    var squareOnA4: String { "\(Int((factor * Self.standardMillimetres).rounded())) mm" }
}

extension PaperTemplate {
    /// Templates whose spacing can be changed: the even rulings, squares and dots. The others have boxes and margins
    /// laid out around their own gaps.
    var hasSpacing: Bool { [.grid, .dotted, .narrowRuled, .wideRuled, .engineering, .isometric].contains(self) }
}
