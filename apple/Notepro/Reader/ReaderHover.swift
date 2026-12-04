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
                HStack { ProgressView().controlSize(.small); Text(what).font(.caption).foregroundStyle(.secondary) }
            case .noReferences(let why), .noFigure(let why):
                Text(why).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .citation(let surname, let year, let matches):
                if matches.isEmpty {
                    Text(String(format: LZ("這篇論文的 ADS 參考文獻裡找不到 %@ %@"), surname, year))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(matches.prefix(3)) { r in reference(r) }
                    }
                }
            case .figure(let folder, let f, let cite, let image):
                figure(folder, f, cite, image)
            }
        }
        .padding(12)
        .frame(width: 420, alignment: .leading)
    }

    private func reference(_ r: ReferenceEntry) -> some View {
        let inLibrary = LibraryCatalog.shared.current().papers.first { p in
            p.meta.ids.bibcode == r.bibcode || (r.doi != nil && p.meta.ids.doi?.lowercased() == r.doi?.lowercased())
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(LibraryEntry.plain(r.title)).font(.callout).bold().fixedSize(horizontal: false, vertical: true)
            Text("\(r.authorLine) · \(r.year) · \(LibraryEntry.journal(r.pub))").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if !r.abstract.isEmpty {
                Text(r.abstract.replacingOccurrences(of: "</?[A-Za-z]+>", with: "", options: .regularExpression))
                    .font(.caption).lineLimit(6).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if let p = inLibrary {
                    Label(LZ("在論文庫"), systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
                    Button(LZ("打開")) {
                        model.onClose()
                        if let u = URL(string: "nebula://paper/\(p.meta.citekey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? p.meta.citekey)") {
                            ReaderSession.shared.openLink(u)
                        }
                    }
                } else {
                    Button(LZ("加入論文庫…")) {
                        model.onClose()
                        ReaderSession.shared.requestAdd = r.bibcode
                        ReaderSession.shared.showLibrary = true
                    }
                }
                Button("ADS") {
                    if let u = URL(string: "https://ui.adsabs.harvard.edu/abs/\(r.bibcode)/abstract") { NSWorkspace.shared.open(u) }
                }
            }
            .buttonStyle(.link).font(.caption)
        }
    }

    private func figure(_ folder: String, _ f: LibraryFigure, _ cite: String, _ image: NSImage?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 300)
                    .background(Color.white)
            } else if !f.located {
                Text(LZ("這張圖還沒有框出位置")).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(f.label) · p. \(f.page + 1)").font(.caption).bold()
            if !f.caption.isEmpty { Text(f.caption).font(.caption).lineLimit(5).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: 12) {
                Button(LZ("跳到這張圖")) {
                    model.onClose()
                    ReaderSession.shared.pendingGotoFigure(folder: folder, page: f.page)
                }
                if f.located {
                    Button(LZ("釘成浮動視窗")) { model.onClose(); FigurePins.pin(folder: folder, figure: f, cite: cite) }
                }
            }
            .buttonStyle(.link).font(.caption)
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

    static func pin(folder: String, figure f: LibraryFigure, cite: String) {
        guard let img = image(folder: folder, figure: f, maxSide: 1400) else { return }
        let aspect = img.size.height / max(img.size.width, 1)
        let width: CGFloat = 420
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: width * aspect + 28),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "\(cite) · \(f.label)"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView:
            VStack(spacing: 0) {
                Image(nsImage: img).resizable().scaledToFit().background(Color.white)
                if !f.caption.isEmpty {
                    Text(f.caption).font(.caption2).lineLimit(1).truncationMode(.tail).padding(4).help(f.caption)
                }
            })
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
