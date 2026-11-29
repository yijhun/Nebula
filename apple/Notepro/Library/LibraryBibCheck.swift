import Foundation

// `Nebula --library-bib-check --baseline <dir> [--library <dir>]`
//
// Compares the entries LibraryBib generates with a Better BibTeX export of
// the same keys (`<dir>/biblatex.bib` and `<dir>/bibtex.bib`), field by field
// after removing braces and extra spaces. Writes `.import/bib-check.md` and
// prints a summary. The cut-over check of PAPER-LIBRARY.md §5.4.

enum LibraryBibCheck {
    /// Fields a bibliography style prints; a difference here shows in a paper.
    static let printed: Set<String> = ["type", "author", "editor", "title", "date", "year", "month", "journal",
                                       "journaltitle", "volume", "number", "pages", "eid", "doi", "eprint",
                                       "booktitle", "publisher", "edition", "series", "address", "location",
                                       "howpublished", "url", "eventtitle", "archiveprefix", "eprinttype"]
    static let ignored: Set<String> = ["file"]

    struct Entry { var type: String; var key: String; var fields: [String: String] }

    /// A small .bib reader: `@type{key, name = {value} | "value" | bare, …}`.
    static func parse(_ text: String) -> [Entry] {
        var out: [Entry] = []
        let chars = Array(text)
        var i = 0
        func skipSpace() { while i < chars.count, chars[i].isWhitespace { i += 1 } }
        while i < chars.count {
            guard chars[i] == "@" else { i += 1; continue }
            i += 1
            var type = ""
            while i < chars.count, chars[i] != "{" { type.append(chars[i]); i += 1 }
            i += 1
            var key = ""
            while i < chars.count, chars[i] != "," { key.append(chars[i]); i += 1 }
            i += 1
            var fields: [String: String] = [:]
            while i < chars.count {
                skipSpace()
                if i < chars.count, chars[i] == "}" { i += 1; break }
                var name = ""
                while i < chars.count, chars[i] != "=", chars[i] != "}" { name.append(chars[i]); i += 1 }
                if i < chars.count, chars[i] == "}" { i += 1; break }
                i += 1
                skipSpace()
                var value = ""
                if i < chars.count, chars[i] == "{" {
                    var depth = 0
                    repeat {
                        if chars[i] == "\\", i + 1 < chars.count { value.append(chars[i]); value.append(chars[i + 1]); i += 2; continue }
                        if chars[i] == "{" { depth += 1 } else if chars[i] == "}" { depth -= 1 }
                        value.append(chars[i]); i += 1
                    } while i < chars.count && depth > 0
                    value = String(value.dropFirst().dropLast())
                } else if i < chars.count, chars[i] == "\"" {
                    i += 1
                    while i < chars.count, chars[i] != "\"" { value.append(chars[i]); i += 1 }
                    i += 1
                } else {
                    while i < chars.count, chars[i] != ",", chars[i] != "}", !chars[i].isNewline { value.append(chars[i]); i += 1 }
                }
                fields[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = value
                skipSpace()
                if i < chars.count, chars[i] == "," { i += 1 }
            }
            out.append(Entry(type: type.trimmingCharacters(in: .whitespaces).lowercased(),
                             key: key.trimmingCharacters(in: .whitespacesAndNewlines), fields: fields))
        }
        return out
    }

    static func normalize(_ s: String) -> String {
        s.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    struct FieldStat { var same = 0; var differ: [String] = []; var missing: [String] = []; var extra: [String] = [] }

    struct Report {
        var dialect: String
        var compared = 0
        var notInLibrary: [String] = []
        var identical = 0
        var printedClean = 0
        var stats: [String: FieldStat] = [:]
    }

    static func compare(baseline: [Entry], store: PaperLibraryStore, dialect: LibraryBib.Dialect, name: String) -> Report {
        var byKey: [String: PaperMeta] = [:]
        for p in store.allPapers() {
            byKey[p.meta.citekey] = p.meta
            for a in p.meta.aliases where byKey[a] == nil { byKey[a] = p.meta }
        }
        var r = Report(dialect: name)
        for b in baseline {
            guard let meta = byKey[b.key] else { r.notInLibrary.append(b.key); continue }
            guard let ours = parse(LibraryBib.entry(meta, key: b.key, dialect: dialect)).first else { continue }
            r.compared += 1
            var theirs = b.fields.filter { !ignored.contains($0.key) }
            var mine = ours.fields.filter { !ignored.contains($0.key) }
            theirs["type"] = b.type
            mine["type"] = ours.type
            var allSame = true, printedSame = true
            for name in Set(theirs.keys).union(mine.keys) {
                var st = r.stats[name, default: FieldStat()]
                let t = theirs[name].map(normalize), m = mine[name].map(normalize)
                let example = "`\(b.key)`: Zotero `\(t ?? "—")` · library `\(m ?? "—")`"
                switch (t, m) {
                case let (t?, m?) where t == m: st.same += 1
                case (_?, _?): st.differ.append(example)
                case (_?, nil): st.missing.append(example)
                case (nil, _?): st.extra.append(example)
                default: break
                }
                if t != m { allSame = false; if printed.contains(name) { printedSame = false } }
                r.stats[name] = st
            }
            if allSame { r.identical += 1 }
            if printedSame { r.printedClean += 1 }
        }
        return r
    }

    static func markdown(_ reports: [Report]) -> String {
        var md = "# .bib check: library vs Better BibTeX\n\n"
        md += "Values are compared after removing braces and extra spaces. `file` is ignored. "
        md += "**Printed** fields are the ones a bibliography style shows.\n\n"
        for r in reports {
            md += "## \(r.dialect)\n\n"
            md += "- Entries compared: \(r.compared)\n"
            md += "- Every field the same: \(r.identical)\n"
            md += "- Every printed field the same: \(r.printedClean)\n"
            if !r.notInLibrary.isEmpty { md += "- Not in the library: \(r.notInLibrary.joined(separator: ", "))\n" }
            md += "\n| Field | Printed | Same | Different | Only Zotero | Only library |\n|---|---|---|---|---|---|\n"
            let rows = r.stats.sorted { a, b in
                let pa = printed.contains(a.key), pb = printed.contains(b.key)
                if pa != pb { return pa }
                return a.key < b.key
            }
            for (name, s) in rows {
                md += "| \(name) | \(printed.contains(name) ? "yes" : "") | \(s.same) | \(s.differ.count) | \(s.missing.count) | \(s.extra.count) |\n"
            }
            md += "\n"
            for (name, s) in rows where !(s.differ.isEmpty && s.missing.isEmpty && s.extra.isEmpty) {
                md += "### \(name)\n\n"
                for e in s.differ + s.missing + s.extra { md += "- \(e)\n" }
                md += "\n"
            }
        }
        return md
    }

    /// `Nebula --library-bib [--bibtex] [--library <dir>] [key …]`: prints
    /// the .bib the notes would get for these keys (every key and alias when
    /// none are given), exactly as the export path builds it.
    static func exportCLI() -> Never {
        let args = CommandLine.arguments
        var keys: [String] = []
        var libraryPath: String?
        var i = (args.firstIndex(of: "--library-bib") ?? 0) + 1
        while i < args.count {
            if args[i] == "--library", i + 1 < args.count { libraryPath = args[i + 1]; i += 2; continue }
            if !args[i].hasPrefix("--") { keys.append(args[i]) }
            i += 1
        }
        let store = PaperLibraryStore(root: libraryPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                                      ?? PaperLibraryStore.defaultRoot)
        var snap = LibraryCatalog.Snapshot()
        snap.papers = store.allPapers()
        for (n, p) in snap.papers.enumerated() {
            snap.byKey[p.meta.citekey] = n
            for a in p.meta.aliases where snap.byKey[a] == nil { snap.byKey[a] = n }
        }
        if keys.isEmpty { keys = snap.byKey.keys.sorted() }
        let (bib, missing) = LibraryService.bibNow(keys, format: args.contains("--bibtex") ? .bibtex : .biblatex, snapshot: snap)
        print(bib)
        if !missing.isEmpty { FileHandle.standardError.write("Not in the library: \(missing.joined(separator: ", "))\n".data(using: .utf8)!) }
        exit(missing.isEmpty ? 0 : 3)
    }

    static func runCLI() -> Never {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return (args[i + 1] as NSString).expandingTildeInPath
        }
        guard let base = value("--baseline") else {
            print("usage: Nebula --library-bib-check --baseline <dir with biblatex.bib, bibtex.bib> [--library <dir>]")
            exit(2)
        }
        let store = PaperLibraryStore(root: value("--library").map { URL(fileURLWithPath: $0, isDirectory: true) }
                                      ?? PaperLibraryStore.defaultRoot)
        var reports: [Report] = []
        for (file, dialect, name) in [("biblatex.bib", LibraryBib.Dialect.biblatex, "biblatex"),
                                      ("bibtex.bib", LibraryBib.Dialect.bibtex, "BibTeX (.bst styles)")] {
            guard let text = try? String(contentsOfFile: base + "/" + file, encoding: .utf8) else { continue }
            let r = compare(baseline: parse(text), store: store, dialect: dialect, name: name)
            reports.append(r)
            print("\(name): \(r.compared) compared, \(r.identical) identical, \(r.printedClean) with every printed field the same, \(r.notInLibrary.count) not in library")
        }
        // How often the citekey rule for new papers gives the key Better
        // BibTeX gave (Zotero-style keys only; a trailing a/b/c is ignored).
        var same = 0, total = 0
        var misses: [String] = []
        for p in store.allPapers() {
            let k = p.meta.citekey
            guard k.range(of: #"^[a-z][a-z]*[A-Z0-9][A-Za-z0-9]*\d{4}[a-z]?$"#, options: .regularExpression) != nil else { continue }
            total += 1
            let want = k.replacingOccurrences(of: #"(\d{4})[a-z]$"#, with: "$1", options: .regularExpression)
            let got = LibraryAdd.citekey(p.meta, taken: [])
            if got == want { same += 1 } else if misses.count < 25 { misses.append("\(want) ≠ \(got)") }
        }
        print("citekey rule: \(same) of \(total) Zotero keys reproduced")
        var md = markdown(reports)
        md += "## Citekeys for new papers\n\n\(same) of \(total) Better BibTeX keys reproduced.\n\n"
        for m in misses { md += "- `\(m)`\n" }
        let out = store.importDir.appendingPathComponent("bib-check.md")
        try? FileManager.default.createDirectory(at: store.importDir, withIntermediateDirectories: true)
        try? md.write(to: out, atomically: true, encoding: .utf8)
        print("Wrote \(out.path)")
        exit(0)
    }
}
