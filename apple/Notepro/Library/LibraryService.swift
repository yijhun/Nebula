import Foundation

// The notes side of the paper library (PAPER-LIBRARY.md §4.7): citation
// search, `.bib` export, citation labels and literature-note metadata, read
// from `~/Nebula Library` instead of Zotero. Same calls and completion
// rules as `ZoteroService` (completions on the main thread), so the editor,
// the MCP tools and the sheets switch over without other changes.
//
// While Zotero is still installed, a key the library doesn't have falls
// back to Zotero (when the Zotero integration is on in Settings), so a
// citation added there since the import still resolves.

/// Every paper's meta, read once and again when the library changes: on a
/// change notice from another Nebula window, when the library folder's
/// modification date moves, or after 10 seconds. Thread-safe.
final class LibraryCatalog {
    static let shared = LibraryCatalog()

    struct Snapshot {
        var papers: [(folder: String, meta: PaperMeta)] = []
        var byKey: [String: Int] = [:]      // citekey or alias → index in papers
        func paper(_ key: String) -> (folder: String, meta: PaperMeta)? { byKey[key].map { papers[$0] } }
    }

    private let lock = NSLock()
    private var snapshot: Snapshot?
    private var loadedAt = Date.distantPast
    private var rootStamp: Date?
    private var observer: NSObjectProtocol?

    var store: PaperLibraryStore { PaperLibraryStore(root: PaperLibraryStore.defaultRoot) }

    private init() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: LibraryAdd.changedNotification, object: nil, queue: nil) { [weak self] _ in self?.invalidate() }
    }

    func invalidate() { lock.lock(); snapshot = nil; lock.unlock() }

    func current() -> Snapshot {
        let store = self.store
        let stamp = (try? FileManager.default.attributesOfItem(atPath: store.root.path))?[.modificationDate] as? Date
        lock.lock()
        if let s = snapshot, stamp == rootStamp, Date().timeIntervalSince(loadedAt) < 10 { lock.unlock(); return s }
        lock.unlock()
        var s = Snapshot()
        s.papers = store.allPapers()
        for (i, p) in s.papers.enumerated() {
            s.byKey[p.meta.citekey] = i
            for a in p.meta.aliases where s.byKey[a] == nil { s.byKey[a] = i }
        }
        lock.lock(); snapshot = s; loadedAt = Date(); rootStamp = stamp; lock.unlock()
        return s
    }

    /// The figure regions stored with a paper (figures.json).
    func figures(_ key: String) -> [LibraryFigure] {
        guard let p = current().paper(key) else { return [] }
        return store.read([LibraryFigure].self, from: store.folder(p.folder).appendingPathComponent("figures.json")) ?? []
    }

    /// The PDF of a paper, by citekey or alias.
    func pdf(_ key: String) -> URL? {
        guard let p = current().paper(key), let name = p.meta.pdf else { return nil }
        let url = store.folder(p.folder).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

enum LibraryService {
    /// Whether keys the library lacks are looked up in Zotero.
    static var zoteroFallback: Bool { ZoteroService.enabled }

    private static func onMain<T>(_ value: T, _ done: @escaping (T) -> Void) {
        if Thread.isMainThread { done(value) } else { DispatchQueue.main.async { done(value) } }
    }

    private static func background(_ work: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    static func item(_ key: String, _ m: PaperMeta) -> ZoteroItem {
        ZoteroItem(citekey: key, title: LibraryEntry.plain(m.title), authors: authors(m.bibliographic.creators),
                   year: m.year)
    }

    /// "Family, Family, Family et al." — as ZoteroService gives it.
    static func authors(_ cs: [PersonName]) -> String {
        let people = cs.filter { $0.role == "author" }.isEmpty ? cs : cs.filter { $0.role == "author" }
        let s = people.prefix(3).map { $0.family.isEmpty ? $0.given : $0.family }.joined(separator: ", ")
        return people.count > 3 ? s + " et al." : s
    }

    // MARK: Search

    /// Library papers matching every word (citekey, title, authors, year,
    /// journal, tags, identifiers; abstracts when nothing else matches),
    /// best first. Falls back to Zotero only when the library has nothing.
    static func search(_ query: String, completion: @escaping ([ZoteroItem]) -> Void) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return onMain([], completion) }
        background {
            let hits = searchNow(q)
            if hits.isEmpty, zoteroFallback { ZoteroService.search(q, completion: completion); return }
            onMain(hits, completion)
        }
    }

    static func searchNow(_ q: String, snapshot: LibraryCatalog.Snapshot = LibraryCatalog.shared.current()) -> [ZoteroItem] {
        let words = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let entries = snapshot.papers.map { LibraryEntry(folder: $0.folder, meta: $0.meta) }
        var found = entries.filter { e in words.allSatisfy { e.haystack.contains($0) } }
        if found.isEmpty {
            found = entries.filter { e in
                let hay = e.haystack + " " + (e.meta.bibliographic.fields["abstractNote"] ?? "").lowercased()
                return words.allSatisfy { hay.contains($0) }
            }
        }
        let lq = q.lowercased()
        func score(_ e: LibraryEntry) -> Int {
            var s = 0
            if e.meta.citekey.lowercased() == lq || e.meta.aliases.contains(where: { $0.lowercased() == lq }) { s += 100 }
            if e.meta.citekey.lowercased().hasPrefix(lq) { s += 20 }
            if e.title.lowercased().contains(lq) { s += 10 }
            if e.creators.lowercased().hasPrefix(words.first ?? "") { s += 5 }
            return s
        }
        return found.sorted { a, b in
            let sa = score(a), sb = score(b)
            return sa != sb ? sa > sb : a.year > b.year
        }.map { item($0.meta.citekey, $0.meta) }
    }

    // MARK: .bib

    /// The cited entries, generated from meta.json. A key cited by an alias
    /// gets its entry under that alias. Keys the library lacks come from
    /// Zotero when it is on. BibTeX gets journal abbreviations (ApJ, A&A).
    static func exportBib(_ citekeys: [String], format: ZoteroService.BibFormat = .biblatex,
                          completion: @escaping (String) -> Void) {
        let keys = Array(Set(citekeys)).filter { !$0.isEmpty }.sorted()
        guard !keys.isEmpty else { return onMain("", completion) }
        background {
            let (bib, missing) = bibNow(keys, format: format)
            guard !missing.isEmpty, zoteroFallback else { return onMain(bib, completion) }
            ZoteroService.exportBib(missing, format: format) { z in
                completion([bib, z].filter { !$0.isEmpty }.joined(separator: "\n"))
            }
        }
    }

    static func bibNow(_ keys: [String], format: ZoteroService.BibFormat,
                       snapshot: LibraryCatalog.Snapshot = LibraryCatalog.shared.current()) -> (String, [String]) {
        var entries: [String] = []
        var missing: [String] = []
        let dialect: LibraryBib.Dialect = format == .bibtex ? .bibtex : .biblatex
        for k in keys {
            guard let p = snapshot.paper(k) else { missing.append(k); continue }
            entries.append(LibraryBib.entry(p.meta, key: k, dialect: dialect))
        }
        var bib = entries.joined(separator: "\n")
        if format == .bibtex { bib = ZoteroService.abbreviateJournals(bib) }
        return (bib, missing)
    }

    // MARK: Labels and records

    /// citekey → "Family et al. (year)", as ZoteroService.meta gives it.
    static func meta(_ citekeys: [String], completion: @escaping ([String: String]) -> Void) {
        let keys = Array(Set(citekeys)).filter { !$0.isEmpty }
        guard !keys.isEmpty else { return onMain([:], completion) }
        background {
            let snap = LibraryCatalog.shared.current()
            var map: [String: String] = [:]
            var missing: [String] = []
            for k in keys {
                guard let p = snap.paper(k) else { missing.append(k); continue }
                map[k] = label(p.meta)
            }
            guard !missing.isEmpty, zoteroFallback else { return onMain(map, completion) }
            ZoteroService.meta(missing) { z in completion(map.merging(z) { a, _ in a }) }
        }
    }

    static func label(_ m: PaperMeta) -> String {
        let authors = m.bibliographic.creators.filter { $0.role == "author" }
        let people = authors.isEmpty ? m.bibliographic.creators : authors
        let first = people.first.map { $0.family.isEmpty ? $0.given : $0.family } ?? "?"
        let name = people.count >= 2 ? "\(first) et al." : first
        return m.year.isEmpty ? name : "\(name) (\(m.year))"
    }

    /// Full records for the literature note (title, authors, journal, …).
    static func fullMeta(_ citekeys: [String], completion: @escaping ([String: ZoteroMeta]) -> Void) {
        let keys = Array(Set(citekeys)).filter { !$0.isEmpty }
        guard !keys.isEmpty else { return onMain([:], completion) }
        background {
            let snap = LibraryCatalog.shared.current()
            var map: [String: ZoteroMeta] = [:]
            var missing: [String] = []
            for k in keys {
                guard let p = snap.paper(k) else { missing.append(k); continue }
                map[k] = record(k, p.meta)
            }
            guard !missing.isEmpty, zoteroFallback else { return onMain(map, completion) }
            ZoteroService.fullMeta(missing) { z in completion(map.merging(z) { a, _ in a }) }
        }
    }

    static func record(_ key: String, _ m: PaperMeta) -> ZoteroMeta {
        let f = m.bibliographic.fields
        var r = ZoteroMeta(citekey: key)
        r.title = LibraryEntry.plain(m.title)
        r.authors = authors(m.bibliographic.creators)
        r.year = m.year
        r.journal = LibraryEntry.journal(f["publicationTitle"] ?? f["proceedingsTitle"] ?? f["bookTitle"] ?? "")
        r.volume = f["volume"] ?? ""
        r.pages = f["pages"] ?? ""
        r.doi = f["DOI"] ?? m.ids.doi ?? ""
        r.url = f["url"] ?? ""
        r.abstract = f["abstractNote"] ?? ""
        return r
    }

    // MARK: Attachments

    /// The paper's PDF. `itemKey` is empty: figures come from the paper's
    /// figures.json (`LibraryCatalog.figures`), not Zotero's plugin cache.
    static func attachments(_ citekey: String, completion: @escaping ([ZoteroService.Attachment]) -> Void) {
        let key = citekey.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return onMain([], completion) }
        background {
            let snap = LibraryCatalog.shared.current()
            guard let p = snap.paper(key) else {
                if zoteroFallback { ZoteroService.attachments(key, completion: completion) } else { onMain([], completion) }
                return
            }
            var out: [ZoteroService.Attachment] = []
            if let url = LibraryCatalog.shared.pdf(key) {
                out.append(ZoteroService.Attachment(path: url.path, itemKey: ""))
            }
            onMain(out, completion)
        }
    }

    /// The library citekey of the paper with this DOI / arXiv id / title.
    static func resolveCitekey(doi: String = "", arxiv: String = "", title: String = "",
                               completion: @escaping (String?) -> Void) {
        let doi = doi.trimmingCharacters(in: .whitespaces).lowercased()
        let arxiv = arxiv.trimmingCharacters(in: .whitespaces).lowercased()
        let title = title.trimmingCharacters(in: .whitespaces)
        background {
            let snap = LibraryCatalog.shared.current()
            var hit: String?
            if !doi.isEmpty { hit = snap.papers.first { $0.meta.ids.doi?.lowercased() == doi || ($0.meta.bibliographic.fields["DOI"] ?? "").lowercased() == doi }?.meta.citekey }
            if hit == nil, !arxiv.isEmpty { hit = snap.papers.first { $0.meta.ids.arxiv?.lowercased() == arxiv }?.meta.citekey }
            if hit == nil, !title.isEmpty {
                let want = title.lowercased()
                hit = snap.papers.first { LibraryEntry.plain($0.meta.title).lowercased() == want }?.meta.citekey
            }
            if hit == nil, zoteroFallback {
                ZoteroService.resolveCitekey(doi: doi, arxiv: arxiv, title: title, completion: completion); return
            }
            onMain(hit, completion)
        }
    }
}
