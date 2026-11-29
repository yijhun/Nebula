import Foundation
import PDFKit

// Adding papers to the library (PAPER-LIBRARY.md §4.6): by identifier (DOI,
// arXiv id, ADS bibcode, or a URL holding one), from a dropped PDF, from an
// ADS/arXiv search result, and by Claude (`library_add`). Every path makes a
// `Proposal` first: what would be added, and which paper it duplicates, so
// the user sees it before anything is written.
//
// Metadata comes from ADS, then arXiv's API or doi.org. The network calls go
// through `Net`, so the self-test runs offline.

enum LibraryAdd {

    /// `Nebula --library-add <identifier or URL> [--library <dir>] [--apply] [--download-pdf]`
    /// Prints what would be added. `--apply` writes it; a PDF is downloaded
    /// only with `--download-pdf`.
    static func runCLI() -> Never {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return (args[i + 1] as NSString).expandingTildeInPath
        }
        guard let raw = value("--library-add") else { print("usage: Nebula --library-add <id> [--library <dir>] [--apply]"); exit(2) }
        let store = PaperLibraryStore(root: value("--library").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? PaperLibraryStore.defaultRoot)
        guard let id = parse(raw) else { print("Not an identifier: \(raw)"); exit(2) }
        do {
            let net = Net.live()
            let p = try propose(id, store: store, net: net)
            let m = p.meta, f = m.bibliographic.fields
            print("\(id.label) → \(p.source)")
            print("  citekey  \(m.citekey)")
            print("  type     \(m.bibliographic.itemType)  (\(m.version ?? "?"))")
            print("  title    \(m.title)")
            print("  authors  \(m.bibliographic.creators.prefix(4).map { "\($0.family), \($0.given)" }.joined(separator: "; "))\(m.bibliographic.creators.count > 4 ? " …" : "")")
            print("  year     \(m.year)   journal \(f["publicationTitle"] ?? f["bookTitle"] ?? f["proceedingsTitle"] ?? f["publisher"] ?? "")  vol \(f["volume"] ?? "")  pages \(f["pages"] ?? "")")
            print("  ids      doi \(m.ids.doi ?? "—")  arXiv \(m.ids.arxiv ?? "—")  bibcode \(m.ids.bibcode ?? "—")")
            print("  PDF      \(p.arxivPDF?.absoluteString ?? "none to download")")
            if let d = p.duplicate { print("  ALREADY IN LIBRARY: \(d)\(p.duplicateHasPDF ? "" : " (no PDF)")") }
            print(LibraryBib.entry(m, dialect: .bibtex))
            if args.contains("--apply") {
                let folder = try commit(p, store: store, net: net, downloadPDF: args.contains("--download-pdf"))
                print("Added: \(store.folder(folder).path)")
            }
            exit(0)
        } catch {
            print("Failed: \(error.localizedDescription)")
            exit(1)
        }
    }

    // MARK: Identifiers

    enum Identifier: Equatable, Hashable {
        case doi(String), arxiv(String), bibcode(String)

        var text: String {
            switch self { case .doi(let s), .arxiv(let s), .bibcode(let s): return s }
        }
        var label: String {
            switch self {
            case .doi(let s): return "DOI \(s)"
            case .arxiv(let s): return "arXiv:\(s)"
            case .bibcode(let s): return s
            }
        }
        /// The ADS query that finds exactly this paper.
        var adsQuery: String {
            switch self {
            case .doi(let s): return "doi:\"\(s)\""
            case .arxiv(let s): return "identifier:\"arXiv:\(s)\""
            case .bibcode(let s): return "bibcode:\"\(s)\""
            }
        }
    }

    static let doiPattern = #"10\.\d{4,9}/[^\s"<>]+"#
    static let arxivNew = #"\d{4}\.\d{4,5}"#
    static let arxivOld = #"[a-z\-]+(?:\.[A-Z]{2})?/\d{7}"#
    static let bibcodePattern = #"^\d{4}[A-Za-z&.]{1,5}[A-Za-z0-9.&]{9,14}[A-Z.]$"#

    /// One identifier from what the user pasted: a bare DOI / arXiv id /
    /// bibcode, or an arXiv, ADS, doi.org or journal URL containing one.
    static func parse(_ raw: String) -> Identifier? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        s = s.removingPercentEncoding ?? s
        // PDF text turns a DOI's hyphen into an en dash at times.
        s = s.replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "‐", with: "-")
        let lower = s.lowercased()

        // ADS abstract page: .../abs/<bibcode>/...
        if lower.contains("adsabs.harvard.edu"), let r = s.range(of: #"/abs/([^/?#]+)"#, options: .regularExpression) {
            let code = String(s[r].dropFirst(5))
            if code.count == 19 { return .bibcode(code) }
            if let id = parse(code) { return id }
        }
        // arXiv page or PDF: .../abs/2101.01234v2, .../pdf/astro-ph/0108022
        if lower.contains("arxiv.org") {
            for p in [arxivNew, arxivOld] {
                if let r = s.range(of: p, options: .regularExpression) { return .arxiv(String(s[r])) }
            }
        }
        if let r = s.range(of: #"(?i)^arxiv:\s*"#, options: .regularExpression) {
            let rest = String(s[r.upperBound...])
            for p in [arxivNew, arxivOld] {
                if let m = rest.range(of: "^" + p, options: .regularExpression) { return .arxiv(String(rest[m])) }
            }
        }
        if s.range(of: "^" + arxivNew + #"(v\d+)?$"#, options: .regularExpression) != nil {
            return .arxiv(s.replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression))
        }
        if s.range(of: "^" + arxivOld + #"(v\d+)?$"#, options: .regularExpression) != nil {
            return .arxiv(s.replacingOccurrences(of: #"v\d+$"#, with: "", options: .regularExpression))
        }
        if s.count == 19, s.range(of: bibcodePattern, options: .regularExpression) != nil { return .bibcode(s) }
        // Any DOI, bare or inside a URL (doi.org, a journal's /doi/ page).
        if let r = s.range(of: doiPattern, options: .regularExpression) {
            var d = String(s[r])
            while let last = d.last, ".,;)]}".contains(last) { d.removeLast() }
            for suffix in ["/abstract", "/full", "/pdf", "/meta"] where d.lowercased().hasSuffix(suffix) {
                d.removeLast(suffix.count)
            }
            return .doi(d.lowercased())
        }
        return nil
    }

    /// Identifiers printed on a PDF's first pages: the arXiv stamp in the
    /// margin, then DOIs. The paper's own DOI is usually the first one, but
    /// a page can cite others, so callers check the title (`proposeForPDF`).
    static func identifiers(inPDF url: URL) -> [Identifier] {
        guard let doc = PDFDocument(url: url) else { return [] }
        var text = ""
        for i in 0..<min(2, doc.pageCount) { text += (doc.page(at: i)?.string ?? "") + "\n" }
        return identifiers(inText: text)
    }

    static func identifiers(inText text: String) -> [Identifier] {
        var out: [Identifier] = []
        func add(_ id: Identifier) { if !out.contains(id) { out.append(id) } }
        let ns = text as NSString
        if let re = try? NSRegularExpression(pattern: #"arXiv:\s?(\d{4}\.\d{4,5}|[a-z\-]+/\d{7})(v\d+)?"#) {
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                add(.arxiv(ns.substring(with: m.range(at: 1))))
            }
        }
        if let re = try? NSRegularExpression(pattern: doiPattern) {
            for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let id = parse(ns.substring(with: m.range)) { add(id) }
            }
        }
        return out
    }

    // MARK: Network

    /// Network access, injectable for the self-test.
    struct Net {
        /// ADS search (query, fields, rows) → docs. Nil when no ADS token.
        var ads: LibraryADS.Fetch?
        /// Plain GET with headers → (status, body).
        var get: (_ url: URL, _ headers: [String: String]) throws -> (Int, Data)

        static func live() -> Net {
            let token = LiteratureSearch.adsToken
            return Net(ads: token.isEmpty ? nil : LibraryADS.liveFetch(), get: { url, headers in
                var req = URLRequest(url: url)
                req.timeoutInterval = 60
                req.setValue("Nebula paper library", forHTTPHeaderField: "User-Agent")
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
                var out: Result<(Int, Data), Error> = .failure(URLError(.unknown))
                let done = DispatchSemaphore(value: 0)
                URLSession.shared.dataTask(with: req) { data, resp, err in
                    defer { done.signal() }
                    if let err { out = .failure(err); return }
                    out = .success(((resp as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
                }.resume()
                done.wait()
                return try out.get()
            })
        }
    }

    static let adsFields = "bibcode,title,author,year,pubdate,pub,volume,issue,page,page_range,doi,identifier,doctype,abstract,keyword"

    // MARK: Proposals

    struct Proposal: Identifiable {
        var id: String { meta.citekey }
        var meta: PaperMeta
        /// Where the metadata came from: "ADS", "arXiv", "doi.org".
        var source: String
        /// A PDF the user dropped, or the arXiv PDF to download on add.
        var pdfFile: URL?
        var arxivPDF: URL?
        /// The library folder of the same paper, when it is already there.
        var duplicate: String?
        var duplicateHasPDF = false
        /// For a dropped PDF: how much of the record's title is on its first
        /// pages (0–1). Low means the identifier found may be another paper's.
        var pdfTitleScore: Double?
        var titleMatchesPDF: Bool { (pdfTitleScore ?? 1) >= 0.6 }
    }

    enum AddError: LocalizedError {
        case notFound(String), noIdentifier, badPDF, exists(String)
        var errorDescription: String? {
            switch self {
            case .notFound(let s): return "\(LZ("找不到這篇論文的資料")): \(s)"
            case .noIdentifier: return LZ("看不出這是 DOI、arXiv 編號、bibcode 或網址")
            case .badPDF: return LZ("下載的檔案不是 PDF")
            case .exists(let s): return "\(LZ("論文庫已經有這篇")): \(s)"
            }
        }
    }

    /// Looks the identifier up and returns what would be added. Nothing is
    /// written. Call off the main thread: it waits on the network.
    static func propose(_ id: Identifier, store: PaperLibraryStore, net: Net, pdfFile: URL? = nil) throws -> Proposal {
        let papers = store.allPapers()
        var meta: PaperMeta?
        var source = ""
        if let ads = net.ads, let d = try ads(id.adsQuery, adsFields, 1).first {
            meta = fromADS(d); source = "ADS"
        }
        if meta == nil, case .arxiv(let a) = id, let m = try arxiv(a, net: net) { meta = m; source = "arXiv" }
        if meta == nil, case .doi(let d) = id, let m = try doiOrg(d, net: net) { meta = m; source = "doi.org" }
        guard var m = meta else { throw AddError.notFound(id.label) }
        m.citekey = citekey(m, taken: takenKeys(papers))
        var p = Proposal(meta: m, source: source, pdfFile: pdfFile)
        if let f = pdfFile, let text = LibraryADS.firstPageText(f) {
            p.pdfTitleScore = LibraryADS.titleScore(LibraryEntry.plain(m.title), in: text)
        }
        if pdfFile == nil, let a = m.ids.arxiv { p.arxivPDF = URL(string: "https://arxiv.org/pdf/\(a)") }
        if let dup = duplicate(m, in: papers) {
            p.duplicate = dup.folder
            p.duplicateHasPDF = dup.meta.pdf != nil
        }
        return p
    }

    /// The proposal for a dropped PDF: the first identifier on it whose
    /// record's title is on the page (up to three tried), else the first.
    static func proposeForPDF(_ pdf: URL, store: PaperLibraryStore, net: Net) throws -> Proposal? {
        var first: Proposal?
        for id in identifiers(inPDF: pdf).prefix(3) {
            guard let p = try? propose(id, store: store, net: net, pdfFile: pdf) else { continue }
            if p.titleMatchesPDF { return p }
            if first == nil { first = p }
        }
        return first
    }

    /// `Nebula --library-drop-check [--library <dir>]`: for papers that have a
    /// PDF and a DOI or arXiv id, how often the identifiers found on the PDF
    /// include the paper's own, and how often it is the first. Offline.
    static func dropCheckCLI() -> Never {
        let args = CommandLine.arguments
        let lib = args.firstIndex(of: "--library").map { args[$0 + 1] }
        let store = PaperLibraryStore(root: lib.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                                      ?? PaperLibraryStore.defaultRoot)
        var total = 0, firstOwn = 0, anyOwn = 0, none = 0
        var misses: [String] = []
        for p in store.allPapers() {
            guard let name = p.meta.pdf else { continue }
            let own = Set([p.meta.ids.doi?.lowercased(), p.meta.ids.arxiv?.lowercased(),
                           (p.meta.bibliographic.fields["DOI"])?.lowercased()].compactMap { $0 })
            guard !own.isEmpty else { continue }
            total += 1
            let found = identifiers(inPDF: store.folder(p.folder).appendingPathComponent(name)).map { $0.text.lowercased() }
            if found.isEmpty { none += 1; continue }
            if own.contains(found[0]) { firstOwn += 1 }
            if found.prefix(3).contains(where: own.contains) { anyOwn += 1 } else if misses.count < 15 {
                misses.append("\(p.meta.citekey): found \(found.prefix(3).joined(separator: ", "))")
            }
        }
        print("\(total) papers with a PDF and an identifier: own id first \(firstOwn), in the first three \(anyOwn), nothing found \(none)")
        for m in misses { print("  \(m)") }
        exit(0)
    }

    /// Writes a proposal into the library: a new folder, or, for a paper
    /// already there without a PDF, just the PDF. Returns the folder name.
    @discardableResult
    static func commit(_ p: Proposal, store: PaperLibraryStore, net: Net?, downloadPDF: Bool) throws -> String {
        let fm = FileManager.default
        var pdfData: Data?
        if let f = p.pdfFile { pdfData = try Data(contentsOf: f) }
        else if downloadPDF, let url = p.arxivPDF, let net {
            let (status, data) = try net.get(url, [:])
            if status == 200, isPDF(data) { pdfData = data }
        }
        if let d = pdfData, !isPDF(d) { throw AddError.badPDF }

        if let dup = p.duplicate {
            // Already in the library: only a missing PDF is added.
            guard !p.duplicateHasPDF, let data = pdfData, var m = store.meta(folder: dup) else {
                throw AddError.exists(store.meta(folder: dup)?.citekey ?? dup)
            }
            let dir = store.folder(dup)
            let name = LibraryMerge.uniqueName("paper.pdf", in: dir)
            try data.write(to: dir.appendingPathComponent(name), options: .atomic)
            m.pdf = name
            try store.write(m, to: dir.appendingPathComponent("meta.json"))
            notifyChanged()
            return dup
        }

        var m = p.meta
        var folder = ZoteroImportPlanner.safeFolderName(m.citekey)
        var n = 2
        while fm.fileExists(atPath: store.folder(folder).path) { folder = ZoteroImportPlanner.safeFolderName(m.citekey) + "-\(n)"; n += 1 }
        let dir = store.folder(folder)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = pdfData {
            try data.write(to: dir.appendingPathComponent("paper.pdf"), options: .atomic)
            m.pdf = "paper.pdf"
        } else {
            m.pdf = nil
        }
        try store.write([LibraryAnnotation](), to: dir.appendingPathComponent("annotations.json"))
        try store.write([LibraryFigure](), to: dir.appendingPathComponent("figures.json"))
        try store.write(m, to: dir.appendingPathComponent("meta.json"))
        notifyChanged()
        return folder
    }

    static func isPDF(_ d: Data) -> Bool {
        guard d.starts(with: Array("%PDF".utf8)), let doc = PDFDocument(data: d) else { return false }
        return doc.pageCount > 0
    }

    /// Tells the other Nebula windows (the notes app, the reader) to reload.
    static let changedNotification = Notification.Name("com.notepro.library.changed")
    static func notifyChanged() {
        DistributedNotificationCenter.default().postNotificationName(changedNotification, object: nil,
                                                                     userInfo: nil, deliverImmediately: true)
        LibraryCatalog.shared.invalidate()
    }

    // MARK: Duplicates and citekeys

    static func takenKeys(_ papers: [(folder: String, meta: PaperMeta)]) -> Set<String> {
        var s = Set<String>()
        for p in papers { s.insert(p.folder); s.insert(p.meta.citekey); s.formUnion(p.meta.aliases) }
        return s
    }

    /// The library paper this one duplicates (§4.4): same DOI (not an arXiv
    /// DOI), arXiv id or bibcode, else the same title and year.
    static func duplicate(_ m: PaperMeta, in papers: [(folder: String, meta: PaperMeta)]) -> (folder: String, meta: PaperMeta)? {
        func journalDOI(_ d: String?) -> String? { d.flatMap { $0.lowercased().hasPrefix("10.48550/") ? nil : $0.lowercased() } }
        func titleKey(_ t: String, _ y: String) -> String {
            String(String.UnicodeScalarView(t.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })) + "|" + y
        }
        let doi = journalDOI(m.ids.doi), ax = m.ids.arxiv?.lowercased(), bc = m.ids.bibcode
        let tk = titleKey(m.title, m.year)
        for p in papers {
            let o = p.meta
            if let doi, journalDOI(o.ids.doi) == doi { return p }
            if let ax, o.ids.arxiv?.lowercased() == ax { return p }
            if let bc, o.ids.bibcode == bc { return p }
        }
        if tk.count >= 14 { return papers.first { titleKey($0.meta.title, $0.meta.year) == tk } }
        return nil
    }

    /// Better BibTeX's default key: first author's family name (lowercase,
    /// ASCII), the first three title words that aren't function words, and
    /// the year — `smithDisksAroundYoung2020` — with a/b/c when taken.
    static func citekey(_ m: PaperMeta, taken: Set<String>) -> String {
        let first = m.bibliographic.creators.first { $0.role == "author" } ?? m.bibliographic.creators.first
        func ascii(_ s: String) -> String {
            let folded = s.folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en"))
            return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII }.map(Character.init))
        }
        let family = ascii((first?.family ?? "").lowercased())
        let plain = LibraryEntry.plain(m.title)
        // Words split at spaces and dashes; a hyphen, slash or apostrophe
        // joins ("High-mass" → "Highmass", "Disk/Jet" → "DiskJet").
        // One-letter words and function words are skipped.
        let words = plain.split(whereSeparator: { $0.isWhitespace || $0 == "–" || $0 == "—" }).map(String.init)
            .map { w -> String in
                let joined = String(w.filter { $0.isLetter || $0.isNumber })
                return joined.prefix(1).uppercased() + joined.dropFirst()
            }
            .filter { $0.count > 1 && !LibraryBib.smallWords.contains($0.lowercased()) }
        let short = words.prefix(3).map(ascii).joined()
        let base = family + short + m.year
        guard taken.contains(base) else { return base }
        for c in "abcdefghijklmnopqrstuvwxyz" where !taken.contains(base + String(c)) { return base + String(c) }
        return base + "-" + UUID().uuidString.prefix(4)
    }

    // MARK: Metadata sources

    static func nowStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }

    static func person(_ s: String) -> PersonName {
        let parts = s.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count == 2 { return PersonName(family: parts[0], given: parts[1]) }
        let words = s.split(separator: " ").map(String.init)
        guard words.count > 1 else { return PersonName(family: s, given: "") }
        return PersonName(family: words.last!, given: words.dropLast().joined(separator: " "))
    }

    static func newMeta(itemType: String, title: String, year: String, creators: [PersonName],
                        fields: [String: String], ids: PlanIDs, version: String?) -> PaperMeta {
        var f = fields.filter { !$0.value.isEmpty }
        f["title"] = title
        return PaperMeta(citekey: "", ids: ids, title: title, year: year,
                         bibliographic: Bibliographic(itemType: itemType, fields: f, creators: creators),
                         status: "unread", version: version, pdf: nil, added: nowStamp())
    }

    /// An ADS record in Zotero's field names, which LibraryBib maps.
    static func fromADS(_ d: [String: Any]) -> PaperMeta {
        func str(_ k: String) -> String { (d[k] as? String) ?? ((d[k] as? [String])?.first ?? "") }
        let bibcode = str("bibcode")
        let doctype = str("doctype")
        let identifiers = d["identifier"] as? [String] ?? []
        let arxiv = identifiers.lazy.compactMap { s -> String? in
            guard s.lowercased().hasPrefix("arxiv:") else { return nil }
            return String(s.dropFirst(6))
        }.first
        let itemType: String
        switch doctype {
        case "eprint": itemType = "preprint"
        case "inproceedings", "abstract": itemType = "conferencePaper"
        case "book": itemType = "book"
        case "inbook": itemType = "bookSection"
        case "phdthesis", "mastersthesis": itemType = "thesis"
        default: itemType = "journalArticle"
        }
        let year = str("year")
        // ADS pubdate is "2023-05-00"; Zotero keeps "sortable as-entered".
        let pubdate = str("pubdate")
        let entered = pubdate.replacingOccurrences(of: "-00", with: "")
        var fields: [String: String] = [
            "date": pubdate.isEmpty ? year : "\(pubdate) \(entered)",
            "volume": str("volume"), "issue": str("issue"),
            // An eprint's "page" is its arXiv id, not a page.
            "pages": str("page").lowercased().hasPrefix("arxiv") ? "" : (str("page_range").isEmpty ? str("page") : str("page_range")),
            "DOI": str("doi"), "abstractNote": str("abstract"),
            "url": "https://ui.adsabs.harvard.edu/abs/\(bibcode)",
            "libraryCatalog": "NASA ADS",
        ]
        let pub = str("pub")
        switch itemType {
        case "preprint":
            fields["repository"] = "arXiv"
            if let a = arxiv { fields["archiveID"] = "arXiv:\(a)" }
        case "conferencePaper": fields["proceedingsTitle"] = pub
        case "bookSection": fields["bookTitle"] = pub
        case "book": break                  // ADS's "pub" is the book's own title
        default: fields["publicationTitle"] = pub
        }
        // ADS titles often end with a full stop; Zotero's don't.
        var title = adsText(str("title"))
        if title.hasSuffix("."), !title.hasSuffix("..") { title.removeLast() }
        var m = newMeta(itemType: itemType, title: title, year: year,
                        creators: (d["author"] as? [String] ?? []).map(person), fields: fields,
                        ids: PlanIDs(doi: str("doi").isEmpty ? nil : str("doi").lowercased(), arxiv: arxiv,
                                     bibcode: bibcode.isEmpty ? nil : bibcode),
                        version: itemType == "preprint" ? "preprint" : "published")
        m.keywords = d["keyword"] as? [String] ?? []
        return m
    }

    /// ADS titles carry `<SUB>`/`<SUP>` in capitals; Zotero's markup is lowercase.
    static func adsText(_ s: String) -> String {
        s.replacingOccurrences(of: "<SUB>", with: "<sub>").replacingOccurrences(of: "</SUB>", with: "</sub>")
            .replacingOccurrences(of: "<SUP>", with: "<sup>").replacingOccurrences(of: "</SUP>", with: "</sup>")
            .replacingOccurrences(of: "<I>", with: "<i>").replacingOccurrences(of: "</I>", with: "</i>")
    }

    /// arXiv's own API, when ADS has no token or no record yet.
    static func arxiv(_ id: String, net: Net) throws -> PaperMeta? {
        guard let url = URL(string: "https://export.arxiv.org/api/query?id_list=\(id)") else { return nil }
        let (status, data) = try net.get(url, [:])
        guard status == 200, let p = ArxivParser(data).parse().first, !p.title.isEmpty else { return nil }
        let fields = ["date": "\(p.year)-00-00 \(p.year)", "url": "https://arxiv.org/abs/\(id)", "abstractNote": p.abstract,
                      "repository": "arXiv", "archiveID": "arXiv:\(id)", "DOI": p.doi.isEmpty ? "10.48550/arXiv.\(id)" : p.doi,
                      "libraryCatalog": "arXiv.org"]
        return newMeta(itemType: "preprint", title: p.title, year: p.year, creators: p.authors.map(person),
                       fields: fields, ids: PlanIDs(doi: nil, arxiv: id, bibcode: nil), version: "preprint")
    }

    /// doi.org content negotiation (CSL JSON), for papers ADS doesn't have.
    static func doiOrg(_ doi: String, net: Net) throws -> PaperMeta? {
        guard let url = URL(string: "https://doi.org/\(doi)") else { return nil }
        let (status, data) = try net.get(url, ["Accept": "application/vnd.citationstyles.csl+json"])
        guard status == 200, let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func str(_ k: String) -> String {
            if let s = d[k] as? String { return s }
            if let a = d[k] as? [String] { return a.first ?? "" }
            if let i = d[k] as? Int { return String(i) }
            return ""
        }
        let parts = ((d["issued"] as? [String: Any])?["date-parts"] as? [[Any]])?.first ?? []
        let ymd = parts.compactMap { ($0 as? Int) ?? Int("\($0)") }
        let year = ymd.first.map(String.init) ?? ""
        let sortable = [year, ymd.count > 1 ? String(format: "%02d", ymd[1]) : "00",
                        ymd.count > 2 ? String(format: "%02d", ymd[2]) : "00"].joined(separator: "-")
        let entered = sortable.replacingOccurrences(of: "-00", with: "")
        let type = str("type")
        let itemType: String = ["article-journal": "journalArticle", "journal-article": "journalArticle",
                                "book": "book", "monograph": "book", "edited-book": "book", "reference-book": "book",
                                "chapter": "bookSection", "book-chapter": "bookSection",
                                "paper-conference": "conferencePaper", "proceedings-article": "conferencePaper",
                                "posted-content": "preprint", "thesis": "thesis", "dissertation": "thesis",
                                "report": "report"][type] ?? "journalArticle"
        var fields: [String: String] = ["date": year.isEmpty ? "" : "\(sortable) \(entered)", "volume": str("volume"),
                                        "issue": str("issue"), "pages": str("page"), "DOI": doi, "url": str("URL"),
                                        "publisher": str("publisher"), "ISBN": str("ISBN"), "ISSN": str("ISSN"),
                                        "libraryCatalog": "DOI.org (Crossref)"]
        let container = str("container-title")
        switch itemType {
        case "bookSection": fields["bookTitle"] = container
        case "conferencePaper": fields["proceedingsTitle"] = container
        case "book": break
        default: fields["publicationTitle"] = container; fields["journalAbbreviation"] = str("container-title-short")
        }
        let people = (d["author"] as? [[String: Any]] ?? []).map {
            PersonName(family: ($0["family"] as? String) ?? ($0["literal"] as? String) ?? "", given: $0["given"] as? String ?? "")
        }
        return newMeta(itemType: itemType, title: str("title"), year: year, creators: people, fields: fields,
                       ids: PlanIDs(doi: doi.lowercased(), arxiv: nil, bibcode: nil), version: "published")
    }
}
