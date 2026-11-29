import Foundation

// `.bib` entries generated from `meta.json` (PAPER-LIBRARY.md §4.7), in the
// two dialects Nebula exports: biblatex (`date`, `journaltitle`) and classic
// BibTeX for .bst styles (`year`, `month`, `journal`, LaTeX-escaped names).
//
// The mapping follows what Better BibTeX produced from the same Zotero
// fields, so a vault build gives the same entries after the switch.
// `--library-bib-check` measures that against a saved Better BibTeX export.

enum LibraryBib {
    enum Dialect { case biblatex, bibtex }

    /// One entry for `meta`, written under `key` (the citekey or one of its
    /// aliases: a note citing an alias must find an entry with that key).
    static func entry(_ meta: PaperMeta, key: String? = nil, dialect: Dialect) -> String {
        let b = meta.bibliographic
        var f = b.fields
        let extra = parseExtra(f["extra"] ?? "")
        let english = isEnglish(f["language"])
        let latex = dialect == .bibtex
        func text(_ s: String) -> String { escape(s, latex: latex) }
        func titled(_ s: String) -> String { titleField(s, english: english, latex: latex) }

        // arXiv identity: the Extra line, else the ids the library knows.
        var eprint = extra.eprint
        var eprintClass = extra.eprintClass
        if eprint == nil, b.itemType == "preprint", let a = meta.ids.arxiv, !a.isEmpty { eprint = a }
        if eprint == nil, let a = f["archiveID"], a.lowercased().hasPrefix("arxiv:") {
            eprint = String(a.dropFirst(6))
        }
        if eprint != nil, eprintClass == nil, b.itemType == "preprint" { eprintClass = nil }
        let journal = LibraryEntry.journal(f["publicationTitle"] ?? "")  // `\apj` → ApJ

        var type: String
        switch (b.itemType, dialect) {
        case ("journalArticle", .biblatex): type = journal.isEmpty && eprint != nil ? "unpublished" : "article"
        case ("journalArticle", .bibtex): type = "article"
        case ("preprint", .biblatex), ("webpage", .biblatex), ("blogPost", .biblatex): type = "online"
        case ("preprint", .bibtex), ("webpage", .bibtex), ("blogPost", .bibtex): type = "misc"
        case ("book", _): type = "book"
        case ("bookSection", _): type = "incollection"
        case ("conferencePaper", _): type = "inproceedings"
        case ("thesis", .biblatex): type = "thesis"
        case ("thesis", .bibtex): type = (f["thesisType"] ?? "").lowercased().contains("master") ? "mastersthesis" : "phdthesis"
        case ("report", .biblatex): type = "report"
        case ("report", .bibtex): type = "techreport"
        default: type = "misc"
        }

        var out: [(String, String)] = []
        func add(_ name: String, _ value: String?, raw: Bool = false) {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
            out.append((name, raw ? v : "{\(v)}"))
        }

        add("title", f["title"].map(titled))
                if latex, b.itemType == "conferencePaper" {
            add("booktitle", (f["proceedingsTitle"] ?? f["conferenceName"]).map(titled))
        }
        if b.itemType == "bookSection" { add("booktitle", f["bookTitle"].map(titled)) }
        add("shorttitle", f["shortTitle"].map(titled))
        add("author", names(b.creators.filter { $0.role == "author" }, latex: latex))
        add("editor", names(b.creators.filter { $0.role == "editor" }, latex: latex))

        let date = sortableDate(f["date"] ?? "")
        if latex {
            if let y = date.year { add("year", y, raw: true) }
            if let m = date.month { add("month", monthMacro(m), raw: true) }
        } else {
            add("date", date.iso)
        }
        if latex {
            add("journal", journal.isEmpty ? nil : text(journal))
        } else {
            add("journaltitle", journal.isEmpty ? nil : text(journal))
            add("shortjournal", f["journalAbbreviation"].map(text))
        }
        add("volume", f["volume"].map(text))
        if latex {
            add("number", (extra.number ?? f["issue"] ?? (b.itemType == "preprint" ? f["archiveID"] : nil)).map(text))
        } else {
            add("number", f["issue"].map(text))
        }
        if let e = eprint {
            add("eprint", text(e))
            if !latex {
                add("eprinttype", "arXiv")
                add("eprintclass", eprintClass.map(text))
            }
        }
        if b.itemType == "preprint", latex { add("primaryclass", eprintClass.map(text)) }
        add("pages", f["pages"].map { text(pagesRange($0)).replacingOccurrences(of: "–", with: "--") })
        if !latex, b.itemType == "book" { add("pagetotal", f["numPages"].map(text)) }
        add("series", f["series"].map(titled))
        add("edition", f["edition"].map(text))
        if b.itemType == "preprint", latex { add("publisher", f["repository"].map(text)) }
        add("publisher", f["publisher"].map(text))
        add(latex ? "address" : "location", f["place"].map(text))
        if !latex, b.itemType == "conferencePaper" {
            add("eventtitle", f["conferenceName"].map(titled))
            add("booktitle", f["proceedingsTitle"].map(titled))
        }
        add("isbn", f["ISBN"].map(text))
        add("issn", f["ISSN"].map(text))
        add("doi", f["DOI"])  // verbatim, as Better BibTeX writes it
        if latex {
            if b.itemType == "webpage" { add("howpublished", f["url"].map(text)) }
        } else {
            add("url", f["url"])
        }
        add("urldate", sortableDate(f["accessDate"] ?? "").iso)
        add("abstract", f["abstractNote"].map(text))
        add("adsnote", extra.adsnote.map(text))
        if latex, eprint != nil { add("archiveprefix", "arXiv") }
        if !latex { add("eid", extra.number.map(text)) }
        add("langid", f["language"].flatMap(langid))
        if !latex, b.itemType == "preprint" { add("pubstate", "prepublished") }
        let kw = Array(Set(meta.tags + meta.keywords)).sorted { $0.lowercased() < $1.lowercased() }
        add("keywords", kw.isEmpty ? nil : text(kw.joined(separator: ",")))
        _ = f.removeValue(forKey: "extra")

        let body = out.map { "  \($0.0) = \($0.1)" }.joined(separator: ",\n")
        return "@\(type){\(key ?? meta.citekey),\n\(body)\n}\n"
    }

    // MARK: Extra

    struct Extra { var eprint: String?; var eprintClass: String?; var adsnote: String?; var number: String? }

    /// The Extra lines Better BibTeX reads: `arXiv: 1234.5678 [astro-ph]`,
    /// `tex.adsnote: …`, `Number: A100`, `_eprint: …`.
    static func parseExtra(_ s: String) -> Extra {
        var e = Extra()
        for raw in s.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("arxiv:") {
                let rest = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
                e.eprint = parts.first
                if parts.count > 1 {
                    e.eprintClass = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
                }
            } else if lower.hasPrefix("tex.adsnote:") {
                e.adsnote = line.dropFirst(12).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("number:") {
                e.number = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
            }
        }
        return e
    }

    // MARK: Dates

    struct DateParts { var year: String?; var month: Int?; var iso: String? }

    /// Zotero's stored date is "YYYY-MM-DD as-entered", with 00 for unknown
    /// parts. Returns the known parts, and "YYYY", "YYYY-MM" or "YYYY-MM-DD".
    static func sortableDate(_ s: String) -> DateParts {
        let head = s.split(separator: " ").first.map(String.init) ?? ""
        let p = head.split(separator: "-").map(String.init)
        guard p.count >= 1, p[0].count == 4, Int(p[0]) != nil, p[0] != "0000" else { return DateParts() }
        var d = DateParts(year: p[0], iso: p[0])
        if p.count >= 2, let m = Int(p[1]), m > 0 {
            d.month = m
            d.iso = "\(p[0])-\(p[1])"
            if p.count >= 3, let day = Int(p[2]), day > 0 { d.iso = "\(p[0])-\(p[1])-\(p[2])" }
        }
        return d
    }

    static func monthMacro(_ m: Int) -> String {
        let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        return (1...12).contains(m) ? names[m - 1] : String(m)
    }

    static func pagesRange(_ s: String) -> String {
        // Only number–number: "L139-L144" stays as Better BibTeX left it.
        s.replacingOccurrences(of: #"(?<=\d)\s*[-–—]+\s*(?=\d)"#, with: "--", options: .regularExpression)
    }

    // MARK: Language

    static func isEnglish(_ lang: String?) -> Bool {
        guard let l = lang?.lowercased(), !l.isEmpty else { return true }
        return l.hasPrefix("en")
    }

    static func langid(_ lang: String) -> String? {
        let l = lang.lowercased()
        let map = ["en": "english", "en-us": "american", "en-gb": "british", "de": "german", "fr": "french",
                   "es": "spanish", "it": "italian", "ja": "japanese", "zh": "chinese",
                   "zh-tw": "chinese-traditional", "zh-hant": "chinese-traditional", "zh-cn": "chinese",
                   "english": "english"]
        return map[l] ?? (l.isEmpty ? nil : nil)
    }

    // MARK: Names

    static let particles: Set<String> = ["de", "da", "das", "do", "dos", "del", "della", "der", "den", "di", "du",
                                          "la", "le", "van", "von", "ter", "ten", "o", "y", "zu", "af", "av"]
    static let suffixes: Set<String> = ["jr", "jr.", "sr", "sr.", "ii", "iii", "iv", "v"]

    /// "Family, Given" for .bib. Zotero keeps particles at the end of the
    /// given name ("A. B. van" + "Doorn") and suffixes after a comma
    /// ("Carl D., II"); BibTeX wants "van Doorn, A. B." and "Roe, II, Carl D.".
    static func names(_ people: [PersonName], latex: Bool) -> String? {
        guard !people.isEmpty else { return nil }
        return people.map { p -> String in
            var given = p.given.trimmingCharacters(in: .whitespaces)
            var family = p.family.trimmingCharacters(in: .whitespaces)
            var suffix = ""
            if let comma = given.range(of: ", ", options: .backwards) {
                let tail = String(given[comma.upperBound...])
                if suffixes.contains(tail.lowercased()) { suffix = tail; given = String(given[..<comma.lowerBound]) }
            }
            var words = given.split(separator: " ").map(String.init)
            var prefix: [String] = []
            while let last = words.last, words.count > 1, particles.contains(last), last == last.lowercased() {
                prefix.insert(last, at: 0); words.removeLast()
            }
            given = words.joined(separator: " ")
            family = family.replacingOccurrences(of: "\u{2010}", with: "-")
            given = given.replacingOccurrences(of: "\u{2010}", with: "-")
            // "Ch.", "Ph.": a two-letter initial the style must not cut to "C.".
            let longInitial = words.first.map { $0.range(of: #"^[A-Z][a-z]+\.$"#, options: .regularExpression) != nil } ?? false
            // Nebula's biblatex runs with backend=bibtex, which can't read
            // biblatex's "family=…, given=…" form (Better BibTeX wrote it,
            // and those names printed as "family=Doorn"), so both dialects use
            // the classic form.
            if !prefix.isEmpty { family = (prefix + [family]).joined(separator: " ") }
            let fam = escape(family, latex: latex)
            if given.isEmpty { return "{\(fam)}" }
            var giv = escape(given, latex: latex)
            if longInitial { giv = "\\relax " + giv }   // keeps "Ch." whole when initials are cut
            return suffix.isEmpty ? "\(fam), \(giv)" : "\(fam), \(escape(suffix, latex: latex)), \(giv)"
        }.joined(separator: " and ")
    }

    // MARK: Titles

    /// Better BibTeX's title handling for English items: words capitalised
    /// in Zotero's (sentence-case) title, other than the first, are proper
    /// nouns and get `{{…}}`; the rest is put in title case. Casing runs on
    /// the plain text; escaping comes after, word by word.
    static func titleField(_ s: String, english: Bool, latex: Bool) -> String {
        let pieces = markup(s, latex: latex)
        guard english else {
            return pieces.map { $0.isCommand ? $0.text : escape($0.text, latex: latex) }.joined()
        }
        return titleCase(pieces, latex: latex)
    }

    struct Piece { var text: String; var isCommand: Bool }

    /// Splits off the HTML-ish markup Zotero allows in titles, as LaTeX
    /// commands. Text pieces are returned unescaped.
    static func markup(_ s: String, latex: Bool = true) -> [Piece] {
        var pieces: [Piece] = []
        var rest = Substring(s)
        let emph = latex ? "\\emph{" : "\\mkbibemph{"
        let tags: [(String, String)] = [("<i>", emph), ("</i>", "}"), ("<em>", emph), ("</em>", "}"),
                                        ("<b>", "\\textbf{"), ("</b>", "}"), ("<sub>", "\\textsubscript{"), ("</sub>", "}"),
                                        ("<sup>", "\\textsuperscript{"), ("</sup>", "}"),
                                        ("<span style=\"font-variant:small-caps;\">", "\\textsc{"), ("</span>", "}")]
        var buf = ""
        outer: while !rest.isEmpty {
            if rest.first == "<" {
                for (tag, cmd) in tags where rest.lowercased().hasPrefix(tag) {
                    if !buf.isEmpty { pieces.append(Piece(text: buf, isCommand: false)); buf = "" }
                    pieces.append(Piece(text: cmd, isCommand: true))
                    rest = rest.dropFirst(tag.count)
                    continue outer
                }
            }
            buf.append(rest.removeFirst())
        }
        if !buf.isEmpty { pieces.append(Piece(text: buf, isCommand: false)) }
        return pieces
    }

    static let smallWords: Set<String> = [
        "a", "an", "the", "and", "but", "or", "nor", "for", "so", "yet", "as", "at", "by", "from", "in", "into",
        "of", "off", "on", "onto", "out", "over", "per", "to", "up", "upon", "via", "with", "within", "without",
        "than", "till", "until", "unto", "versus", "vs", "v", "about", "above", "across", "after", "against",
        "along", "amid", "among", "around", "before", "behind", "below", "beneath", "beside", "besides", "between",
        "beyond", "despite", "down", "during", "except", "inside", "like", "near", "since", "through", "throughout",
        "toward", "towards", "under", "underneath", "outside", "de", "von", "van", "der", "la", "le", "du",
    ]

    static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "’" }

    static func titleCase(_ pieces: [Piece], latex: Bool) -> String {
        var out = ""
        var firstWord = true
        var afterColon = false
        var group: [String] = []        // escaped protected words and the spaces between them

        func flush() {
            guard !group.isEmpty else { return }
            var trailing = ""
            while let last = group.last, last.allSatisfy({ $0 == " " }) { trailing = last + trailing; group.removeLast() }
            out += "{{" + group.joined() + "}}" + trailing
            group = []
        }

        for piece in pieces {
            if piece.isCommand { flush(); out += piece.text; continue }
            let t = piece.text
            var i = t.startIndex
            while i < t.endIndex {
                if isWordChar(t[i]) {
                    var j = i
                    while j < t.endIndex, isWordChar(t[j]) { j = t.index(after: j) }
                    let word = String(t[i..<j])
                    // Capitalised words after the first are proper nouns; the
                    // first word only when it has inner capitals ("NGC", "ALMA").
                    let inner = word.dropFirst().contains(where: { $0.isUppercase })
                    if word.contains(where: { $0.isUppercase }) && (!firstWord || inner) {
                        group.append(escape(word, latex: latex))
                    } else {
                        flush()
                        let lower = word.lowercased()
                        var cased = word
                        // Latin letters only (α stays α), and not one-letter
                        // words like the unit in "1 g cm-2".
                        if (firstWord || afterColon || !smallWords.contains(lower)) && (word.count > 1 || firstWord) {
                            if let f = word.first, f.isLowercase, f.unicodeScalars.first!.value < 0x250 {
                                cased = f.uppercased() + word.dropFirst()
                            }
                        }
                        out += escape(cased, latex: latex)
                    }
                    firstWord = false
                    afterColon = false
                    i = j
                } else {
                    var j = i
                    while j < t.endIndex, !isWordChar(t[j]) { j = t.index(after: j) }
                    let sep = String(t[i..<j])
                    if !group.isEmpty && sep.allSatisfy({ $0 == " " }) && j < t.endIndex {
                        group.append(sep)
                    } else {
                        flush()
                        out += escape(sep, latex: latex)
                    }
                    if sep.contains(":") || sep.contains("?") || sep.contains("!") { afterColon = true }
                    i = j
                }
            }
        }
        flush()
        return out
    }

    // MARK: Escaping

    static let latexAccents: [Character: String] = [
        "á": "{\\'a}", "à": "{\\`a}", "ä": "{\\\"a}", "â": "{\\^a}", "ã": "{\\~a}", "å": "{\\aa}", "ā": "{\\=a}",
        "é": "{\\'e}", "è": "{\\`e}", "ë": "{\\\"e}", "ê": "{\\^e}", "ě": "{\\v e}", "ē": "{\\=e}",
        "í": "{\\'i}", "ì": "{\\`i}", "ï": "{\\\"i}", "î": "{\\^i}",
        "ó": "{\\'o}", "ò": "{\\`o}", "ö": "{\\\"o}", "ô": "{\\^o}", "õ": "{\\~o}", "ø": "{\\o}", "ő": "{\\H o}",
        "ú": "{\\'u}", "ù": "{\\`u}", "ü": "{\\\"u}", "û": "{\\^u}", "ů": "{\\r u}", "ű": "{\\H u}",
        "ý": "{\\'y}", "ÿ": "{\\\"y}", "ñ": "{\\~n}", "ń": "{\\'n}", "ç": "{\\c c}", "ć": "{\\'c}", "č": "{\\v c}",
        "š": "{\\v s}", "ś": "{\\'s}", "ş": "{\\c s}", "ž": "{\\v z}", "ź": "{\\'z}", "ż": "{\\.z}", "ř": "{\\v r}",
        "ł": "{\\l}", "ß": "{\\ss}", "æ": "{\\ae}", "œ": "{\\oe}", "ğ": "{\\u g}", "ı": "{\\i}",
        "Á": "{\\'A}", "À": "{\\`A}", "Ä": "{\\\"A}", "Â": "{\\^A}", "Å": "{\\AA}", "É": "{\\'E}", "È": "{\\`E}",
        "Í": "{\\'I}", "Ó": "{\\'O}", "Ö": "{\\\"O}", "Ø": "{\\O}", "Ú": "{\\'U}", "Ü": "{\\\"U}", "Ñ": "{\\~N}",
        "Ç": "{\\c C}", "Č": "{\\v C}", "Š": "{\\v S}", "Ś": "{\\'S}", "Ž": "{\\v Z}", "Ř": "{\\v R}", "Ł": "{\\L}",
        "Æ": "{\\AE}", "–": "--", "—": "---", "‘": "`", "’": "'", "“": "``", "”": "''", "\u{00A0}": "~",
    ]

    /// Characters classic BibTeX needs as math: sub/superscripts, primes,
    /// Greek letters and common symbols. Runs are merged into one `$…$`.
    static let mathChars: [Character: String] = {
        var m: [Character: String] = [:]
        for (i, c) in "₀₁₂₃₄₅₆₇₈₉".enumerated() { m[c] = "_\(i)" }
        for (i, c) in "⁰¹²³⁴⁵⁶⁷⁸⁹".enumerated() { m[c] = "^\(i)" }
        let more: [Character: String] = [
            "₊": "_+", "₋": "_-", "⁺": "^+", "⁻": "^-", "′": "\\prime", "″": "\\prime\\prime", "−": "-",
            "±": "\\pm", "∼": "\\sim", "×": "\\times", "≈": "\\approx", "≤": "\\leq", "≥": "\\geq",
            "≲": "\\lesssim", "≳": "\\gtrsim", "°": "^\\circ", "⊙": "\\odot", "∝": "\\propto", "∞": "\\infty",
            "α": "\\alpha", "β": "\\beta", "γ": "\\gamma", "δ": "\\delta", "ε": "\\epsilon", "ζ": "\\zeta",
            "η": "\\eta", "θ": "\\theta", "κ": "\\kappa", "λ": "\\lambda", "μ": "\\mu", "µ": "\\mu", "ν": "\\nu",
            "ξ": "\\xi", "π": "\\pi", "ρ": "\\rho", "σ": "\\sigma", "τ": "\\tau", "φ": "\\phi", "χ": "\\chi",
            "ψ": "\\psi", "ω": "\\omega", "Γ": "\\Gamma", "Δ": "\\Delta", "Θ": "\\Theta", "Λ": "\\Lambda",
            "Σ": "\\Sigma", "Φ": "\\Phi", "Ψ": "\\Psi", "Ω": "\\Omega", "·": "\\cdot",
        ]
        m.merge(more) { a, _ in a }
        return m
    }()

    /// Escapes text for a .bib value. `latex` also turns accented letters
    /// into LaTeX accents and symbols into math, which classic BibTeX +
    /// pdflatex need.
    static func escape(_ s: String, latex: Bool) -> String {
        var out = ""
        var math = ""
        func closeMath() { if !math.isEmpty { out += "$\(math)$"; math = "" } }
        // Footnote stars on A&A titles are not part of the title (and Latin
        // Modern has no glyph for them); U+2010 is a plain hyphen.
        let cleaned = s.replacingOccurrences(of: "⋆", with: "").replacingOccurrences(of: "★", with: "")
            .replacingOccurrences(of: "\u{2010}", with: "-")
        for c in cleaned {
            // As math in both dialects: Latin Modern has no ₃, ′ or α.
            if let m = mathChars[c] {
                if let last = math.last, last.isLetter, m.first?.isLetter == true { math += " " }
                math += m
                continue
            }
            closeMath()
            switch c {
            case "\u{00A0}": out += "~"
            case "&": out += "\\&"
            case "%": out += "\\%"
            case "#": out += "\\#"
            case "_": out += "\\_"
            case "$": out += "\\$"
            case "{": out += "\\{"
            case "}": out += "\\}"
            case "~": out += "\\textasciitilde{}"
            case "^": out += "\\textasciicircum{}"
            case "\\": out += "\\textbackslash{}"
            case "|" where latex: out += "\\textbar{}"
            case "<" where latex: out += "\\textless{}"
            case ">" where latex: out += "\\textgreater{}"
            default:
                if latex, let r = latexAccents[c] { out += r }
                else if latex, !c.isASCII, let r = combined(c) { out += r }
                else { out.append(c) }
            }
        }
        closeMath()
        return out
    }

    static let combiningAccents: [UInt32: String] = [
        0x301: "'", 0x300: "`", 0x308: "\"", 0x302: "^", 0x303: "~", 0x30C: "v ", 0x327: "c ", 0x304: "=",
        0x30A: "r ", 0x306: "u ", 0x30B: "H ", 0x307: ".", 0x328: "k ",
    ]

    /// A letter plus one combining accent ("ı́", or a precomposed letter the
    /// table lacks) as a LaTeX accent: `{\'\i}`.
    static func combined(_ c: Character) -> String? {
        let scalars = Array(String(c).decomposedStringWithCanonicalMapping.unicodeScalars)
        guard scalars.count == 2, let acc = combiningAccents[scalars[1].value] else { return nil }
        let base: String
        switch scalars[0] {
        case "ı": base = "\\i"
        case "ȷ": base = "\\j"
        default:
            guard scalars[0].isASCII, CharacterSet.letters.contains(scalars[0]) else { return nil }
            base = String(scalars[0])
        }
        return "{\\" + acc + base + "}"
    }
}
