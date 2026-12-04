import SwiftUI
import PDFKit
import AppKit

// Reader tier 2 (PAPER-LIBRARY.md §6.2): resting the mouse on a citation
// shows the cited paper's card, resolved through the current paper's ADS
// reference list; on "Fig. 3" or "Table 2" it shows that figure. A figure
// can be pinned as a small floating window.

/// What is under the mouse.
enum HoverTarget: Equatable {
    case citation(surname: String, year: String)
    case figure(label: String)
}

enum HoverText {
    /// Words and years that may be a citation or a figure reference, read
    /// from the line under the mouse (and the next one, for a citation
    /// broken across lines).
    static func target(word: String, line: String) -> HoverTarget? {
        let w = word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard !w.isEmpty else { return nil }
        // Figure / table references: "Fig. 3", "Figs. 3 and 4", "Figure 3b", "Table A.1".
        let figRe = #"(?i)\b(fig(?:ure)?s?\.?|tables?)\s*((?:[A-Z]\.)?\d+)[a-z]?"#
        for m in LibraryFigures.matches(figRe, in: line) {
            let kind = m[1].lowercased().hasPrefix("tab") ? "Table" : "Figure"
            let num = m[2]
            let wl = w.lowercased()
            // The number itself ("3", "3b"), not any word starting with 3.
            let wordNum = w.replacingOccurrences(of: #"[a-z]$"#, with: "", options: .regularExpression)
            if wordNum == num || (wl.hasPrefix("fig") || wl.hasPrefix("tab")) && wl.hasPrefix(String(m[1].lowercased().prefix(3))) {
                return .figure(label: "\(kind) \(num)")
            }
        }
        // Citations: "Smith et al. (2020)", "Smith & Jones 2019a", "(Smith 2020)".
        let citeRe = #"([A-Z][\p{L}'’\-]+)(?:\s+(?:et\s+al\.?|and|&)\s*(?:[A-Z][\p{L}'’\-]+)?)?,?\s*\(?((?:19|20)\d{2})[a-z]?"#
        for m in LibraryFigures.matches(citeRe, in: line) {
            let surname = m[1], year = m[2]
            if ["Fig", "Figure", "Table", "Section", "Eq", "Equation", "In", "The"].contains(surname) { continue }
            if w == surname || w.hasPrefix(year) { return .citation(surname: surname, year: year) }
        }
        return nil
    }

    /// "Smith, J., Doe, A. 2020, ApJ, 900, 1" (a reference-list entry, e.g.
    /// where an in-text link points) → surname and year.
    static func reference(_ text: String) -> HoverTarget? {
        guard let year = LibraryFigures.matches(#"\b((?:19|20)\d{2})[a-z]?\b"#, in: text).first?[1] else { return nil }
        let head = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]0123456789.")))
        guard let surname = LibraryFigures.matches(#"^([A-Z][\p{L}'’\-]+(?:\s[A-Z][\p{L}'’\-]+)?)"#, in: head).first?[1] else { return nil }
        return .citation(surname: surname, year: year)
    }
}

/// `Nebula --reader-cite-check [--library <dir>] [--limit N]`: for papers
/// with a bibcode, how many in-text citations ("Smith et al. 2020") match
/// exactly one entry of the paper's ADS reference list. Fetches each
/// reference list once (kept in references.json).
enum CiteCheck {
    static func runCLI() -> Never {
        let args = CommandLine.arguments
        func value(_ f: String) -> String? { args.firstIndex(of: f).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let store = PaperLibraryStore(root: value("--library").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                                      ?? PaperLibraryStore.defaultRoot)
        let limit = value("--limit").flatMap(Int.init) ?? 10
        var papers = 0, one = 0, several = 0, none = 0, noList = 0
        var misses: [String] = []
        let re = #"([A-Z][\p{L}'’\-]+)(?:\s+(?:et\s+al\.?|and|&)\s*(?:[A-Z][\p{L}'’\-]+)?)?,?\s*\(?((?:19|20)\d{2})[a-z]?"#
        for p in store.allPapers() where p.meta.ids.bibcode != nil && p.meta.pdf != nil {
            guard papers < limit, let doc = PDFDocument(url: store.folder(p.folder).appendingPathComponent(p.meta.pdf!)) else { continue }
            papers += 1
            guard let refs = PaperReferences.load(folder: p.folder, store: store), !refs.isEmpty else { noList += 1; continue }
            var seen = Set<String>()
            for i in 0..<doc.pageCount {
                for m in LibraryFigures.matches(re, in: doc.page(at: i)?.string ?? "") {
                    let surname = m[1], year = m[2]
                    if ["Fig", "Figure", "Table", "Section", "Eq", "Equation", "In", "The", "Received", "Accepted"].contains(surname) { continue }
                    guard seen.insert("\(surname) \(year)").inserted else { continue }
                    switch PaperReferences.match(surname, year, in: refs).count {
                    case 1: one += 1
                    case 0: none += 1; if misses.count < 12 { misses.append("\(p.meta.citekey): \(surname) \(year)") }
                    default: several += 1
                    }
                }
            }
        }
        let total = max(1, one + several + none)
        print(String(format: "%d papers (%d without an ADS reference list): %d distinct citations; one match %d (%.0f%%), several %d, none %d",
                     papers, noList, one + several + none, one, 100.0 * Double(one) / Double(total), several, none))
        for m in misses { print("  no match: \(m)") }
        exit(0)
    }
}

/// One entry of a paper's ADS reference list.
struct ReferenceEntry: Codable, Equatable, Identifiable {
    var id: String { bibcode }
    let bibcode: String
    let title: String
    let authors: [String]
    let year: String
    let pub: String
    let abstract: String
    let doi: String?

    var firstSurname: String { authors.first.map { $0.split(separator: ",").first.map(String.init) ?? $0 } ?? "" }
    var authorLine: String {
        authors.count > 3 ? authors.prefix(3).joined(separator: "; ") + " et al." : authors.joined(separator: "; ")
    }
}

/// The references of library papers, from ADS, cached in the paper folder
/// (`references.json`) so each paper is asked once.
enum PaperReferences {
    static func load(folder: String, store: PaperLibraryStore, fetch: LibraryADS.Fetch? = nil) -> [ReferenceEntry]? {
        let url = store.folder(folder).appendingPathComponent("references.json")
        if let cached = store.read([ReferenceEntry].self, from: url) { return cached }
        guard let bibcode = store.meta(folder: folder)?.ids.bibcode, !LiteratureSearch.adsToken.isEmpty || fetch != nil else { return nil }
        let f = fetch ?? LibraryADS.liveFetch()
        guard let docs = try? f("references(bibcode:\"\(bibcode)\")", "bibcode,title,author,year,pub,abstract,doi", 1000) else { return nil }
        let refs = docs.map { d in
            ReferenceEntry(bibcode: d["bibcode"] as? String ?? "",
                           title: LibraryAdd.adsText((d["title"] as? [String])?.first ?? ""),
                           authors: d["author"] as? [String] ?? [],
                           year: d["year"] as? String ?? "", pub: d["pub"] as? String ?? "",
                           abstract: d["abstract"] as? String ?? "", doi: (d["doi"] as? [String])?.first)
        }
        try? store.write(refs, to: url)
        return refs
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
            .replacingOccurrences(of: "’", with: "'")
    }

    /// References whose first author and year match an in-text citation.
    static func match(_ surname: String, _ year: String, in refs: [ReferenceEntry]) -> [ReferenceEntry] {
        let s = fold(surname)
        func family(_ a: String) -> String { fold(a.split(separator: ",").first.map(String.init) ?? a) }
        let first = refs.filter { $0.year == year && (fold($0.firstSurname) == s || fold($0.firstSurname).hasSuffix(" " + s)) }
        if !first.isEmpty { return first }
        // The word under the mouse may be the second author ("Zhang & Ho 1997").
        return refs.filter { $0.year == year && $0.authors.count > 1 && family($0.authors[1]) == s }
    }
}

// MARK: - Popover content

@MainActor
final class HoverModel: ObservableObject {
    enum State {
        case loading(String)
        case citation(surname: String, year: String, matches: [ReferenceEntry])
        case noReferences(String)
        case figure(folder: String, figure: LibraryFigure, cite: String, image: NSImage?)
        case noFigure(String)
    }
    @Published var state: State = .loading("")
    var onClose: () -> Void = {}
}

struct HoverCard: View {
    @ObservedObject var model: HoverModel

    var body: some View {
        Group {
            switch model.state {
            case .loading(let what):
                HStack(spacing: 8) { ProgressView(); Text(what).font(.body).foregroundStyle(.secondary) }
            case .noReferences(let why), .noFigure(let why):
                Text(why).font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .citation(let surname, let year, let matches):
                if matches.isEmpty {
                    Text(String(format: LZ("這篇論文的 ADS 參考文獻裡找不到 %@ %@"), surname, year))
                        .font(.body).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(matches.prefix(3)) { r in reference(r) }
                    }
                }
            case .figure(let folder, let f, let cite, let image):
                figure(folder, f, cite, image)
            }
        }
        .padding(18)
        .frame(width: 540, alignment: .leading)
        .controlSize(.large)
    }

    private func reference(_ r: ReferenceEntry) -> some View {
        let inLibrary = LibraryCatalog.shared.current().papers.first { p in
            p.meta.ids.bibcode == r.bibcode || (r.doi != nil && p.meta.ids.doi?.lowercased() == r.doi?.lowercased())
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(LibraryEntry.plain(r.title)).font(.title3).bold().fixedSize(horizontal: false, vertical: true)
            Text("\(r.authorLine) · \(r.year) · \(LibraryEntry.journal(r.pub))")
                .font(.body).foregroundStyle(.secondary).lineLimit(2)
            if !r.abstract.isEmpty {
                ScrollView {
                    Text(r.abstract.replacingOccurrences(of: "</?[A-Za-z]+>", with: "", options: .regularExpression))
                        .font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            HStack(spacing: 10) {
                if let p = inLibrary {
                    Label(LZ("在論文庫"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button {
                        model.onClose()
                        if let u = URL(string: "nebula://paper/\(p.meta.citekey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? p.meta.citekey)") {
                            ReaderSession.shared.openLink(u)
                        }
                    } label: { Label(LZ("打開"), systemImage: "book") }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        model.onClose()
                        ReaderSession.shared.requestAdd = r.bibcode
                        ReaderSession.shared.showLibrary = true
                    } label: { Label(LZ("加入論文庫…"), systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
                }
                Button {
                    if let u = URL(string: "https://ui.adsabs.harvard.edu/abs/\(r.bibcode)/abstract") { NSWorkspace.shared.open(u) }
                } label: { Label("ADS", systemImage: "safari") }
                .buttonStyle(.bordered)
            }
            .font(.body)
        }
    }

    private func figure(_ folder: String, _ f: LibraryFigure, _ cite: String, _ image: NSImage?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 400)
                    .background(Color.white)
                    .onDrag { FigurePins.dragProvider(folder: folder, figure: f, cite: cite) }
                    .help(LZ("拖到 Keynote 就是 PDF"))
            } else if !f.located {
                Text(LZ("這張圖還沒有框出位置")).font(.body).foregroundStyle(.secondary)
            }
            Text("\(cite) · \(f.label) · p. \(f.page + 1)").font(.headline)
            if !f.caption.isEmpty {
                ScrollView {
                    Text(f.caption).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
            }
            HStack(spacing: 10) {
                Button {
                    model.onClose()
                    ReaderSession.shared.pendingGotoFigure(folder: folder, page: f.page)
                } label: { Label(LZ("跳到這張圖"), systemImage: "arrow.turn.down.right") }
                .buttonStyle(.bordered)
                if f.located {
                    Button {
                        model.onClose(); FigurePins.pin(folder: folder, figure: f, cite: cite)
                    } label: { Label(LZ("釘成浮動視窗"), systemImage: "pin") }
                    .buttonStyle(.bordered)
                    Button {
                        if let (data, _) = FigurePins.pdfFile(folder: folder, figure: f, cite: cite) {
                            FigureClipboard.copy(data, name: "\(cite)-\(f.label)")
                        }
                        model.onClose()
                    } label: { Label(LZ("複製 PDF"), systemImage: "doc.on.doc") }
                    .buttonStyle(.borderedProminent)
                    .help(LZ("在 Keynote 按 ⌘V 貼上"))
                }
            }
            .font(.body)
        }
    }
}

extension ReaderSession {
    /// Goes to a page of the paper in this folder (its tab, opened if needed).
    func pendingGotoFigure(folder: String, page: Int) {
        openFolder(folder)
        if let id = activeID { pendingGoto = Goto(tab: id, page: page, quote: nil) }
    }
}

// MARK: - Pinned figures

/// Figures pinned as small floating windows, kept above other windows while
/// the user reads the text about them.
@MainActor
enum FigurePins {
    private static var panels: [NSPanel] = []

    static func image(folder: String, figure f: LibraryFigure, maxSide: CGFloat) -> NSImage? {
        let store = LibraryCatalog.shared.store
        guard f.located, let m = store.meta(folder: folder), let name = m.pdf,
              let doc = PDFDocument(url: store.folder(folder).appendingPathComponent(name)),
              let data = FigureVision.png(f, pdf: doc, maxSide: maxSide) else { return nil }
        return NSImage(data: data)
    }

    /// The figure as a one-page PDF file (vector, or the paper's own
    /// bitmap), for dragging into Keynote or the pasteboard.
    static func pdfFile(folder: String, figure f: LibraryFigure, cite: String) -> (Data, URL)? {
        let store = LibraryCatalog.shared.store
        guard f.located, let m = store.meta(folder: folder), let name = m.pdf,
              let doc = PDFDocument(url: store.folder(folder).appendingPathComponent(name)), let page = doc.page(at: f.page),
              let data = FigureClipboard.croppedPDF(page: page, rect: ReaderAnnotations.rect(f.rect)),
              let url = FigureClipboard.tempFile(data, name: "\(m.citekey)-\(f.label.replacingOccurrences(of: " ", with: ""))") else { return nil }
        return (data, url)
    }

    static func dragProvider(folder: String, figure f: LibraryFigure, cite: String) -> NSItemProvider {
        guard let (_, url) = pdfFile(folder: folder, figure: f, cite: cite) else { return NSItemProvider() }
        return NSItemProvider(contentsOf: url) ?? NSItemProvider()
    }

    static func pin(folder: String, figure f: LibraryFigure, cite: String) {
        guard let img = image(folder: folder, figure: f, maxSide: 1400) else { return }
        let aspect = img.size.height / max(img.size.width, 1)
        let width: CGFloat = 520
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: width * aspect + 96),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "\(cite) · \(f.label)"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: PinnedFigureView(folder: folder, figure: f, cite: cite, image: img))
        // Next to the previous pin, else near the top right of the screen.
        if let last = panels.last(where: \.isVisible) {
            panel.setFrameTopLeftPoint(NSPoint(x: last.frame.minX - 24, y: last.frame.maxY - 24))
        } else if let s = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: s.maxX - width - 40, y: s.maxY - 40))
        }
        panels.removeAll { !$0.isVisible }
        panels.append(panel)
        panel.orderFront(nil)
    }

    static var count: Int { panels.filter(\.isVisible).count }
}

/// A pinned figure: the image (drag it into Keynote), its caption, and
/// buttons for the PDF and the page.
/// The pinned figure as a one-page PDF in a PDFView: sharp at any zoom,
/// pinch to zoom, scrolls when zoomed in.
final class PinnedPDFView: PDFView {
    /// Fit the figure to the window until the user zooms. Done here rather
    /// than with autoScales, which fits once at zero size and stays at 10 %.
    var fit = true { didSet { if fit { needsLayout = true } } }

    override func layout() {
        super.layout()
        if fit, bounds.width > 10 { scaleFactor = scaleFactorForSizeToFit }
    }

    override func magnify(with event: NSEvent) {
        fit = false
        super.magnify(with: event)
    }
}

struct PinnedPDF: NSViewRepresentable {
    let data: Data
    let control: PinnedZoom

    func makeNSView(context: Context) -> PinnedPDFView {
        let v = PinnedPDFView()
        v.document = PDFDocument(data: data)
        v.displayMode = .singlePage
        v.displaysPageBreaks = false
        v.backgroundColor = .white
        v.autoScales = false
        v.minScaleFactor = 0.1
        v.maxScaleFactor = 16
        control.view = v
        return v
    }
    func updateNSView(_ v: PinnedPDFView, context: Context) {}
}

/// Zoom buttons for a pinned figure.
@MainActor
final class PinnedZoom: ObservableObject {
    weak var view: PinnedPDFView?
    func zoomIn() { view?.fit = false; view?.zoomIn(nil) }
    func zoomOut() { view?.fit = false; view?.zoomOut(nil) }
    func fit() { view?.fit = true }
}

/// A pinned figure: the figure (pinch or the buttons to zoom), its caption,
/// and buttons for the PDF, Keynote and the page.
struct PinnedFigureView: View {
    let folder: String
    let figure: LibraryFigure
    let cite: String
    let image: NSImage
    @State private var copied = false
    @StateObject private var zoom = PinnedZoom()
    private let pdf: Data?

    init(folder: String, figure: LibraryFigure, cite: String, image: NSImage) {
        self.folder = folder; self.figure = figure; self.cite = cite; self.image = image
        pdf = FigurePins.pdfFile(folder: folder, figure: figure, cite: cite)?.0
    }

    var body: some View {
        VStack(spacing: 0) {
            if let pdf {
                PinnedPDF(data: pdf, control: zoom)
            } else {
                Image(nsImage: image).resizable().scaledToFit().background(Color.white)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !figure.caption.isEmpty {
                    Text(figure.caption).font(.body).lineLimit(2).help(figure.caption)
                }
                HStack(spacing: 10) {
                    Button {
                        if let pdf {
                            FigureClipboard.copy(pdf, name: "\(cite)-\(figure.label)")
                            copied = true
                        }
                    } label: { Label(copied ? LZ("已複製") : LZ("複製 PDF"), systemImage: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.borderedProminent)
                    // Drag this to Keynote (the figure itself scrolls and zooms).
                    Label(LZ("拖到 Keynote"), systemImage: "hand.draw")
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                        .onDrag { FigurePins.dragProvider(folder: folder, figure: figure, cite: cite) }
                        .help(LZ("拖到 Keynote 就是 PDF"))
                    Button {
                        ReaderSession.shared.pendingGotoFigure(folder: folder, page: figure.page)
                    } label: { Label(LZ("跳到這張圖"), systemImage: "arrow.turn.down.right") }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button { zoom.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }.help(LZ("縮小"))
                    Button { zoom.fit() } label: { Image(systemName: "arrow.up.left.and.down.right.magnifyingglass") }.help(LZ("符合視窗"))
                    Button { zoom.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }.help(LZ("放大"))
                }
            }
            .padding(10)
            .controlSize(.large)
        }
    }
}
