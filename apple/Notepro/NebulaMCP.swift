import Foundation
import AppKit
import PDFKit

/// Nebula as an MCP tool server, so the chat panel's AI (Claude Code / Codex)
/// can reach the user's paper library and NASA ADS itself — search, read
/// abstracts and full texts, export BibTeX, and add missing papers.
///
/// Started as `Nebula --mcp` by the CLI (see `NebulaMCP.claudeArgs` /
/// `codexArgs`). It's the app's own binary, so it reuses LibraryService,
/// LiteratureSearch and PDFKit rather than duplicating them. JSON-RPC 2.0,
/// one message per line on stdin/stdout. Nothing else may write to stdout.
enum NebulaMCP {
    static let serverName = "nebula"
    /// Set by `--paper <folder>`: the reader conversation's paper.
    static var paperFolder: URL?

    // MARK: - Wiring into the CLIs

    /// Settings toggle (default on).
    static var enabled: Bool { UserDefaults.standard.object(forKey: "aiZoteroTools") as? Bool ?? true }

    /// Path of the running app's binary — the server is the same executable.
    static var executable: String? { Bundle.main.executablePath }

    /// Claude Code: an --mcp-config file, and every nebula tool pre-approved.
    /// (The one tool that writes, library_add, asks the user itself.)
    /// With `paper`, the server also offers the reader tools for that library
    /// folder (`Nebula --mcp --paper <folder>`).
    static func claudeArgs(paper: URL? = nil) -> [String] {
        guard enabled || paper != nil, let exe = executable else { return [] }
        let args = ["--mcp"] + (paper.map { ["--paper", $0.path] } ?? [])
        let config: [String: Any] = ["mcpServers": [serverName: ["command": exe, "args": args]]]
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nebula", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(paper.map { "mcp-paper-\($0.lastPathComponent).json" } ?? "mcp.json")
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted]),
              (try? data.write(to: file)) != nil else { return [] }
        return ["--mcp-config", file.path, "--allowedTools", "mcp__\(serverName)"]
    }

    /// Codex: config overrides for this run only (the user's config.toml is untouched).
    static func codexArgs(paper: URL? = nil) -> [String] {
        guard enabled || paper != nil, let exe = executable else { return [] }
        func toml(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let args = (["--mcp"] + (paper.map { ["--paper", $0.path] } ?? [])).map(toml)
        // `exec` runs with no one to approve tool calls, so they'd all be
        // refused; pre-approve ours (library_add still asks the user itself).
        return ["-c", "mcp_servers.\(serverName).command=\(toml(exe))",
                "-c", "mcp_servers.\(serverName).args=[\(args.joined(separator: ","))]",
                "-c", "mcp_servers.\(serverName).default_tools_approval_mode=\"approve\""]
    }

    /// What the AI is told about the tools (appended to its system prompt).
    static var instruction: String? {
        guard enabled else { return nil }
        return """
        You can reach the user's paper library and NASA ADS through the `nebula` tools.
        - Cite only with citekeys returned by library_search or library_get, written as [@citekey]. Never invent a citekey.
        - If a paper you want to cite is not in the library, find it with ads_search (or arxiv_search), then offer to add it with library_add — the user confirms in a dialog — and cite the key it returns.
        - To check numbers, equations or claims against a paper, read it with library_fulltext rather than relying on memory.
        - To look at a figure use library_figure; when you have described one, save the description with library_figure_note.
        """
    }

    // MARK: - Server loop

    private static let out = FileHandle.standardOutput
    private static let writeLock = NSLock()

    /// Never returns. Requests are handled on the main thread (the library and
    /// ADS helpers complete there, and the confirmation dialog must run there).
    static func run() -> Never {
        let argv = CommandLine.arguments
        if let i = argv.firstIndex(of: "--paper"), i + 1 < argv.count {
            paperFolder = URL(fileURLWithPath: argv[i + 1], isDirectory: true)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)          // a dialog, never a Dock icon
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) {
                guard let data = line.data(using: .utf8),
                      let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                DispatchQueue.main.async { handle(msg) }
            }
            exit(0)                                   // the CLI closed our stdin
        }
        while true { RunLoop.main.run(mode: .default, before: .distantFuture) }
    }

    private static func send(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        writeLock.lock(); out.write(data); writeLock.unlock()
    }

    private static func reply(_ id: Any?, result: [String: Any]) {
        guard let id else { return }
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func fail(_ id: Any?, code: Int, _ message: String) {
        guard let id else { return }
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func handle(_ msg: [String: Any]) {
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            reply(id, result: [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
                "capabilities": ["tools": [:]],
                "serverInfo": ["name": serverName, "version": "1.0"],
            ])
        case "ping":
            reply(id, result: [:])
        case "tools/list":
            reply(id, result: ["tools": (enabled ? tools : []) + (paperFolder != nil ? ReaderMCPTools.tools() : [])])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            if name == "library_figure" {
                let (content, isError) = libraryFigure(args)
                reply(id, result: ["content": content, "isError": isError])
                return
            }
            if name.hasPrefix("reader_"), let folder = paperFolder {
                let (content, isError) = ReaderMCPTools.call(name, args, folder: folder)
                reply(id, result: ["content": content, "isError": isError])
                return
            }
            call(name, args) { text, isError in
                reply(id, result: ["content": [["type": "text", "text": text]], "isError": isError])
            }
        default:
            if id != nil { fail(id, code: -32601, "method not found: \(method)") }   // notifications: ignore
        }
    }

    // MARK: - Tools

    private static func schema(_ props: [String: [String: Any]], required: [String]) -> [String: Any] {
        ["type": "object", "properties": props, "required": required]
    }
    private static let str: [String: Any] = ["type": "string"]
    private static let strs: [String: Any] = ["type": "array", "items": ["type": "string"]]
    private static let int: [String: Any] = ["type": "integer"]

    static let tools: [[String: Any]] = [
        ["name": "library_search",
         "description": "Search the user's paper library by title, author, year, journal, tag or identifier (falls back to abstracts). Returns citekeys to cite as [@citekey].",
         "inputSchema": schema(["query": str, "limit": int], required: ["query"])],
        ["name": "library_get",
         "description": "Bibliographic record for citekeys from the user's paper library: authors, year, journal, volume, pages, DOI and abstract.",
         "inputSchema": schema(["citekeys": strs], required: ["citekeys"])],
        ["name": "library_bibtex",
         "description": "BibTeX entries for citekeys from the user's paper library.",
         "inputSchema": schema(["citekeys": strs], required: ["citekeys"])],
        ["name": "library_fulltext",
         "description": "Text of a paper's PDF in the user's library, page by page. Use page_from/page_to for long papers.",
         "inputSchema": schema(["citekey": str, "page_from": int, "page_to": int, "max_chars": int], required: ["citekey"])],
        ["name": "ads_search",
         "description": "Search NASA ADS (astronomy literature). Query uses ADS syntax, e.g. 'author:\"Sandell, G\" year:2020' or 'NGC 7538 IRS1 jet'. Returns bibcodes, DOIs and abstracts.",
         "inputSchema": schema(["query": str, "rows": int], required: ["query"])],
        ["name": "arxiv_search",
         "description": "Search arXiv by keywords. Returns arXiv ids and abstracts.",
         "inputSchema": schema(["query": str], required: ["query"])],
        ["name": "library_figure",
         "description": "Look at one figure of a library paper: its image, caption and tags. figure is the label, e.g. \"Figure 3\" or \"Fig. 3\".",
         "inputSchema": schema(["citekey": str, "figure": str], required: ["citekey", "figure"])],
        ["name": "library_figure_note",
         "description": "Save a short English description of a figure (what it shows, axes, key result) so the user's figure gallery keeps it. Use after looking at it with library_figure.",
         "inputSchema": schema(["citekey": str, "figure": str, "description": str], required: ["citekey", "figure", "description"])],
        ["name": "library_add",
         "description": "Add papers to the user's paper library. Identifiers: ADS bibcodes, DOIs, arXiv ids, or URLs containing one. The user is shown the list and must confirm; arXiv PDFs are downloaded. Returns the citekeys (the existing key when the paper is already there).",
         "inputSchema": schema(["identifiers": strs, "reason": str], required: ["identifiers"])],
    ]

    /// Names the tools had while the library lived in Zotero; sessions that
    /// started then still call them.
    static let oldNames = ["zotero_search": "library_search", "zotero_get": "library_get",
                           "zotero_bibtex": "library_bibtex", "zotero_fulltext": "library_fulltext",
                           "zotero_add": "library_add"]

    private static func call(_ name: String, _ a: [String: Any],
                             _ done: @escaping (String, Bool) -> Void) {
        switch oldNames[name] ?? name {
        case "library_search":
            let q = a["query"] as? String ?? ""
            let limit = max(1, min(a["limit"] as? Int ?? 10, 50))
            LibraryService.search(q) { items in
                guard !items.isEmpty else {
                    return done("No match in the library for \"\(q)\". (If the paper isn't in the library, try ads_search, then library_add.)", false)
                }
                done(items.prefix(limit).map { "[@\($0.citekey)] \($0.authors) (\($0.year)) — \($0.title)" }
                        .joined(separator: "\n"), false)
            }
        case "library_get":
            let keys = a["citekeys"] as? [String] ?? []
            LibraryService.fullMeta(keys) { map in
                let lines = keys.map { k -> String in
                    guard let m = map[k] else { return "[@\(k)] — not in the user's library" }
                    return """
                    [@\(k)]
                    title: \(m.title)
                    authors: \(m.authors)
                    year: \(m.year)  journal: \(m.journal)  volume: \(m.volume)  pages: \(m.pages)
                    doi: \(m.doi)
                    abstract: \(m.abstract)
                    """
                }
                done(lines.joined(separator: "\n\n"), false)
            }
        case "library_bibtex":
            LibraryService.exportBib(a["citekeys"] as? [String] ?? [], format: .bibtex) { bib in
                done(bib.isEmpty ? "None of these citekeys are in the user's library." : bib, bib.isEmpty)
            }
        case "library_fulltext":
            fulltext(a, done)
        case "ads_search":
            let rows = max(1, min(a["rows"] as? Int ?? 10, 25))
            LiteratureSearch.ads(a["query"] as? String ?? "") { result in
                switch result {
                case .success(let papers):
                    done(papers.isEmpty ? "No ADS results." : papers.prefix(rows).map(describe).joined(separator: "\n\n"), false)
                case .failure(let e):
                    done("ADS search failed: \(e.localizedDescription)", true)
                }
            }
        case "arxiv_search":
            LiteratureSearch.arxiv(a["query"] as? String ?? "") { papers in
                done(papers.isEmpty ? "No arXiv results." : papers.prefix(10).map(describe).joined(separator: "\n\n"), false)
            }
        case "library_add":
            add(a, done)
        case "library_figure_note":
            done(figureNote(a), false)
        default:
            done("Unknown tool \(name)", true)
        }
    }

    private static func describe(_ p: Paper) -> String {
        let abstract = p.abstract.count > 500 ? String(p.abstract.prefix(500)) + "…" : p.abstract
        return "\(p.source) \(p.identifier)\(p.doi.isEmpty ? "" : "  doi:\(p.doi)")\n\(p.authorLine) (\(p.year)) — \(p.title)\n\(abstract)"
    }

    private static func fulltext(_ a: [String: Any], _ done: @escaping (String, Bool) -> Void) {
        let key = a["citekey"] as? String ?? ""
        LibraryService.attachments(key) { atts in
            guard let pdf = atts.first(where: \.isPDF),
                  let doc = PDFDocument(url: URL(fileURLWithPath: pdf.path)) else {
                return done("No PDF for [@\(key)] in the library.", true)
            }
            let n = doc.pageCount
            let from = max(1, a["page_from"] as? Int ?? 1)
            let to = min(n, a["page_to"] as? Int ?? n)
            let cap = max(2_000, min(a["max_chars"] as? Int ?? 40_000, 120_000))
            var text = "[@\(key)] — \(n) pages\n"
            var p = from
            while p <= to, text.count < cap {
                text += "\n--- page \(p) ---\n" + (doc.page(at: p - 1)?.string ?? "")
                p += 1
            }
            if text.count > cap { text = String(text.prefix(cap)) }
            if p <= to { text += "\n\n[truncated after page \(p - 1) of \(n); ask for page_from=\(p) to continue]" }
            done(text, false)
        }
    }

    // MARK: figures

    private static func figureFolder(_ key: String) -> String? { LibraryCatalog.shared.current().paper(key)?.folder }

    private static func sameLabel(_ a: String, _ b: String) -> Bool {
        func n(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: ".", with: "").replacingOccurrences(of: "fig ", with: "figure ")
                .trimmingCharacters(in: .whitespaces)
        }
        return n(a) == n(b)
    }

    /// The figure's image and caption, from any library paper.
    private static func libraryFigure(_ a: [String: Any]) -> ([[String: Any]], Bool) {
        let key = a["citekey"] as? String ?? "", label = a["figure"] as? String ?? ""
        guard let folder = figureFolder(key) else { return ([["type": "text", "text": "[@\(key)] is not in the library."]], true) }
        let store = LibraryCatalog.shared.store
        var (content, isError) = ReaderMCPTools.call("reader_figure", ["label": label], folder: store.folder(folder))
        if !isError, let f = (store.read([LibraryFigure].self, from: store.folder(folder).appendingPathComponent("figures.json")) ?? [])
            .first(where: { sameLabel($0.label, label) }) {
            let tags = [f.types, f.instruments, f.bands, f.lines].compactMap { $0 }.flatMap { $0 } + [f.coarse].compactMap { $0 }
            var extra = "[@\(key)]"
            if !tags.isEmpty { extra += " tags: " + tags.joined(separator: ", ") }
            if let d = f.claudeDescription { extra += "\nSaved description: \(d)" }
            content.insert(["type": "text", "text": extra], at: 0)
        }
        isError = isError || content.isEmpty
        return (content, isError)
    }

    private static func figureNote(_ a: [String: Any]) -> String {
        let key = a["citekey"] as? String ?? "", label = a["figure"] as? String ?? ""
        let text = (a["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let folder = figureFolder(key), !text.isEmpty else { return "Nothing saved: unknown citekey or empty description." }
        let store = LibraryCatalog.shared.store
        let url = store.folder(folder).appendingPathComponent("figures.json")
        var figs = store.read([LibraryFigure].self, from: url) ?? []
        guard let i = figs.firstIndex(where: { sameLabel($0.label, label) }) else {
            return "No \(label) in [@\(key)]. Known: \(figs.map(\.label).joined(separator: ", "))"
        }
        figs[i].claudeDescription = String(text.prefix(2000))
        try? store.write(figs, to: url)
        LibraryAdd.notifyChanged()
        return "Saved the description of \(figs[i].label) in [@\(key)]."
    }

    // MARK: library_add

    /// Look each identifier up (ADS, then arXiv / doi.org), show the user
    /// exactly what will be added, and only on their OK write it into the
    /// library. Returns the citekeys.
    private static func add(_ a: [String: Any], _ done: @escaping (String, Bool) -> Void) {
        let raw = (a["identifiers"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !raw.isEmpty else { return done("No identifiers given.", true) }
        let store = PaperLibraryStore(root: PaperLibraryStore.defaultRoot)
        DispatchQueue.global(qos: .userInitiated).async {
            let net = LibraryAdd.Net.live()
            var found: [LibraryAdd.Proposal] = []
            var missing: [String] = []
            for r in raw {
                guard let id = LibraryAdd.parse(r) else { missing.append(r); continue }
                do {
                    let p = try LibraryAdd.propose(id, store: store, net: net)
                    // Two identifiers for the same paper in one call: keep the first.
                    if found.contains(where: { LibraryAdd.duplicate(p.meta, in: [("", $0.meta)]) != nil }) { continue }
                    found.append(p)
                } catch { missing.append(r) }
            }
            DispatchQueue.main.async {
                guard !found.isEmpty else {
                    return done("Couldn't find metadata for: \(missing.joined(separator: ", ")).", true)
                }
                let existing = found.filter { $0.duplicate != nil }
                let new = found.filter { $0.duplicate == nil }
                guard !new.isEmpty else {
                    let keys = existing.compactMap { store.meta(folder: $0.duplicate!)?.citekey }
                    return done("Already in the library. Cite them as:\n" + keys.map { "[@\($0)]" }.joined(separator: "\n"), false)
                }
                let alert = NSAlert()
                alert.messageText = String(format: LZ("AI 想把 %d 篇論文加入你的論文庫"), new.count)
                var info = new.map { p in
                    "• " + LibraryAddSheet.summary(p.meta) + (p.arxivPDF != nil ? "  [PDF: arXiv]" : "")
                }.joined(separator: "\n")
                if !existing.isEmpty {
                    info += "\n\n" + LZ("已經在論文庫") + "：" + existing.compactMap { store.meta(folder: $0.duplicate!)?.citekey }.joined(separator: ", ")
                }
                if let reason = a["reason"] as? String, !reason.isEmpty { info += "\n" + LZ("原因") + "：" + reason }
                if !missing.isEmpty { info += "\n\n" + LZ("找不到資料") + "：" + missing.joined(separator: ", ") }
                alert.informativeText = info
                alert.addButton(withTitle: LZ("加入論文庫"))
                alert.addButton(withTitle: LZ("取消"))
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn else {
                    return done("The user declined adding these papers. Don't add them; cite only papers already in the library.", false)
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    var keys: [String] = []
                    var failed: [String] = []
                    for p in new {
                        do {
                            let folder = try LibraryAdd.commit(p, store: store, net: net, downloadPDF: true)
                            LibraryFigures.extractInBackground(folder: folder, store: store)
                            keys.append(store.meta(folder: folder)?.citekey ?? p.meta.citekey)
                        } catch { failed.append("\(p.meta.citekey): \(error.localizedDescription)") }
                    }
                    keys += existing.compactMap { store.meta(folder: $0.duplicate!)?.citekey }
                    DispatchQueue.main.async {
                        var msg = "Added to the library. Cite them as:\n" + keys.map { "[@\($0)]" }.joined(separator: "\n")
                        if !failed.isEmpty { msg += "\nFailed: \(failed.joined(separator: "; "))" }
                        if !missing.isEmpty { msg += "\nNot found: \(missing.joined(separator: ", "))" }
                        done(msg, keys.isEmpty)
                    }
                }
            }
        }
    }
}
