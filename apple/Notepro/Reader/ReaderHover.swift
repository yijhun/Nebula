import SwiftUI
import PDFKit
import AppKit

// Reader tier 2 (PAPER-LIBRARY.md §6.2): resting the mouse on a citation
// shows the cited paper's card, resolved through the current paper's ADS
// reference list; on "Fig. 3" or "Table 2" it shows that figure. A figure
// can be pinned as a small floating window.

/// What the citation's own words say about its authors, to tell apart
/// references with the same first author and year: "Smith et al." (three or
/// more), "Smith & Jones" (that second author), "Smith" alone (one author).
/// All unset: nothing known (e.g. read from a reference-list entry).
struct CiteHint: Equatable {
    var etAl = false
    var coauthor: String?
    var single = false
    static func from(etAl: Bool, coauthor: String?) -> CiteHint {
        CiteHint(etAl: etAl, coauthor: coauthor, single: !etAl && coauthor == nil)
    }
}

/// What is under the mouse.
enum HoverTarget: Equatable {
    case citation(surname: String, year: String, hint: CiteHint = CiteHint())
    case figure(label: String)
}

enum HoverText {
    /// A target and where its words are in the text (UTF-16 range).
    struct Hit: Equatable {
        let target: HoverTarget
        let range: NSRange
    }

    static let figurePattern = #"(?i)\b(fig(?:ure)?s?\.?|tables?)\s*((?:[A-Z]\.)?\d+)[a-z]?"#
    /// "Smith et al. (2020)", "Smith & Jones 2019a", "(Smith 2020)":
    /// 1 surname, 2 "et al.", 3 second author, 4 year.
    static let citationPattern = #"([A-Z][\p{L}'’\-]+)(?:\s+(et\s+al\.?)|\s+(?:and|&)\s*([A-Z][\p{L}'’\-]+))?,?\s*\(?((?:19|20)\d{2})[a-z]?"#
    /// Capitalised words before a year that are not authors.
    static let notAuthors: Set<String> = ["Fig", "Figs", "Figure", "Figures", "Table", "Tables", "Section", "Sect", "Eq", "Eqs",
        "Equation", "Appendix", "In", "The", "Since", "During", "Until", "From", "After", "Before", "Between", "By", "On",
        "Received", "Accepted", "Published", "Note"]
    /// Months: a date ("May 2010") when alone before the year, but also
    /// surnames, so "May et al. 2010" and "March & Smith 2010" are citations.
    static let months: Set<String> = ["January", "February", "March", "April", "May", "June", "July",
        "August", "September", "October", "November", "December", "Jan", "Feb", "Mar", "Apr", "Jun", "Jul", "Aug",
        "Sep", "Sept", "Oct", "Nov", "Dec"]

    static func isAuthor(_ word: String, _ hint: CiteHint) -> Bool {
        if notAuthors.contains(word) { return false }
        return !months.contains(word) || hint.etAl || hint.coauthor != nil
    }

    private static func regex(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
    private static let figRe = regex(figurePattern), citeRe = regex(citationPattern)
    private static let yearRe = regex(#"\b((?:19|20)\d{2})[a-z]?\b"#)
    private static let joinerRe = regex(#"^[\s,;]*(?:[a-z][\s,;]+)*$"#)

    /// The citation or figure reference whose words hold `offset` (a UTF-16
    /// index into `text`, the character under the mouse). Only the one
    /// actually pointed at: in "(Smith 2010; Jones 2010)" the second 2010
    /// is Jones. A bare year after a citation ("Smith 2008, 2010",
    /// "Smith et al. 2010a, b, 2012") belongs to it.
    static func hit(in text: String, at offset: Int) -> Hit? {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        func holds(_ r: NSRange) -> Bool { offset >= r.location && offset < r.location + r.length }
        func group(_ m: NSTextCheckingResult, _ i: Int) -> String? {
            let r = m.range(at: i); return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        for m in figRe.matches(in: text, range: all) where holds(m.range) {
            let kind = (group(m, 1) ?? "").lowercased().hasPrefix("tab") ? "Table" : "Figure"
            return Hit(target: .figure(label: "\(kind) \(group(m, 2) ?? "")"), range: m.range)
        }
        var cites: [(range: NSRange, surname: String, hint: CiteHint)] = []
        for m in citeRe.matches(in: text, range: all) {
            guard let surname = group(m, 1), let year = group(m, 4) else { continue }
            let hint = CiteHint.from(etAl: group(m, 2) != nil, coauthor: group(m, 3))
            guard isAuthor(surname, hint) else { continue }
            if holds(m.range) { return Hit(target: .citation(surname: surname, year: year, hint: hint), range: m.range) }
            cites.append((m.range, surname, hint))
        }
        // A bare year: walk back over "," / ";" / "a," to the citation it continues.
        let years = yearRe.matches(in: text, range: all)
        guard let clicked = years.first(where: { holds($0.range) }), let year = group(clicked, 1) else { return nil }
        var pos = clicked.range.location
        for _ in 0..<8 {
            func joins(_ end: Int) -> Bool {
                guard end <= pos, pos - end <= 12 else { return false }
                let gap = ns.substring(with: NSRange(location: end, length: pos - end))
                return joinerRe.firstMatch(in: gap, range: NSRange(location: 0, length: (gap as NSString).length)) != nil
            }
            if let c = cites.last(where: { joins($0.range.location + $0.range.length) }) {
                return Hit(target: .citation(surname: c.surname, year: year, hint: c.hint), range: clicked.range)
            }
            guard let prev = years.last(where: { $0.range.location < pos && joins($0.range.location + $0.range.length) }) else { return nil }
            pos = prev.range.location
        }
        return nil
    }

    /// `hit` for a word in a line (tests and old callers): the word's first
    /// occurrence in the line.
    static func target(word: String, line: String) -> HoverTarget? {
        let r = (line as NSString).range(of: word)
        guard r.location != NSNotFound else { return nil }
        return hit(in: line, at: r.location)?.target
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

/// A target on a page and the words of it on the line pointed at (page space).
struct HoverHit: Equatable {
    let target: HoverTarget
    let rect: CGRect?
}

enum HoverLocate {
    /// The index in `page.string` of the character under `point`.
    /// PDFPage.characterIndex(at:) counts differently from page.string
    /// (it drifts by tens to hundreds of characters down a page), so the
    /// word under the mouse is looked up in the string near that guess and
    /// the occurrence whose own bounds are at the mouse is the one.
    static func textIndex(page: PDFPage, point: CGPoint) -> Int? {
        guard let s = page.string, let ws = page.selectionForWord(at: point),
              let word = ws.string?.trimmingCharacters(in: .whitespacesAndNewlines), !word.isEmpty else { return nil }
        let ns = s as NSString
        let wb = ws.bounds(for: page)
        guard wb.width > 0, wb.insetBy(dx: -2, dy: -2).contains(point) else { return nil }
        let guess = min(max(page.characterIndex(at: point), 0), ns.length)
        func search(_ lo: Int, _ hi: Int) -> Int? {
            var best: (index: Int, d: CGFloat)?
            var r = ns.range(of: word, range: NSRange(location: lo, length: hi - lo))
            while r.location != NSNotFound {
                if let b = page.selection(for: r)?.bounds(for: page) {
                    let d = hypot(b.midX - wb.midX, b.midY - wb.midY)
                    if d < (best?.d ?? 3) {
                        let frac = b.width > 0 ? (point.x - b.minX) / b.width : 0
                        best = (r.location + min(max(Int(frac * CGFloat(r.length)), 0), r.length - 1), d)
                    }
                }
                let next = r.location + max(r.length, 1)
                guard next < hi else { break }
                r = ns.range(of: word, range: NSRange(location: next, length: hi - next))
            }
            return best?.index
        }
        return search(max(0, guess - 400), min(ns.length, guess + 800)) ?? search(0, ns.length)
    }

    /// The citation or figure reference whose words hold the character
    /// under the mouse, read from the page's text around it (so a citation
    /// broken across lines is whole).
    static func hit(page: PDFPage, point: CGPoint) -> HoverHit? {
        guard let ci = textIndex(page: page, point: point), let s = page.string else { return nil }
        let ns = s as NSString
        let lo = max(0, ci - 240), hi = min(ns.length, ci + 240)
        // Same length: newlines become spaces, so offsets still line up.
        let text = ns.substring(with: NSRange(location: lo, length: hi - lo))
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        guard let h = HoverText.hit(in: text, at: ci - lo) else { return nil }
        let r = NSRange(location: lo + h.range.location, length: h.range.length)
        let rects = (page.selection(for: r)?.selectionsByLine() ?? []).map { $0.bounds(for: page) }
        let rect = rects.first(where: { $0.insetBy(dx: -2, dy: -2).contains(point) })
            ?? rects.min(by: { abs($0.midY - point.y) < abs($1.midY - point.y) })
        return HoverHit(target: h.target, rect: rect)
    }
}

/// `Nebula --reader-cite-check [--library <dir>] [--limit N] [--only <citekey>]`: for papers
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
        var clicks = 0, clickedRight = 0, clickedOther = 0
        var wrongClicks: [String] = []
        let re = HoverText.citationPattern
        let only = value("--only")
        for p in store.allPapers() where p.meta.ids.bibcode != nil && p.meta.pdf != nil && (only == nil || p.folder == only || p.meta.citekey == only) {
            guard papers < limit, let doc = PDFDocument(url: store.folder(p.folder).appendingPathComponent(p.meta.pdf!)) else { continue }
            papers += 1
            guard let refs = PaperReferences.load(folder: p.folder, store: store), !refs.isEmpty else { noList += 1; continue }
            var seen = Set<String>()
            // Click each citation's surname and year where they are drawn:
            // the card must be for that citation, not a neighbour.
            let citeRe = try! NSRegularExpression(pattern: HoverText.citationPattern)
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i), let text = page.string else { continue }
                let ns = text as NSString
                for m in citeRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    let surname = ns.substring(with: m.range(at: 1)), year = ns.substring(with: m.range(at: 4))
                    let hint = CiteHint.from(etAl: m.range(at: 2).location != NSNotFound, coauthor: m.range(at: 3).location != NSNotFound ? "" : nil)
                    if !HoverText.isAuthor(surname, hint) { continue }
                    for part in [m.range(at: 1), m.range(at: 4)] {
                        guard let b = page.selection(for: NSRange(location: part.location, length: 1))?.bounds(for: page), b.width > 0 else { continue }
                        clicks += 1
                        let got = HoverLocate.hit(page: page, point: CGPoint(x: b.midX, y: b.midY))?.target
                        if case .citation(let s, let y, _)? = got, s == surname, y == year { clickedRight += 1; continue }
                        if got != nil { clickedOther += 1 }
                        if got != nil || wrongClicks.count < 4, wrongClicks.count < 16 { wrongClicks.append("\(p.meta.citekey) p\(i + 1): \(surname) \(year) → \(got.map { "\($0)" } ?? "nothing")") }
                    }
                }
            }
            for i in 0..<doc.pageCount {
                for m in LibraryFigures.matches(re, in: doc.page(at: i)?.string ?? "") {
                    let surname = m[1], year = m[4]
                    let hint = CiteHint.from(etAl: !m[2].isEmpty, coauthor: m[3].isEmpty ? nil : m[3])
                    if !HoverText.isAuthor(surname, hint) { continue }
                    guard seen.insert("\(surname) \(year)").inserted else { continue }
                    switch PaperReferences.match(surname, year, hint: hint, in: refs).count {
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
        print(String(format: "clicks on a citation's surname or year: %d, found that citation %d (%.1f%%), another one %d, nothing %d",
                     clicks, clickedRight, 100.0 * Double(clickedRight) / Double(max(1, clicks)), clickedOther, clicks - clickedRight - clickedOther))
        for w in wrongClicks { print("  wrong: \(w)") }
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
    /// When several do, the citation's own words narrow them: "& Jones" is
    /// the second author, "et al." three or more authors, a lone surname
    /// one author (kept only if that leaves something).
    static func match(_ surname: String, _ year: String, hint: CiteHint = CiteHint(), in refs: [ReferenceEntry]) -> [ReferenceEntry] {
        let s = fold(surname)
        func family(_ a: String) -> String { fold(a.split(separator: ",").first.map(String.init) ?? a) }
        var found = refs.filter { $0.year == year && (fold($0.firstSurname) == s || fold($0.firstSurname).hasSuffix(" " + s)) }
        if found.isEmpty {
            // The word may be the second author ("Zhang & Ho 1997").
            return refs.filter { $0.year == year && $0.authors.count > 1 && family($0.authors[1]) == s }
        }
        if found.count > 1 {
            let narrower: [ReferenceEntry]
            if let co = hint.coauthor.map(fold) {
                narrower = found.filter { $0.authors.count == 2 && family($0.authors[1]) == co }
            } else if hint.etAl {
                narrower = found.filter { $0.authors.count >= 3 }
            } else if hint.single {
                narrower = found.filter { $0.authors.count == 1 }
            } else {
                narrower = found
            }
            if !narrower.isEmpty { found = narrower }
        }
        return found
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
        let key = LibraryCatalog.shared.store.meta(folder: folder)?.citekey ?? ""
        return FigureDrag.provider(file: url, .init(citekey: key, label: f.label, page: f.page))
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
    override func smartMagnify(with event: NSEvent) {
        fit = false
        super.smartMagnify(with: event)
    }
    /// The pinch itself goes to the scroll view inside (see PDFPinch).
    private var pinch: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pinch == nil, window != nil { pinch = PDFPinch.observe(self) { [weak self] in self?.fit = false } }
    }
    deinit { pinch.map(NotificationCenter.default.removeObserver) }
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
