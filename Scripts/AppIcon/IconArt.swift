import CoreGraphics

extension ManiculeTheme {
    var name: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    var setName: String { self == .ink ? "AppIcon" : "AppIcon-\(name)" }
}

/// The light icon is opaque with its tile; dark and tinted are the hand and spark alone, over the system's own backdrop.
func icon(_ theme: ManiculeTheme, _ appearance: ManiculeAppearance, size: Int = 1024) -> CGImage {
    let ctx = bitmap(size, size, opaque: appearance == .light)
    ManiculeArt.draw(in: ctx, size: CGFloat(size), palette: .icon(theme, appearance), includesSky: appearance == .light)
    return ctx.makeImage()!
}

// MARK: Colour

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    ManiculeRGBA(hex: hex, alpha: alpha).cgColor
}

func gray(_ white: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: sRGB, components: [white, white, white, alpha])!
}
