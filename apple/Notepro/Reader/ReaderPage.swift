import Foundation
import PDFKit
import AppKit

/// A PDF page that can draw itself dark while keeping figures in their real
/// colours (PAPER-LIBRARY.md §6.1, shown in the spike): after the normal
/// drawing, everything outside the kept regions is inverted and lifted to a
/// soft dark grey. Kept: the paper's figures.json regions, every raster
/// image found on the page (PageImageRegions), and what the user marked in
/// dark.json; regions the user marked to invert are inverted after all.
/// Nothing in the PDF changes.
final class ReaderPage: PDFPage {

    /// On for every reader page; toggled from the reader toolbar.
    static var dark = UserDefaults.standard.bool(forKey: "readerDark")

    /// Figure regions (PDF points, bottom-left origin) per document and page,
    /// kept out of the inversion.
    private static var figureRegions: [ObjectIdentifier: [Int: [CGRect]]] = [:]

    private static var overrides: [ObjectIdentifier: DarkOverrides] = [:]

    static func setFigures(_ regions: [Int: [CGRect]], for doc: PDFDocument) {
        figureRegions[ObjectIdentifier(doc)] = regions
    }

    static func setOverrides(_ o: DarkOverrides, for doc: PDFDocument) { overrides[ObjectIdentifier(doc)] = o }
    static func overrides(for doc: PDFDocument) -> DarkOverrides { overrides[ObjectIdentifier(doc)] ?? DarkOverrides() }

    /// The regions of a page that keep their colours in dark mode.
    static func keptRegions(_ page: PDFPage) -> [CGRect] {
        guard let doc = page.document else { return [] }
        let i = doc.index(for: page)
        let o = overrides[ObjectIdentifier(doc)] ?? DarkOverrides()
        let invert = o.invert(onPage: i)
        let found = (figureRegions[ObjectIdentifier(doc)]?[i] ?? []) + PageImageRegions.rects(for: page)
        let kept = found.filter { r in !invert.contains { $0.contains(CGPoint(x: r.midX, y: r.midY)) } }
        return kept + o.keep(onPage: i)
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        super.draw(with: box, to: context)
        guard Self.dark, let doc = document else { return }
        let bounds = self.bounds(for: box)
        let figs = Self.keptRegions(self)

        // Highlights keep their colour: their strips are left out of the
        // inversion, like paper under a highlighter. Ink and sticky notes are
        // drawn again after it, so their colours survive too.
        let highlights = annotations.filter { ReaderAnnotations.kind(of: $0) == .highlight }.map(\.bounds)
        let redraw = annotations.filter { [.ink, .note].contains(ReaderAnnotations.kind(of: $0)) }

        context.saveGState()
        // super.draw leaves the context in page space with the box's origin;
        // clip to the page minus the figures and highlights (even-odd), then invert.
        let path = CGMutablePath()
        path.addRect(bounds)
        for r in figs + highlights { path.addRect(r.intersection(bounds)) }
        context.addPath(path)
        context.clip(using: .evenOdd)
        context.setBlendMode(.difference)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(bounds)
        // Black paper → dark grey, so it is easier on the eyes than pure black.
        context.setBlendMode(.lighten)
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(bounds)
        context.restoreGState()
        for a in redraw where a.shouldDisplay {
            context.saveGState()
            a.draw(with: box, in: context)
            context.restoreGState()
        }
    }
}
