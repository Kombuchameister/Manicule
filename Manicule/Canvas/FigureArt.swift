import CoreGraphics
import Foundation

/// Draws a Wolfram figure: its PDF for the paper, as vectors, in proportion and centred in the item's rectangle,
/// y-down. Thread-safe.
enum FigureArt {
    private static let documents = LRUCache<SharedPDF>(capacity: 24)

    static func draw(_ figure: WolframFigure, assets: URL, in ctx: CGContext, rect: CGRect, onDark: Bool) {
        guard let page = page(assets.appending(path: figure.file(onDark: onDark))) else { return }
        draw(page, in: ctx, rect: rect)
    }

    /// The first page of the PDF at `url`, read once and kept.
    static func page(_ url: URL) -> CGPDFPage? {
        let shared = documents.value(url.path(percentEncoded: false)) {
            CGPDFDocument(url as CFURL).flatMap { $0.numberOfPages >= 1 ? SharedPDF(document: $0) : nil }
        }
        return shared?.document.page(at: 1)
    }

    /// The first page of a PDF in memory, as the Wolfram host sent it; nil when it isn't one.
    static func page(_ data: Data) -> CGPDFPage? {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              document.numberOfPages >= 1 else { return nil }
        return document.page(at: 1)
    }

    /// Height over width of a PDF page.
    static func aspect(of page: CGPDFPage) -> CGFloat {
        let box = page.getBoxRect(.mediaBox)
        return box.width > 0 ? box.height / box.width : 0.75
    }

    /// Where the page goes in `rect`: as large as fits, in its own proportions, centred.
    static func frame(of page: CGPDFPage, in rect: CGRect) -> CGRect {
        let aspect = aspect(of: page)
        let width = min(rect.width, rect.height / max(aspect, 0.01)), height = width * aspect
        return CGRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
    }

    static func draw(_ page: CGPDFPage, in ctx: CGContext, rect: CGRect) {
        let box = page.getBoxRect(.mediaBox), target = frame(of: page, in: rect)
        guard box.width > 0, box.height > 0 else { return }
        ctx.saveGState()
        ctx.translateBy(x: target.minX, y: target.maxY)
        ctx.scaleBy(x: target.width / box.width, y: -target.height / box.height)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        ctx.interpolationQuality = .high
        ctx.drawPDFPage(page)
        ctx.restoreGState()
    }
}
