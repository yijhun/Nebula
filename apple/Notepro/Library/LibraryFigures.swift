import Foundation
import PDFKit

// Figures for every library paper (PAPER-LIBRARY.md §7.1–7.2): pdffigures2
// finds figure and table regions and their captions; the caption gives type,
// instrument, band and line tags. Only `figures.json` is stored; images are
// cropped from the PDF when they are shown or used.
//
// `Nebula --library-figures [--library <dir>] [--apply] [--force] [--only a,b]`
// Without --apply nothing changes: it runs pdffigures2 and writes
// `.import/figures-report.md`. With --apply it writes figures.json, keeping
// figures from zotero-figure and the user, after copying the old files to
// `.import/figures-backup-<date>/`. Papers that already have pdffigures2
// figures are skipped unless --force.

enum LibraryFigures {

    // MARK: Running pdffigures2

    struct Found {
        var figures: [LibraryFigure] = []
        var failed = false
    }

    /// Runs pdffigures2 over these PDFs (folder → PDF URL), `chunk` at a
    /// time, JSON only, regionless captions kept. Returns figures per folder
    /// in PDF points, bottom-left origin.
    static func run(_ pdfs: [(folder: String, url: URL)], chunk: Int = 25,
                    progress: ((Int, Int) -> Void)? = nil) -> [String: Found] {
        guard FigureExtractor.hasPdfFigures2, let java = FigureExtractor.javaPath else { return [:] }
        var out: [String: Found] = [:]
        let fm = FileManager.default
        var done = 0
        for start in stride(from: 0, to: pdfs.count, by: chunk) {
            let part = Array(pdfs[start..<min(start + chunk, pdfs.count)])
            let work = fm.temporaryDirectory.appendingPathComponent("nebula-figs-\(UUID().uuidString)", isDirectory: true)
            let inDir = work.appendingPathComponent("in", isDirectory: true)
            let outDir = work.appendingPathComponent("out", isDirectory: true)
            try? fm.createDirectory(at: inDir, withIntermediateDirectories: true)
            try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: work) }
            // Folder names may hold "&" or dots; pdffigures2 names its output
            // after the file, so the links are numbered.
            for (i, p) in part.enumerated() {
                try? fm.createSymbolicLink(at: inDir.appendingPathComponent("\(i).pdf"), withDestinationURL: p.url)
            }
            func extract(_ dir: URL, timeout: TimeInterval) {
                // PDFBox reads some JPEGs through a JDK-internal class that
                // newer Javas keep closed unless opened here.
                _ = runJava(java, args: ["-Xmx512m", "--add-opens", "java.desktop/com.sun.imageio.plugins.jpeg=ALL-UNNAMED",
                                         "-jar", FigureExtractor.pdfFigures2Jar.path, dir.path,
                                         "-t", "1", "-e", "-q", "-c", "-d", outDir.path + "/"], timeout: timeout)
            }
            extract(inDir, timeout: Double(60 + 20 * part.count))
            for (i, p) in part.enumerated() {
                var json = outDir.appendingPathComponent("\(i).json")
                // A batch that timed out (one long book in it) loses every
                // paper after it: each of those runs on its own, with time
                // for its length.
                if !fm.fileExists(atPath: json.path) {
                    let solo = work.appendingPathComponent("solo-\(i)", isDirectory: true)
                    try? fm.createDirectory(at: solo, withIntermediateDirectories: true)
                    try? fm.createSymbolicLink(at: solo.appendingPathComponent("\(i).pdf"), withDestinationURL: p.url)
                    let pages = PDFDocument(url: p.url)?.pageCount ?? 50
                    extract(solo, timeout: Double(60 + 2 * pages))
                    json = outDir.appendingPathComponent("\(i).json")
                }
                if let data = try? Data(contentsOf: json), let doc = PDFDocument(url: p.url) {
                    out[p.folder] = Found(figures: parse(data, doc: doc))
                } else {
                    out[p.folder] = Found(failed: true)
                }
            }
            done += part.count
            progress?(done, pdfs.count)
        }
        return out
    }

    private static func runJava(_ java: String, args: [String], timeout: TimeInterval) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: java)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        defer { pipe.fileHandleForReading.readabilityHandler = nil }
        do { try p.run() } catch { return false }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { p.terminate(); return false }
        return p.terminationStatus == 0
    }

    /// pdffigures2's JSON → figures. Its regions are at 72 dpi with a
    /// top-left origin on the crop box.
    static func parse(_ data: Data, doc: PDFDocument) -> [LibraryFigure] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let figs = (obj as? [String: Any])?["figures"] as? [[String: Any]] ?? (obj as? [[String: Any]]) ?? []
        let loose = (obj as? [String: Any])?["regionless-captions"] as? [[String: Any]] ?? []
        func label(_ d: [String: Any]) -> String {
            let type = (d["figType"] as? String) == "Table" ? "Table" : "Figure"
            return "\(type) \(d["name"] as? String ?? "?")"
        }
        var out: [LibraryFigure] = []
        for f in figs {
            guard let page = f["page"] as? Int, let b = f["regionBoundary"] as? [String: Double],
                  let x1 = b["x1"], let y1 = b["y1"], let x2 = b["x2"], let y2 = b["y2"],
                  let box = doc.page(at: page)?.bounds(for: .cropBox) else { continue }
            let r = [box.minX + x1, box.maxY - y2, box.minX + x2, box.maxY - y1].map { (Double($0) * 100).rounded() / 100 }
            out.append(LibraryFigure(label: label(f), page: page, rect: r, source: "pdffigures2",
                                     caption: clean(f["caption"] as? String ?? "")))
        }
        for c in loose {
            guard let page = c["page"] as? Int else { continue }
            out.append(LibraryFigure(label: label(c), page: page, rect: [], source: "pdffigures2",
                                     caption: clean(c["text"] as? String ?? "")))
        }
        return out
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "-\n", with: "").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Merging

    static func overlap(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == 4, b.count == 4 else { return 0 }
        let ra = ReaderAnnotations.rect(a), rb = ReaderAnnotations.rect(b)
        let i = ra.intersection(rb)
        guard !i.isNull else { return 0 }
        let inter = i.width * i.height
        return Double(inter / min(ra.width * ra.height, rb.width * rb.height))
    }

    /// New pdffigures2 results merged into a paper's figures: figures from
    /// zotero-figure and the user stay; a pdffigures2 figure they already
    /// cover only lends them its caption; old pdffigures2 entries go. Then
    /// every figure is tagged.
    static func merge(existing: [LibraryFigure], found: [LibraryFigure]) -> [LibraryFigure] {
        var kept = existing.filter { $0.source != "pdffigures2" }
        var added: [LibraryFigure] = []
        for f in found {
            if f.located, let i = kept.firstIndex(where: { $0.page == f.page && overlap($0.rect, f.rect) > 0.5 }) {
                if kept[i].caption.isEmpty { kept[i].caption = f.caption }
                continue
            }
            if !f.located, kept.contains(where: { $0.label == f.label }) || found.contains(where: { $0.located && $0.label == f.label }) {
                continue
            }
            added.append(f)
        }
        let all = (kept + added).sorted { ($0.page, $0.rect.last ?? 0) < ($1.page, $1.rect.last ?? 0) }
        return tagged(all)
    }

    // MARK: Tags from captions

    static let typeRules: [(String, [String])] = [
        ("channel map", ["channel map", "velocity channel", "channel maps"]),
        ("moment map", ["moment 0", "moment 1", "moment 2", "moment-0", "moment-1", "moment-2", "zeroth moment", "first moment",
                        "second moment", "first-moment", "integrated intensity", "intensity-weighted", "velocity field", "mom0", "mom1"]),
        ("PV diagram", ["position-velocity", "position–velocity", "position velocity", "pv diagram", "p-v diagram", "pv plot", "pv-diagram"]),
        ("SED", ["spectral energy distribution", " sed"]),
        ("light curve", ["light curve", "lightcurve"]),
        ("CMD/HR diagram", ["colour-magnitude", "color-magnitude", "colour–magnitude", "color–magnitude", " cmd",
                            "hertzsprung", "hr diagram", "h-r diagram", "hrd"]),
        ("radial profile", ["radial profile", "as a function of radius", "radial distribution", "azimuthally averaged",
                            "azimuthally-averaged", "radial intensity"]),
        ("corner plot", ["corner plot", "posterior distribution", "mcmc"]),
        ("polarization map", ["polarization", "polarisation", "magnetic field orientation", "b-field"]),
        ("model schematic", ["schematic", "sketch", "cartoon", "illustration of", "diagram illustrating"]),
        ("spectrum", ["spectrum", "spectra", "spectral profile", "line profile", "line profiles"]),
        ("continuum image", ["continuum image", "continuum emission", "continuum map", "dust emission", "dust continuum",
                             "three-colour", "three-color", "false-colour", "false-color", "rgb image", "composite image"]),
    ]

    static let instrumentNames: [(String, String)] = [
        // (pattern, canonical) — longer names first
        ("Karl G. Jansky Very Large Array", "VLA"), ("JVLA", "VLA"), ("VLA", "VLA"), ("VLBA", "VLBA"), ("ngVLA", "ngVLA"),
        ("ALMA", "ALMA"), ("ACA", "ACA"), ("SMA", "SMA"), ("NOEMA", "NOEMA"), ("PdBI", "PdBI"), ("IRAM 30", "IRAM 30m"),
        ("IRAM-30", "IRAM 30m"), ("JCMT", "JCMT"), ("SCUBA-2", "SCUBA-2"), ("SCUBA", "SCUBA"), ("APEX", "APEX"),
        ("Herschel", "Herschel"), ("PACS", "Herschel/PACS"), ("SPIRE", "Herschel/SPIRE"), ("HIFI", "Herschel/HIFI"),
        ("Spitzer", "Spitzer"), ("IRAC", "Spitzer/IRAC"), ("MIPS", "Spitzer/MIPS"), ("JWST", "JWST"), ("NIRCam", "JWST/NIRCam"),
        ("MIRI", "JWST/MIRI"), ("NIRSpec", "JWST/NIRSpec"), ("HST", "HST"), ("Hubble", "HST"), ("WISE", "WISE"),
        ("2MASS", "2MASS"), ("SOFIA", "SOFIA"), ("HAWC+", "SOFIA/HAWC+"), ("FORCAST", "SOFIA/FORCAST"), ("GBT", "GBT"),
        ("Effelsberg", "Effelsberg"), ("Nobeyama", "Nobeyama"), ("CARMA", "CARMA"), ("OVRO", "OVRO"), ("BIMA", "BIMA"),
        ("ATCA", "ATCA"), ("MeerKAT", "MeerKAT"), ("GMRT", "GMRT"), ("LOFAR", "LOFAR"), ("Chandra", "Chandra"),
        ("XMM", "XMM-Newton"), ("Gaia", "Gaia"), ("VLT", "VLT"), ("MUSE", "VLT/MUSE"), ("SINFONI", "VLT/SINFONI"),
        ("Keck", "Keck"), ("Subaru", "Subaru"), ("Gemini", "Gemini"), ("UKIRT", "UKIRT"), ("Mopra", "Mopra"),
        ("Parkes", "Parkes"), ("VERA", "VERA"), ("KVN", "KVN"), ("EVN", "EVN"), ("MSX", "MSX"), ("ATLASGAL", "ATLASGAL"),
        ("Hi-GAL", "Hi-GAL"), ("GLIMPSE", "GLIMPSE"), ("UKIDSS", "UKIDSS"),
    ]

    /// Subscript digits → digits ("NH₃" → "NH3"), so line names match.
    static func plainDigits(_ s: String) -> String {
        var out = ""
        for c in s {
            if let i = "₀₁₂₃₄₅₆₇₈₉".firstIndex(of: c) { out += String("₀₁₂₃₄₅₆₇₈₉".distance(from: "₀₁₂₃₄₅₆₇₈₉".startIndex, to: i)) }
            else if let i = "⁰¹²³⁴⁵⁶⁷⁸⁹".firstIndex(of: c) { out += String("⁰¹²³⁴⁵⁶⁷⁸⁹".distance(from: "⁰¹²³⁴⁵⁶⁷⁸⁹".startIndex, to: i)) }
            else if c == "⁺" { out += "+" }
            else { out.append(c) }
        }
        return out
    }

    static func matches(_ pattern: String, in s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = s as NSString
        return re.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
            (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
        }
    }

    /// Whole words only: "spectra" must not match "spectral".
    static func hasPhrase(_ text: String, _ phrase: String) -> Bool {
        let p = #"(?<![a-z0-9])"# + NSRegularExpression.escapedPattern(for: phrase.trimmingCharacters(in: .whitespaces)) + #"(?![a-z0-9])"#
        return text.range(of: p, options: .regularExpression) != nil
    }

    static func types(_ caption: String, isTable: Bool) -> [String] {
        if isTable { return ["table"] }
        let c = caption.lowercased()
        var out: [String] = []
        for (t, keys) in typeRules where keys.contains(where: { hasPhrase(c, $0) }) { out.append(t) }
        // "Spectra" also appears in "spectral energy distribution" captions.
        if out.contains("SED") { out.removeAll { $0 == "spectrum" } }
        return out
    }

    static func instruments(_ caption: String) -> [String] {
        var out: [String] = []
        for (name, canon) in instrumentNames where !out.contains(canon) {
            // "VLA3" or "ALMA-1" is a source name, not the telescope.
            let p = #"(?<![A-Za-z0-9])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z0-9]|-\d)"#
            if !matches(p, in: caption).isEmpty { out.append(canon) }
        }
        // "Herschel/PACS" makes a bare "Herschel" redundant.
        return out.filter { o in !out.contains { $0 != o && $0.hasPrefix(o + "/") } }
    }

    static func bands(_ caption: String) -> [String] {
        var out: [String] = []
        let s = plainDigits(caption)
        for m in matches(#"(?<![\w.])(\d+(?:\.\d+)?)\s?(mm|cm|µm|μm|micron|microns|GHz|MHz|Å)(?![A-Za-z])"#, in: s) {
            var unit = m[2]
            if unit == "μm" || unit.hasPrefix("micron") { unit = "µm" }
            // Observing bands only: "10¹⁶ cm" reads as "1016 cm" and is a size.
            let limits: [String: Double] = ["mm": 30, "cm": 100, "µm": 1000, "GHz": 1000, "MHz": 5000, "Å": 100000]
            guard let v = Double(m[1]), v > 0, v <= (limits[unit] ?? .infinity) else { continue }
            let b = "\(m[1]) \(unit)"
            if !out.contains(b) { out.append(b) }
        }
        for m in matches(#"\b(Ks|Ka|Ku|[UBVRIJHKLMNQXC])[- ]band\b"#, in: s) {
            let b = "\(m[1]) band"
            if !out.contains(b) { out.append(b) }
        }
        return out
    }

    static let molecules = ["13CO", "C18O", "C17O", "12CO", "CO", "HCO+", "H13CO+", "N2H+", "N2D+", "NH3", "CH3CN", "CH3OH",
                            "SiO", "CS", "HCN", "HNC", "H2CO", "SO2", "SO", "DCN", "DCO+", "C2H", "CCH", "HC3N", "OCS",
                            "CN", "H2S", "HNCO", "CH3CCH", "H2O", "OH", "[CII]", "[C II]", "[OI]", "[O I]", "[NII]", "[N II]",
                            "Brγ", "Hα", "Hβ", "Paα", "H30α", "H40α", "H66α"]

    static func lines(_ caption: String) -> [String] {
        let s = plainDigits(caption)
        var out: [String] = []
        for mol in molecules {
            let p = #"(?<![A-Za-z0-9+])"# + NSRegularExpression.escapedPattern(for: mol)
                + #"(?![A-Za-z0-9+])\s*(?:\(\s*(?:J\s*=\s*)?(\d+(?:,\d+)?)\s*[–\-−→]\s*(\d+(?:,\d+)?)\s*\)|J\s*=\s*(\d+)\s*[–\-−→]\s*(\d+)|\(\s*(\d+)\s*,\s*(\d+)\s*\))?"#
            for m in matches(p, in: s) {
                var name = mol == "12CO" ? "CO" : mol.replacingOccurrences(of: " ", with: "")
                let up = m[1].isEmpty ? m[3] : m[1], low = m[1].isEmpty ? m[4] : m[2]
                if !up.isEmpty, !low.isEmpty { name += " \(up)–\(low)" }
                else if !m[5].isEmpty { name += " (\(m[5]),\(m[6]))" }     // NH3 (2,2)
                if !out.contains(name) { out.append(name) }
            }
        }
        // A bare "CO" next to "CO 2–1" adds nothing.
        return out.filter { o in !out.contains { $0 != o && $0.hasPrefix(o + " ") } }
    }

    /// Tags every figure from its caption. "Same as Fig. 3 but …" inherits
    /// Figure 3's types and instruments.
    static func tagged(_ figs: [LibraryFigure]) -> [LibraryFigure] {
        var out = figs
        for i in out.indices {
            let c = out[i].caption
            out[i].types = types(c, isTable: out[i].isTable)
            out[i].instruments = instruments(c)
            out[i].bands = bands(c)
            out[i].lines = lines(c)
        }
        for i in out.indices where out[i].types?.isEmpty != false {
            guard let m = matches(#"(?i)^(?:figure|fig\.?)\s*\S+\s*[.:]?\s*(?:same as|as in|similar to|as)\s+(?:fig(?:ure)?\.?)\s*(\d+)"#,
                                  in: out[i].caption).first,
                  let src = out.first(where: { $0.label == "Figure \(m[1])" }) else { continue }
            out[i].types = src.types
            if out[i].instruments?.isEmpty != false { out[i].instruments = src.instruments }
        }
        return out
    }

    // MARK: Library job

    struct Report {
        var papers = 0, failed: [String] = [], located = 0, tables = 0, unlocated = 0
        var noFigures: [String] = []
        var typed = 0, figuresTotal = 0
        var typeCounts: [String: Int] = [:], instrumentCounts: [String: Int] = [:]
    }

    /// Papers already run, with what happened ("ok", "failed", "none"), so
    /// a scan with no figures or a PDF pdffigures2 cannot read is not run
    /// again and again. `.import/figures-attempted.json`.
    static func attemptedURL(_ store: PaperLibraryStore) -> URL { store.importDir.appendingPathComponent("figures-attempted.json") }

    /// Papers to process: with a PDF, not run before (unless `force`), and
    /// no pdffigures2 figures yet.
    static func pending(_ store: PaperLibraryStore, force: Bool, only: Set<String>?) -> [(folder: String, url: URL)] {
        let attempted = store.read([String: String].self, from: attemptedURL(store)) ?? [:]
        return store.allPapers().compactMap { p in
            guard let name = p.meta.pdf, only?.contains(p.folder) ?? true else { return nil }
            let url = store.folder(p.folder).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            if !force, only == nil, attempted[p.folder] != nil { return nil }
            if !force {
                let figs = store.read([LibraryFigure].self, from: store.folder(p.folder).appendingPathComponent("figures.json")) ?? []
                if figs.contains(where: { $0.source == "pdffigures2" }) { return nil }
            }
            return (p.folder, url)
        }
    }

    @discardableResult
    static func process(store: PaperLibraryStore, apply: Bool, force: Bool = false, only: Set<String>? = nil,
                        progress: ((Int, Int) -> Void)? = nil) -> Report {
        let todo = pending(store, force: force, only: only)
        let found = run(todo, progress: progress)
        var r = Report()
        let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmm"; return f.string(from: Date()) }()
        var attempted = store.read([String: String].self, from: attemptedURL(store)) ?? [:]
        let backup = store.importDir.appendingPathComponent("figures-backup-\(stamp)", isDirectory: true)
        for (folder, _) in todo {
            r.papers += 1
            guard let f = found[folder], !f.failed else {
                r.failed.append(folder); attempted[folder] = "failed"; continue
            }
            attempted[folder] = f.figures.isEmpty ? "none" : "ok"
            let url = store.folder(folder).appendingPathComponent("figures.json")
            let existing = store.read([LibraryFigure].self, from: url) ?? []
            let merged = merge(existing: existing, found: f.figures)
            for g in merged {
                r.figuresTotal += 1
                if !g.located { r.unlocated += 1 } else if g.isTable { r.tables += 1 } else { r.located += 1 }
                if !(g.types ?? []).isEmpty, !g.isTable { r.typed += 1 }
                for t in g.types ?? [] { r.typeCounts[t, default: 0] += 1 }
                for t in g.instruments ?? [] { r.instrumentCounts[t, default: 0] += 1 }
            }
            if !merged.contains(where: \.located) { r.noFigures.append(folder) }
            if apply {
                if !existing.isEmpty {
                    try? FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                    try? store.write(existing, to: backup.appendingPathComponent("\(folder).json"))
                }
                try? store.write(merged, to: url)
            }
        }
        if apply {
            try? store.write(attempted, to: attemptedURL(store))
            LibraryAdd.notifyChanged()
        }
        return r
    }

    /// `--retag`: re-reads every stored caption with the current rules,
    /// without running pdffigures2.
    static func retag(store: PaperLibraryStore, apply: Bool) -> Report {
        var r = Report()
        for p in store.allPapers() {
            let url = store.folder(p.folder).appendingPathComponent("figures.json")
            guard let figs = store.read([LibraryFigure].self, from: url), !figs.isEmpty else { continue }
            let t = tagged(figs)
            r.papers += 1
            for g in t {
                if !g.located { r.unlocated += 1 } else if g.isTable { r.tables += 1 } else { r.located += 1 }
                if !(g.types ?? []).isEmpty, !g.isTable { r.typed += 1 }
                for x in g.types ?? [] { r.typeCounts[x, default: 0] += 1 }
                for x in g.instruments ?? [] { r.instrumentCounts[x, default: 0] += 1 }
            }
            if apply, t != figs { try? store.write(t, to: url) }
        }
        if apply { LibraryAdd.notifyChanged() }
        return r
    }

    static func markdown(_ r: Report, applied: Bool) -> String {
        var md = "# Figures\n\n\(applied ? "Written to figures.json." : "Nothing changed (dry run).")\n\n"
        md += "- Papers: \(r.papers) (\(r.failed.count) failed)\n"
        md += "- Figures located: \(r.located), tables: \(r.tables), captions not located: \(r.unlocated)\n"
        md += "- Figures with a type from the caption: \(r.typed) of \(r.located + r.unlocated)\n"
        md += "- Papers with no located figure: \(r.noFigures.count)\n\n"
        md += "## Types\n\n" + r.typeCounts.sorted { $0.value > $1.value }.map { "- \($0.key): \($0.value)" }.joined(separator: "\n")
        md += "\n\n## Instruments\n\n" + r.instrumentCounts.sorted { $0.value > $1.value }.map { "- \($0.key): \($0.value)" }.joined(separator: "\n")
        if !r.failed.isEmpty { md += "\n\n## Failed\n\n" + r.failed.map { "- \($0)" }.joined(separator: "\n") }
        if !r.noFigures.isEmpty { md += "\n\n## No located figure\n\n" + r.noFigures.map { "- \($0)" }.joined(separator: "\n") }
        return md + "\n"
    }

    static func runCLI() -> Never {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return (args[i + 1] as NSString).expandingTildeInPath
        }
        let store = PaperLibraryStore(root: value("--library").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? PaperLibraryStore.defaultRoot)
        guard FigureExtractor.hasPdfFigures2 else { print("pdffigures2 or Java not found"); exit(2) }
        let apply = args.contains("--apply")
        if args.contains("--classify") {
            guard FigureVision.available else { print("Ollama with \(FigureVision.model) is not running"); exit(2) }
            let limit = value("--limit").flatMap { Int($0) } ?? .max
            let t0 = Date()
            let r = FigureVision.classify(store: store, apply: apply, limit: limit) { n in if n % 50 == 0 { print("  \(n)") } }
            print(String(format: "Classified %d figures in %d papers (%d failed) in %.0f s. %@", r.classified, r.papers, r.failed,
                         Date().timeIntervalSince(t0), apply ? "Written." : "Dry run: nothing changed."))
            exit(0)
        }
        if args.contains("--embed") {
            let figs = store.allPapers().flatMap { store.read([LibraryFigure].self, from: store.folder($0.folder).appendingPathComponent("figures.json")) ?? [] }
            let t0 = Date()
            do {
                try FigureEmbeddings.shared.update(figs) { d, t in if d % 640 == 0 || d == t { print("  \(d)/\(t)") } }
                print(String(format: "Caption vectors up to date (%.0f s).", Date().timeIntervalSince(t0)))
                exit(0)
            } catch { print("Embedding failed: \(error.localizedDescription)"); exit(1) }
        }
        if args.contains("--retag") {
            let r = retag(store: store, apply: apply)
            try? markdown(r, applied: apply).write(to: store.importDir.appendingPathComponent("figures-report.md"), atomically: true, encoding: .utf8)
            print("Retagged \(r.papers) papers: \(r.typed) of \(r.located + r.unlocated) figures typed. \(apply ? "Written." : "Dry run.")")
            exit(0)
        }
        let only = value("--only").map { Set($0.split(separator: ",").map(String.init)) }
        let start = Date()
        let r = process(store: store, apply: apply, force: args.contains("--force"), only: only) { done, total in
            print("  \(done)/\(total)")
        }
        try? FileManager.default.createDirectory(at: store.importDir, withIntermediateDirectories: true)
        try? markdown(r, applied: apply).write(to: store.importDir.appendingPathComponent("figures-report.md"), atomically: true, encoding: .utf8)
        print(String(format: "%d papers in %.0f s: %d figures, %d tables, %d captions not located, %d typed; %d failed. %@",
                     r.papers, Date().timeIntervalSince(start), r.located, r.tables, r.unlocated, r.typed, r.failed.count,
                     apply ? "Written." : "Dry run: nothing changed."))
        exit(r.failed.count == r.papers && r.papers > 0 ? 1 : 0)
    }

    /// For a paper just added: its figures, then their classes from the
    /// vision model when Ollama is running, in the background.
    static func extractInBackground(folder: String, store: PaperLibraryStore) {
        guard FigureExtractor.hasPdfFigures2 else { return }
        DispatchQueue.global(qos: .utility).async {
            process(store: store, apply: true, only: [folder])
            if FigureVision.available { FigureVision.classify(store: store, apply: true, only: [folder]) }
        }
    }
}
