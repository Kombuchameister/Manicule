import SwiftUI

/// The hand tile: the Manicule hand drawn as one pen line, a pale disc swelling behind where it points, the hand giving
/// one small jab, and the spark popping open at its fingertip to twinkle while the splash stays.
enum BentoHandTile {
    static func draw(_ context: GraphicsContext, size: CGSize, scene: BentoScene) {
        let time = scene.time, palette = scene.palette
        let room = CGRect(origin: .zero, size: size).insetBy(dx: size.width * 0.07, dy: size.height * 0.1)
        let fit = CGAffineTransform.fitting(artBox.size, in: room)
        let art = context.moved(by: fit.translatedBy(x: -artBox.minX, y: -artBox.minY))

        art.moved(by: .turning(0, scale: discPops.progress(time), about: ManiculeArt.sparkCenter)).paint(disc, fill: palette.yellowLight)

        let hand = art.moved(by: CGAffineTransform(translationX: sin(.pi * jabs.progress(time)) * 34, y: 0))
        hand.draw(strokes: outline, upTo: draws.progress(time), stroke: palette.ink, width: line)
        hand.draw(strokes: details, upTo: finishes.progress(time), stroke: palette.ink, width: line)

        for spark in sparks {
            let popped = spark.pop.progress(time)
            guard popped > 0 else { continue }
            let scale = popped * mix(1, 0.8, spark.twinkle.cycle(time, alternating: true))
            art.moved(by: .turning(-90 * (1 - popped), scale: scale, about: spark.centre)).paint(spark.outline, fill: palette.tomato)
        }

        let inset = scene.labelSize * 1.45
        context.label(BentoWords.notebook, corner: CGPoint(x: inset, y: inset), shown: labelRises.progress(time), scene: scene)
    }

    private struct Spark: Sendable {
        let outline: Path
        let centre: CGPoint
        let pop: SplashBeat
        let twinkle: SplashBeat
    }

    private static let draws = SplashBeat(delay: 420, duration: 820, curve: .easeInOut)
    private static let finishes = SplashBeat(delay: 1180, duration: 260, curve: .easeOut)
    private static let discPops = SplashBeat(delay: 350, duration: 700, curve: .bounce)
    private static let jabs = SplashBeat(delay: 1300, duration: 380, curve: .easeInOut)
    private static let labelRises = SplashBeat(delay: 500, duration: 450)
    private static let sparks = [
        Spark(outline: Path(ManiculeArt.spark(ManiculeArt.sparkCenter, radius: ManiculeArt.sparkRadius)), centre: ManiculeArt.sparkCenter,
              pop: SplashBeat(delay: 1440, duration: 560, curve: .bounce), twinkle: SplashBeat(delay: 2000, duration: 900, curve: .easeInOut)),
        Spark(outline: Path(ManiculeArt.spark(ManiculeArt.smallSparkCenter, radius: ManiculeArt.smallSparkRadius)), centre: ManiculeArt.smallSparkCenter,
              pop: SplashBeat(delay: 1580, duration: 480, curve: .bounce), twinkle: SplashBeat(delay: 2230, duration: 700, curve: .easeInOut)),
    ]

    /// The part of the icon's square the tile shows: the hand from its cuff to the far point of the spark.
    private static let artBox = CGRect(x: 40, y: 260, width: 970, height: 510)
    private static let line = ManiculeArt.handLine * ManiculeArt.handFrame.a
    private static let outline = Path(ManiculeArt.handOutline).applying(ManiculeArt.handFrame).strokes
    private static let details = Path(ManiculeArt.handDetails).applying(ManiculeArt.handFrame).strokes
    private static let disc = Path(ellipseIn: CGRect(x: ManiculeArt.sparkCenter.x - 190, y: ManiculeArt.sparkCenter.y - 190, width: 380, height: 380))
}
