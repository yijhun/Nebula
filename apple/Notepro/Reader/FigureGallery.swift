import SwiftUI
import PDFKit
import AppKit

// The figure gallery (PAPER-LIBRARY.md §7.4): every figure in the library,
// searchable by caption and filtered by type, instrument, band and line,
// with a compare board. Figures are cropped from the PDFs on demand; small
// thumbnails are cached on disk (§7.1, §10).

/// One figure as the gallery shows it.
struct GalleryFigure: Identifiable, Hashable {
    let id: String                  // folder|page|label|x — stable across reloads
    let folder: String
    let fig: LibraryFigure
    let citekey: String
    let cite: String                // "Frau et al. 2014"
    let year: String
    let paperTitle: String
    let pdf: URL?
    let haystack: String

    static func == (a: GalleryFigure, b: GalleryFigure) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }

    var pageNumber: Int { fig.page + 1 }
    var link: URL? {
        citekey.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
            .flatMap { URL(string: "nebula://paper/\($0)?page=\(pageNumber)") }
    }
}

@MainActor
final class FigureGallery: ObservableObject {
    static let shared = FigureGallery()

    @Published private(set) var items: [GalleryFigure] = []
    @Published private(set) var loading = false
    @Published var query = ""
    /// Set when opened from a paper; cleared to search the whole library.
    @Published var paperFilter: String?
    @Published var types = Set<String>()
    @Published var instruments = Set<String>()
    @Published var bands = Set<String>()
    @Published var lines = Set<String>()
    @Published var coarse = Set<String>()
    /// Search by meaning (caption embeddings) instead of by words.
    @Published var byMeaning = UserDefaults.standard.bool(forKey: "figureSearchByMeaning") {
        didSet { UserDefaults.standard.set(byMeaning, forKey: "figureSearchByMeaning"); meaning = nil }
    }
    /// Similarities for the last meaning search, by caption hash.
    @Published private(set) var meaning: (query: String, scores: [UInt64: Float])?
    @Published private(set) var meaningBusy = false
    @Published var showTables = false
    @Published var showUnlocated = false
    @Published var selection: String?
    @Published var board: [String] = (UserDefaults.standard.array(forKey: "figureBoard") as? [String]) ?? [] {
        didSet { UserDefaults.standard.set(board, forKey: "figureBoard") }
    }
    @Published var status = ""

    let store = PaperLibraryStore(root: PaperLibraryStore.defaultRoot)
    private var loaded = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: LibraryAdd.changedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.loaded == true { self?.reload() } }
        }
    }

    func loadIfNeeded() { if !loaded { reload() } }

    func reload() {
        loaded = true
        loading = true
        let store = store
        Task.detached(priority: .userInitiated) {
            let all = Self.load(store)
            await MainActor.run { self.items = all; self.loading = false }
        }
    }

    nonisolated static func load(_ store: PaperLibraryStore) -> [GalleryFigure] {
        var out: [GalleryFigure] = []
        for p in store.allPapers() {
            let figs = store.read([LibraryFigure].self, from: store.folder(p.folder).appendingPathComponent("figures.json")) ?? []
            guard !figs.isEmpty else { continue }
            let m = p.meta
            let who = LibraryEntry.creatorLabel(m.bibliographic.creators)
            let cite = [who, m.year].filter { !$0.isEmpty }.joined(separator: " ")
            let pdf = m.pdf.map { store.folder(p.folder).appendingPathComponent($0) }
            let paperHay = [m.citekey, cite, LibraryEntry.plain(m.title), m.tags.joined(separator: " "),
                            m.projects.joined(separator: " ")].joined(separator: " ")
            for f in figs {
                let id = "\(p.folder)|\(f.page)|\(f.label)|\(Int(f.rect.first ?? -1))"
                let hay = [paperHay, f.label, f.caption, (f.types ?? []).joined(separator: " "),
                           (f.instruments ?? []).joined(separator: " "), (f.bands ?? []).joined(separator: " "),
                           (f.lines ?? []).joined(separator: " "), f.coarse ?? "", f.claudeDescription ?? ""].joined(separator: " ").lowercased()
                out.append(GalleryFigure(id: id, folder: p.folder, fig: f, citekey: m.citekey,
                                         cite: cite.isEmpty ? m.citekey : cite, year: m.year,
                                         paperTitle: LibraryEntry.plain(m.title), pdf: pdf, haystack: hay))
            }
        }
        // Newest papers first, then in page order.
        return out.sorted { a, b in a.year != b.year ? a.year > b.year : (a.folder, a.fig.page) < (b.folder, b.fig.page) }
    }

    // MARK: filtering

    var base: [GalleryFigure] {
        items.filter { g in
            (paperFilter == nil || g.folder == paperFilter)
                && (showTables || !g.fig.isTable)
                && (showUnlocated || g.fig.located)
        }
    }

    var shown: [GalleryFigure] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let useMeaning = byMeaning && !words.isEmpty && meaning?.query == query
        let scores = meaning?.scores ?? [:]
        func score(_ g: GalleryFigure) -> Float { scores[FigureEmbeddings.hash(FigureEmbeddings.text(g.fig))] ?? 0 }
        let filtered = base.filter { g in
            (useMeaning ? score(g) >= 0.5 : words.allSatisfy { g.haystack.contains($0) })
                && (coarse.isEmpty || coarse.contains(g.fig.coarse ?? ""))
                && (types.isEmpty || !types.isDisjoint(with: g.fig.types ?? []))
                && (instruments.isEmpty || !instruments.isDisjoint(with: g.fig.instruments ?? []))
                && (bands.isEmpty || !bands.isDisjoint(with: g.fig.bands ?? []))
                && (lines.isEmpty || !lines.isDisjoint(with: g.fig.lines ?? []))
        }
        return useMeaning ? Array(filtered.sorted { score($0) > score($1) }.prefix(200)) : filtered
    }

    /// Return in the search field with "by meaning" on: embeds what the
    /// library's captions still lack (once), then ranks by similarity.
    func runMeaningSearch() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard byMeaning, !q.isEmpty, !meaningBusy else { return }
        meaningBusy = true
        let figs = items.map(\.fig)
        let missing = FigureEmbeddings.shared.missing(figs)
        status = missing > 0 ? String(format: LZ("第一次：替 %d 個圖說建立語意索引…"), missing) : ""
        Task.detached(priority: .userInitiated) {
            do {
                try FigureEmbeddings.shared.update(figs)
                let s = try FigureEmbeddings.shared.scores(query: q)
                await MainActor.run { self.meaning = (q, s); self.meaningBusy = false; self.status = "" }
            } catch {
                await MainActor.run {
                    self.meaningBusy = false
                    self.status = LZ("需要 Ollama 和 nomic-embed-text 才能依意思搜尋")
                }
            }
        }
    }

    /// Values of one tag field with how many figures (of `base`) have each.
    func counts(_ key: KeyPath<LibraryFigure, [String]?>, limit: Int = 40) -> [(String, Int)] {
        var c: [String: Int] = [:]
        for g in base { for v in g.fig[keyPath: key] ?? [] { c[v, default: 0] += 1 } }
        return c.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit).map { ($0.key, $0.value) }
    }

    var hasFilters: Bool { !types.isEmpty || !instruments.isEmpty || !bands.isEmpty || !lines.isEmpty || !coarse.isEmpty || !query.isEmpty }
    func clearFilters() { types = []; instruments = []; bands = []; lines = []; coarse = []; query = "" }

    /// Classes from the vision model with counts.
    func coarseCounts() -> [(String, Int)] {
        var c: [String: Int] = [:]
        for g in base { if let v = g.fig.coarse { c[v, default: 0] += 1 } }
        return FigureVision.classes.compactMap { k in c[k].map { (k, $0) } }
    }

    // MARK: Claude

    /// Asks Claude in the notes window's chat to look at these figures (it
    /// sees them through library_figure) and save what it finds.
    func askClaude(_ figs: [GalleryFigure], question: String? = nil) {
        guard !figs.isEmpty else { return }
        let list = figs.map { "- [@\($0.citekey)] \($0.fig.label) (p. \($0.pageNumber))" }.joined(separator: "\n")
        let ask: String
        if figs.count == 1 {
            ask = question ?? "Look at this figure with library_figure and explain what it shows: the axes or coordinates, what is plotted, and the main result. Then save a 2–3 sentence description with library_figure_note."
        } else {
            ask = question ?? "Look at each of these figures with library_figure and compare them: what each shows, how the data, resolution and results differ, and what they say together. Cite each as [@citekey]. Save a 2–3 sentence description of each with library_figure_note."
        }
        NotificationCenter.default.post(name: .noteproAskClaude, object: nil,
                                        userInfo: ["prompt": "\(ask)\n\n\(list)"])
    }

    // MARK: fixing a figure in the reader

    /// Opens the reader at the figure's page, ready to drag its region.
    func locateInReader(_ g: GalleryFigure) {
        ReaderSession.shared.figureToMark = .init(folder: g.folder, label: g.fig.label, caption: g.fig.caption)
        open(g)
    }

    func figure(_ id: String?) -> GalleryFigure? { id.flatMap { i in items.first { $0.id == i } } }
    var boardFigures: [GalleryFigure] { board.compactMap { figure($0) } }

    // MARK: actions

    func open(_ g: GalleryFigure) {
        guard let url = g.link else { return }
        AppWindows.go(.paper(url))
    }

    /// The figure as a one-page PDF (vector, or the paper's own bitmap).
    nonisolated static func pdfData(_ g: GalleryFigure) -> Data? {
        guard g.fig.located, let url = g.pdf, let doc = PDFDocument(url: url), let page = doc.page(at: g.fig.page) else { return nil }
        return FigureClipboard.croppedPDF(page: page, rect: ReaderAnnotations.rect(g.fig.rect))
    }

    static func fileName(_ g: GalleryFigure) -> String {
        "\(g.citekey)-\(g.fig.label.replacingOccurrences(of: " ", with: ""))"
    }

    func copyPDF(_ g: GalleryFigure) {
        guard let data = Self.pdfData(g), FigureClipboard.copy(data, name: Self.fileName(g)) else {
            status = LZ("這張圖還沒有框出位置，沒辦法複製"); return
        }
        status = LZ("已複製 PDF，可直接貼進 Keynote")
    }

    /// The figure as a PNG with its white background made transparent.
    func copyCutout(_ g: GalleryFigure) {
        guard g.fig.located else { status = LZ("這張圖還沒有框出位置，沒辦法複製"); return }
        status = LZ("去背中…")
        let store = store, name = Self.fileName(g) + "-transparent"
        Task.detached(priority: .userInitiated) {
            let img = OverlayModel.cutout(g, store: store)
            await MainActor.run {
                self.status = img.map { OverlayClipboard.copyPNG($0, name: name) } == true
                    ? LZ("已複製透明 PNG，可直接貼進 Keynote") : LZ("這張圖畫不出來")
            }
        }
    }

    /// Figures into the overlay window, each as a layer.
    func overlay(_ figs: [GalleryFigure]) {
        let ok = figs.filter(\.fig.located)
        guard !ok.isEmpty else { status = LZ("這張圖還沒有框出位置，沒辦法疊圖"); return }
        ok.forEach { OverlayModel.shared.add($0) }
        AppWindows.openWindow?(id: "overlay")
        NSApp.activate(ignoringOtherApps: true)
    }

    func copyCitation(_ g: GalleryFigure) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(g.cite), \(g.fig.label)", forType: .string)
        status = LZ("已複製出處")
    }

    func toggleBoard(_ g: GalleryFigure) {
        if let i = board.firstIndex(of: g.id) { board.remove(at: i) } else { board.append(g.id) }
    }

    /// A detection that is wrong: removed from the paper's figures.json.
    func delete(_ g: GalleryFigure) {
        let url = store.folder(g.folder).appendingPathComponent("figures.json")
        var figs = store.read([LibraryFigure].self, from: url) ?? []
        figs.removeAll { $0 == g.fig }
        try? store.write(figs, to: url)
        board.removeAll { $0 == g.id }
        items.removeAll { $0.id == g.id }
        if selection == g.id { selection = nil }
        status = LZ("已從圖庫移除")
    }

    /// The board as a note in the vault: each figure (PNG for the preview,
    /// PDF beside it for LaTeX), its caption, citation and a page link.
    func saveBoard(vault root: URL?) -> URL? {
        guard let root else { status = LZ("請先開啟資料夾"); return nil }
        let figs = boardFigures
        guard !figs.isEmpty else { return nil }
        let folder = (UserDefaults.standard.string(forKey: "attachmentFolder") ?? "Assets").trimmingCharacters(in: .whitespaces)
        let assets = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let day = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; return f.string(from: Date()) }()
        var md = "---\ntype: figure-comparison\ncreated: \(day.prefix(10))\n---\n\n# Figure comparison\n\n"
        for g in figs {
            md += "## \(g.cite), \(g.fig.label) (p. \(g.pageNumber))\n\n"
            if let data = Self.pdfData(g) {
                let base = Self.fileName(g)
                try? data.write(to: assets.appendingPathComponent("\(base).pdf"))
                if let png = Self.png(fromPDF: data) { try? png.write(to: assets.appendingPathComponent("\(base).png")) }
                md += "![[\(base).png]]\n\n"
            }
            if !g.fig.caption.isEmpty { md += "*\(g.fig.caption)*\n\n" }
            md += "[@\(g.citekey)]"
            if let l = g.link { md += " · [p. \(g.pageNumber)](\(l.absoluteString))" }
            md += "\n\n"
        }
        var url = root.appendingPathComponent("Figure comparison \(day).md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = root.appendingPathComponent("Figure comparison \(day) \(n).md"); n += 1 }
        do { try md.write(to: url, atomically: true, encoding: .utf8) } catch { status = error.localizedDescription; return nil }
        status = "\(LZ("已存成筆記")) \(url.lastPathComponent)"
        return url
    }

    nonisolated static func png(fromPDF data: Data, scale: CGFloat = 2) -> Data? {
        guard let page = PDFDocument(data: data)?.page(at: 0) else { return nil }
        let b = page.bounds(for: .cropBox)
        let img = page.thumbnail(of: CGSize(width: b.width * scale, height: b.height * scale), for: .cropBox)
        guard let t = img.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:])
    }
}

// MARK: - Thumbnails

/// Small images of figures, rendered from the PDF on a low-priority queue
/// and kept on disk (`~/Library/Caches/Nebula/figures`, safe to delete).
/// Only a few PDFs stay open (§10).
final class FigureThumbnails: @unchecked Sendable {
    static let shared = FigureThumbnails()
    static let width: CGFloat = 360

    private let memory = NSCache<NSString, NSImage>()
    private let queue: OperationQueue = {
        let q = OperationQueue(); q.maxConcurrentOperationCount = 2; q.qualityOfService = .utility; return q
    }()
    private let lock = NSLock()
    private var docs: [URL: PDFDocument] = [:]
    private var docOrder: [URL] = []
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Nebula/figures", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    init() { memory.countLimit = 400 }

    private func key(_ g: GalleryFigure) -> String {
        let mtime = g.pdf.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }?
            .timeIntervalSince1970 ?? 0
        let raw = "\(g.pdf?.path ?? "")|\(Int(mtime))|\(g.fig.page)|\(g.fig.rect.map { String(Int($0)) }.joined(separator: ","))"
        var h: UInt64 = 1469598103934665603
        for b in raw.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 16)
    }

    func cached(_ g: GalleryFigure) -> NSImage? { memory.object(forKey: key(g) as NSString) }

    /// Calls back on the main thread; the returned operation can be cancelled.
    @discardableResult
    func image(_ g: GalleryFigure, done: @escaping (NSImage?) -> Void) -> Operation? {
        let k = key(g)
        if let m = memory.object(forKey: k as NSString) { done(m); return nil }
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            guard let self, op?.isCancelled == false else { return }
            let file = self.dir.appendingPathComponent("\(k).png")
            var img = NSImage(contentsOf: file)
            if img == nil, let rendered = self.render(g) {
                img = rendered
                if let t = rendered.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: file)
                }
            }
            if let img { self.memory.setObject(img, forKey: k as NSString) }
            DispatchQueue.main.async { if op?.isCancelled == false { done(img) } }
        }
        queue.addOperation(op)
        return op
    }

    private func document(_ url: URL) -> PDFDocument? {
        lock.lock(); defer { lock.unlock() }
        if let d = docs[url] { return d }
        guard let d = PDFDocument(url: url) else { return nil }
        docs[url] = d; docOrder.append(url)
        if docOrder.count > 3 { docs[docOrder.removeFirst()] = nil }
        return d
    }

    private func render(_ g: GalleryFigure) -> NSImage? {
        guard g.fig.located, let url = g.pdf, let doc = document(url), let page = doc.page(at: g.fig.page) else { return nil }
        let r = ReaderAnnotations.rect(g.fig.rect)
        guard r.width > 4, r.height > 4 else { return nil }
        let scale = min(3, Self.width / r.width)
        let size = NSSize(width: r.width * scale, height: r.height * scale)
        let img = NSImage(size: size)
        img.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: scale, y: scale)
            ctx.translateBy(x: -r.minX, y: -r.minY)
            lock.lock()
            page.draw(with: .cropBox, to: ctx)
            lock.unlock()
        }
        img.unlockFocus()
        return img
    }
}

// MARK: - Views

struct FigureThumb: View {
    let figure: GalleryFigure
    @State private var image: NSImage?
    @State private var op: Operation?

    var body: some View {
        ZStack {
            Rectangle().fill(Color.white)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else if figure.fig.located {
                ProgressView().controlSize(.small)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "viewfinder").font(.title2)
                    Text(LZ("沒有框出位置")).font(.caption)
                }
                .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            image = FigureThumbnails.shared.cached(figure)
            if image == nil, figure.fig.located {
                op = FigureThumbnails.shared.image(figure) { image = $0 }
            }
        }
        .onDisappear { op?.cancel(); op = nil }
    }
}

struct FigureGalleryView: View {
    @ObservedObject var gallery = FigureGallery.shared
    @EnvironmentObject var vault: VaultModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        HSplitView {
            filters.sidePane("galleryFilters", min: 180, ideal: 220, max: 480)
            VStack(spacing: 0) {
                header
                Divider()
                grid
            }
            .frame(minWidth: 420)
            side.sidePane("gallerySide", min: 260, ideal: 340, max: 700)
        }
        .frame(minWidth: 960, minHeight: 600)
        .onAppear { gallery.loadIfNeeded(); searchFocused = true }
    }

    // MARK: left: filters

    private var filters: some View {
        List {
            Section {
                Toggle(LZ("包含表格"), isOn: $gallery.showTables)
                Toggle(LZ("包含沒框出位置的圖"), isOn: $gallery.showUnlocated)
            }
            let coarse = gallery.coarseCounts()
            if !coarse.isEmpty {
                Section(LZ("影像模型分類")) {
                    ForEach(coarse, id: \.0) { value, n in
                        facetRow(value, n, gallery.coarse.contains(value)) {
                            if gallery.coarse.contains(value) { gallery.coarse.remove(value) } else { gallery.coarse.insert(value) }
                        }
                    }
                }
            }
            facet(LZ("類型"), \.types, $gallery.types)
            facet(LZ("儀器"), \.instruments, $gallery.instruments)
            facet(LZ("波段"), \.bands, $gallery.bands)
            facet(LZ("譜線"), \.lines, $gallery.lines)
        }
        .listStyle(.sidebar)
    }

    private func facetRow(_ value: String, _ n: Int, _ on: Bool, _ toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.accentColor : Color.secondary)
                Text(value).lineLimit(1)
                Spacer()
                Text("\(n)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .buttonStyle(.plain)
    }

    private func facet(_ title: String, _ key: KeyPath<LibraryFigure, [String]?>, _ chosen: Binding<Set<String>>) -> some View {
        Section(title) {
            ForEach(gallery.counts(key), id: \.0) { value, n in
                Button {
                    if chosen.wrappedValue.contains(value) { chosen.wrappedValue.remove(value) } else { chosen.wrappedValue.insert(value) }
                } label: {
                    HStack {
                        Image(systemName: chosen.wrappedValue.contains(value) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen.wrappedValue.contains(value) ? Color.accentColor : Color.secondary)
                        Text(value).lineLimit(1)
                        Spacer()
                        Text("\(n)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: middle: search and grid

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(gallery.byMeaning ? LZ("依意思搜尋圖說（按 Return）") : LZ("搜尋圖說、論文、儀器、譜線…"), text: $gallery.query)
                    .textFieldStyle(.plain).focused($searchFocused)
                    .onSubmit { gallery.runMeaningSearch() }
                if gallery.meaningBusy { ProgressView().controlSize(.small) }
                if !gallery.query.isEmpty {
                    Button { gallery.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            if let p = gallery.paperFilter {
                let label = gallery.items.first { $0.folder == p }?.cite ?? p
                Button { gallery.paperFilter = nil } label: {
                    Label(label, systemImage: "xmark").labelStyle(.titleAndIcon)
                }
                .help(LZ("只看這篇論文的圖；按一下看整個論文庫"))
            }
            Toggle(LZ("依意思"), isOn: $gallery.byMeaning)
                .toggleStyle(.button)
                .help(LZ("用語意搜尋圖說（本機 nomic-embed-text），按 Return 執行"))
            if gallery.hasFilters { Button(LZ("清除篩選")) { gallery.clearFilters() } }
            Text("\(gallery.shown.count) \(LZ("張"))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if gallery.loading { ProgressView().controlSize(.small) }
            Button { gallery.reload() } label: { Image(systemName: "arrow.clockwise") }.help(LZ("重新讀取"))
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 12)], spacing: 14) {
                ForEach(gallery.shown) { g in cell(g) }
            }
            .padding(12)
        }
        .overlay {
            if !gallery.loading && gallery.shown.isEmpty {
                Text(gallery.items.isEmpty ? LZ("還沒有圖：執行 Nebula --library-figures --apply") : LZ("沒有符合的圖"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func cell(_ g: GalleryFigure) -> some View {
        let selected = gallery.selection == g.id
        let onBoard = gallery.board.contains(g.id)
        return VStack(alignment: .leading, spacing: 4) {
            FigureThumb(figure: g)
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(alignment: .topTrailing) {
                    if onBoard { Image(systemName: "square.grid.2x2.fill").padding(4).foregroundStyle(Color.accentColor) }
                }
            Text("\(g.cite) · \(g.fig.label)").font(.caption).bold().lineLimit(1)
            Text(g.fig.caption).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }
        .padding(6)
        .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { gallery.open(g) }
        .onTapGesture { gallery.selection = g.id }
        .onDrag { dragProvider(g) }
        .contextMenu { menu(g) }
    }

    @ViewBuilder private func menu(_ g: GalleryFigure) -> some View {
        Button(LZ("在閱讀器打開這一頁")) { gallery.open(g) }
        Button(LZ("複製 PDF（給 Keynote）")) { gallery.copyPDF(g) }.disabled(!g.fig.located)
        Button(LZ("複製去背 PNG（白底變透明）")) { gallery.copyCutout(g) }.disabled(!g.fig.located)
        Button(LZ("疊圖／去背…")) { gallery.overlay([g]) }.disabled(!g.fig.located)
        Button(LZ("複製出處")) { gallery.copyCitation(g) }
        Button(gallery.board.contains(g.id) ? LZ("從比較板移除") : LZ("加到比較板")) { gallery.toggleBoard(g) }
        Button(LZ("只看這篇論文的圖")) { gallery.paperFilter = g.folder }
        Button(LZ("問 Claude 這張圖")) { gallery.askClaude([g]) }
        Button(LZ("釘成浮動視窗")) { FigurePins.pin(folder: g.folder, figure: g.fig, cite: g.cite) }.disabled(!g.fig.located)
        Button(g.fig.located ? LZ("在閱讀器重新框這張圖") : LZ("在閱讀器框出這張圖")) { gallery.locateInReader(g) }
        Divider()
        Button(LZ("這不是圖（刪除）"), role: .destructive) { gallery.delete(g) }
    }

    /// Dragging a figure out gives Keynote (or Finder) its one-page PDF,
    /// and a note the image with its source (FigureDrag).
    private func dragProvider(_ g: GalleryFigure) -> NSItemProvider {
        guard let data = FigureGallery.pdfData(g), let file = FigureClipboard.tempFile(data, name: FigureGallery.fileName(g)) else {
            return NSItemProvider()
        }
        return FigureDrag.provider(file: file, .init(citekey: g.citekey, label: g.fig.label, page: g.fig.page))
    }

    // MARK: right: detail and compare board

    private var side: some View {
        VSplitView {
            detail.frame(minHeight: 220)
            boardView.frame(minHeight: 180)
        }
    }

    @ViewBuilder private var detail: some View {
        if let g = gallery.figure(gallery.selection) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    FigureThumb(figure: g).frame(maxWidth: .infinity, minHeight: 180, maxHeight: 280)
                    Text("\(g.cite) · \(g.fig.label) · p. \(g.pageNumber)").font(.headline)
                    Text(g.paperTitle).font(.caption).foregroundStyle(.secondary)
                    if !g.fig.caption.isEmpty { Text(g.fig.caption).font(.callout).textSelection(.enabled) }
                    tagRow(LZ("類型"), g.fig.types)
                    tagRow(LZ("儀器"), g.fig.instruments)
                    tagRow(LZ("波段"), g.fig.bands)
                    tagRow(LZ("譜線"), g.fig.lines)
                    tagRow(LZ("分類"), g.fig.coarse.map { [$0] })
                    if let d = g.fig.claudeDescription {
                        Text("Claude: \(d)").font(.callout).padding(6)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button(LZ("打開")) { gallery.open(g) }.keyboardShortcut(.defaultAction)
                        Button(LZ("複製 PDF")) { gallery.copyPDF(g) }.disabled(!g.fig.located)
                        Button(gallery.board.contains(g.id) ? LZ("移出比較板") : LZ("加到比較板")) { gallery.toggleBoard(g) }
                    }
                    HStack {
                        Button(LZ("疊圖／去背")) { gallery.overlay([g]) }.disabled(!g.fig.located)
                        Button(LZ("問 Claude")) { gallery.askClaude([g]) }
                        Button(LZ("釘選")) { FigurePins.pin(folder: g.folder, figure: g.fig, cite: g.cite) }.disabled(!g.fig.located)
                        Button(g.fig.located ? LZ("重新框") : LZ("在閱讀器框出")) { gallery.locateInReader(g) }
                    }
                    if !gallery.status.isEmpty { Text(gallery.status).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(12)
            }
        } else {
            Text(LZ("選一張圖看細節；雙擊在閱讀器打開，拖到 Keynote 就是 PDF"))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func tagRow(_ title: String, _ values: [String]?) -> some View {
        if let v = values, !v.isEmpty {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.caption).foregroundStyle(.secondary).frame(width: 36, alignment: .leading)
                Text(v.joined(separator: " · ")).font(.caption)
            }
        }
    }

    private var boardView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(LZ("比較板")).font(.headline)
                Text("\(gallery.board.count)").foregroundStyle(.secondary)
                Spacer()
                Button(LZ("疊圖")) { gallery.overlay(gallery.boardFigures) }
                    .disabled(gallery.board.isEmpty)
                    .help(LZ("把比較板上的圖疊在一起，去背、對齊後匯出"))
                Button(LZ("請 Claude 比較")) { gallery.askClaude(gallery.boardFigures) }
                    .disabled(gallery.board.count < 2)
                Button(LZ("存成筆記")) {
                    if let url = gallery.saveBoard(vault: vault.rootURL) {
                        vault.refresh()
                        NotificationCenter.default.post(name: .noteproOpenFileURL, object: nil, userInfo: ["url": url])
                    }
                }
                .disabled(gallery.board.isEmpty)
                Button(LZ("清空")) { gallery.board = [] }.disabled(gallery.board.isEmpty)
            }
            if gallery.board.isEmpty {
                Text(LZ("右鍵「加到比較板」，把不同論文的圖放在一起比"))
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], spacing: 8) {
                        ForEach(gallery.boardFigures) { g in
                            VStack(alignment: .leading, spacing: 2) {
                                FigureThumb(figure: g).frame(height: 110)
                                Text("\(g.cite), \(g.fig.label)").font(.caption2).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { gallery.selection = g.id }
                            .onDrag { dragProvider(g) }
                            .contextMenu {
                                Button(LZ("疊圖／去背…")) { gallery.overlay([g]) }.disabled(!g.fig.located)
                                Button(LZ("從比較板移除")) { gallery.toggleBoard(g) }
                                Button(LZ("在閱讀器打開這一頁")) { gallery.open(g) }
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
    }
}

extension Notification.Name {
    /// Open this file (userInfo["url"]) in the notes window.
    static let noteproOpenFileURL = Notification.Name("NoteproOpenFileURL")
    /// Send this prompt (userInfo["prompt"]) to the notes window's Claude.
    static let noteproAskClaude = Notification.Name("NoteproAskClaude")
}
