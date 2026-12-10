import SwiftUI
import PDFKit
import AppKit
import Combine

/// Drives the reader window's one PDFView: attaches the active tab's
/// document, remembers positions, find, annotations, capture, keys, and the
/// chat about the open paper.
@MainActor
final class ReaderController: ObservableObject {
    let session = ReaderSession.shared
    weak var pdfView: ReaderPDFView? { didSet { if pdfView != nil { attach() } } }
    weak var vault: VaultModel?

    enum SidebarMode: String, CaseIterable { case thumbnails, outline, annotations }

    @Published var sidebar: SidebarMode = .annotations
    @Published var showSidebar = true
    @Published var highlightHex = UserDefaults.standard.string(forKey: "readerHighlight") ?? "#ffd400" {
        didSet { UserDefaults.standard.set(highlightHex, forKey: "readerHighlight") }
    }
    @Published var noteMode = false {
        didSet { if noteMode { penMode = false; captureMode = false; keepMode = false; markMode = false } }
    }
    @Published var captureMode = false {
        didSet { if captureMode { penMode = false; noteMode = false; keepMode = false; markMode = false } }
    }
    /// Drawing ink with the pen (PAPER-LIBRARY.md §6.1).
    @Published var penMode = false {
        didSet { if penMode { noteMode = false; captureMode = false; keepMode = false; markMode = false } }
    }
    @Published var penWidth = UserDefaults.standard.object(forKey: "readerPenWidth") as? Double ?? 1.5 {
        didSet { UserDefaults.standard.set(penWidth, forKey: "readerPenWidth") }
    }
    /// Dragging out a region to keep in colour in dark mode.
    @Published var keepMode = false {
        didSet { if keepMode { penMode = false; noteMode = false; captureMode = false; markMode = false } }
    }
    /// Dragging out a figure's region (a missed figure, or a better crop).
    @Published var markMode = false {
        didSet {
            if markMode { penMode = false; noteMode = false; captureMode = false; keepMode = false }
            else { session.figureToMark = nil }
        }
    }
    /// A second view of the same paper (two places at once).
    @Published var split = false {
        didSet { if !split { secondView = nil } }
    }
    weak var secondView: ReaderPDFView? { didSet { attachSecond() } }
    @Published var dark = ReaderPage.dark
    @Published var twoUp = false
    @Published var status = ""
    @Published var rows: [ReaderAnnotations.Row] = []
    @Published var outline: [OutlineRow] = []
    /// Bumped to put the cursor in the library tab's search field (⌘T).
    @Published var focusLibrarySearch = 0
    // The library tab's view state, kept here so it survives switching to a
    // paper and back.
    @Published var librarySource: LibrarySource? = .all {
        didSet {
            guard librarySource != oldValue else { return }
            librarySelection = []; libraryFileSelection = []
            // Recently Opened lists the latest first.
            if librarySource == .recent { librarySort = [KeyPathComparator(\LibraryEntry.lastOpened, order: .reverse)] }
        }
    }
    @Published var libraryQuery = ""
    @Published var librarySelection = Set<String>()
    @Published var libraryFileSelection = Set<String>()
    @Published var librarySort = [KeyPathComparator(\LibraryEntry.added, order: .reverse)]
    @Published var showChat = UserDefaults.standard.bool(forKey: "readerShowChat") {
        didSet { UserDefaults.standard.set(showChat, forKey: "readerShowChat"); if showChat { bindChat() } }
    }

    /// The reader's own conversation, bound to the active library paper. It
    /// starts a CLI only when a message is sent (PAPER-LIBRARY.md §10).
    let chat = ChatController()

    // Find
    @Published var findQuery = ""
    @Published private(set) var findResults: [PDFSelection] = []
    @Published private(set) var findIndex = 0

    struct OutlineRow: Identifiable { let id = UUID(); let label: String; let depth: Int; let page: Int }

    private var attachedID: UUID?
    /// The tab whose saved position is still being restored (see attach).
    private var restoringID: UUID?
    private var bag = Set<AnyCancellable>()
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private weak var window: NSWindow?
    private var saveTimer: Timer?

    init() {
        session.$generation.dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.attach() }.store(in: &bag)
        // Going to the library tab keeps the paper attached (hidden), so
        // coming back is instant; its position and annotations are saved now.
        session.$showLibrary.removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] on in
                guard let self else { return }
                if on {
                    self.detachCurrent()
                    self.session.library.reload()   // last opened, pages, annotation counts
                    self.window?.makeFirstResponder(nil)
                    self.showTitle(nil)
                } else if let t = self.session.active {
                    self.showTitle(t)
                }
            }.store(in: &bag)
        session.$pendingGoto.compactMap { $0 }.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyPendingGoto() }.store(in: &bag)
        chat.readerState = { [weak self] in
            guard let self, let pv = self.pdfView, let doc = pv.document, let page = pv.currentPage else { return (0, "") }
            let sel = pv.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (doc.index(for: page) + 1, String(sel.prefix(4000)))
        }
        chat.onPaperLink = { [weak self] url in self?.session.openLink(url) }
        chat.onToNote = { [weak self] text in
            let key = self?.session.active?.folder.flatMap { self?.session.store.meta(folder: $0)?.citekey } ?? ""
            NotificationCenter.default.post(name: .noteproInsertIntoNote, object: nil,
                                            userInfo: ["text": "\n\(text)\(key.isEmpty ? "" : " [@\(key)]")\n"])
            self?.status = LZ("已送進筆記")
        }
        chat.onTurnEnd = { [weak self] in self?.loadSuggestions() }
        session.$figureToMark.compactMap { $0 }.receive(on: RunLoop.main)
            .sink { [weak self] m in
                self?.markMode = true
                self?.status = String(format: LZ("框出 %@：在頁面上拖一個框"), m.label)
            }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.detachCurrent(); self?.session.saveAll() }.store(in: &bag)
    }

    deinit {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
    }

    // MARK: attach / detach

    func attach() {
        guard let pv = pdfView else { return }
        if attachedID == session.activeID, pv.document != nil { return }
        detachCurrent()
        guard let id = session.activeID, let doc = session.document(for: id),
              let tab = session.active else {
            pv.document = nil; attachedID = nil; rows = []; outline = []; return
        }
        attachedID = id
        // Until the saved page is back, the view reports page 1: that is not
        // the reader's position, and must not mark the paper opened.
        restoringID = id
        pv.document = doc
        pv.displayMode = twoUp ? .twoUpContinuous : .singlePageContinuous
        let pos = tab.position
        if pos.scale > 0 { pv.autoScales = false; pv.scaleFactor = pos.scale } else { pv.autoScales = true }
        if let page = doc.page(at: min(pos.page, max(doc.pageCount - 1, 0))) {
            let point = (pos.x == 0 && pos.y == 0) ? CGPoint(x: 0, y: page.bounds(for: .cropBox).maxY)
                                                   : CGPoint(x: pos.x, y: pos.y)
            DispatchQueue.main.async { [weak self] in
                pv.go(to: PDFDestination(page: page, at: point))
                DispatchQueue.main.async { if self?.restoringID == id { self?.restoringID = nil } }
            }
        } else {
            restoringID = nil
        }
        clearFind()
        loadSuggestions()
        refreshRows()
        outline = Self.flatten(doc.outlineRoot, depth: 0, doc: doc)
        if showChat { bindChat() }
        attachSecond()
        applyPendingGoto()
        status = tab.folder.map { "Library: \($0)" } ?? tab.url.lastPathComponent
        if !session.showLibrary { showTitle(tab) }
    }

    /// The window's title bar: authors and year ("Frau et al. 2014"), the
    /// paper's title underneath.
    func showTitle(_ tab: ReaderTab?) {
        guard let window else { return }
        guard let tab else { window.title = LZ("論文庫"); window.subtitle = ""; return }
        if tab.folder != nil {
            window.title = session.label(tab)
            window.subtitle = session.paperTitle(tab) ?? ""
        } else {
            window.title = tab.title; window.subtitle = ""
        }
    }

    /// Store the outgoing tab's position and annotations.
    func detachCurrent() {
        guard let id = attachedID, id != restoringID, let pv = pdfView, let doc = pv.document,
              let tab = session.tabs.first(where: { $0.id == id }) else { return }
        session.updatePosition(id, currentPosition(pv))
        session.saveAnnotations(tab: tab, document: doc)
    }

    func currentPosition(_ pv: PDFView) -> ReaderPosition {
        guard let dest = pv.currentDestination, let page = dest.page, let doc = pv.document else { return ReaderPosition() }
        return ReaderPosition(page: doc.index(for: page), x: Double(dest.point.x), y: Double(dest.point.y),
                              scale: pv.autoScales ? 0 : Double(pv.scaleFactor))
    }

    /// Called as the user scrolls: keep the position, cheaply.
    func pageChanged() {
        guard let id = attachedID, id != restoringID, let pv = pdfView else { return }
        session.updatePosition(id, currentPosition(pv))
    }

    // MARK: chat

    /// Point the chat at the active tab's paper (library papers only).
    func bindChat() {
        guard let tab = session.active, let f = tab.folder, let m = session.store.meta(folder: f) else {
            chat.setPaper(nil); return
        }
        chat.setPaper(.init(folder: session.store.folder(f), citekey: m.citekey, title: m.title))
    }

    var chatAvailable: Bool { session.active?.folder != nil }

    func briefMe() {
        showChat = true
        chat.submit(LZ("導讀這篇：三行摘要、最重要的 2–3 張圖（附頁碼連結），以及它和我其他論文的關係（如果找得到）。"))
    }

    func suggestHighlights(wholePaper: Bool) {
        showChat = true
        let page = (pdfView?.currentPage).flatMap { p in pdfView?.document?.index(for: p) }.map { $0 + 1 } ?? 1
        let scope = wholePaper ? LZ("整篇論文") : String(format: LZ("第 %d 頁"), page)
        chat.submit(String(format: LZ("幫我建議重點，範圍：%@。類別：Result、Numbers、Data & Method、Caveat、Relevant to me。用 reader_suggest_highlights，最多 8 個，理由用英文。"), scope))
    }

    // MARK: going to a place

    func applyPendingGoto() {
        guard let g = session.pendingGoto, g.tab == session.activeID, attachedID == g.tab,
              let pv = pdfView, let doc = pv.document, let page = doc.page(at: g.page) else { return }
        session.pendingGoto = nil
        if let q = g.quote, let rects = ReaderMCPTools.locate(q, on: page, in: doc), let r = rects.first {
            let sel = doc.findString(q, withOptions: .caseInsensitive).first { $0.pages.contains(page) }
            pv.go(to: PDFDestination(page: page, at: CGPoint(x: r[0], y: r[3] + 60)))
            if let sel { pv.setCurrentSelection(sel, animate: true) }
        } else {
            pv.go(to: page)
        }
    }

    // MARK: suggested highlights (from Claude)

    private var suggestionsURL: URL? {
        session.active?.folder.map { session.store.folder($0).appendingPathComponent("suggestions.json") }
    }

    /// Show suggestions.json as pending, dashed highlights (ids "s:…").
    func loadSuggestions() {
        guard let url = suggestionsURL, let doc = pdfView?.document else { return }
        let sugg = session.store.read([LibraryAnnotation].self, from: url) ?? []
        var shown = Set<String>()
        for i in 0..<doc.pageCount {
            for p in doc.page(at: i)?.annotations ?? [] {
                if let id = p.value(forAnnotationKey: ReaderAnnotations.idKey) as? String, id.hasPrefix("s:") { shown.insert(id) }
            }
        }
        for s in sugg where !shown.contains(s.id) { ReaderAnnotations.add(s, to: doc) }
        if sugg.contains(where: { !shown.contains($0.id) }) {
            sidebar = .annotations; showSidebar = true
            status = String(format: LZ("Claude 建議了 %d 個重點，請逐一確認"), sugg.count)
        }
        refreshRows()
    }

    func acceptSuggestion(_ id: String) {
        guard let doc = pdfView?.document else { return }
        let newID = "c:" + id.dropFirst(2)
        for (_, p) in ReaderAnnotations.parts(id: id, in: doc) {
            p.setValue(newID, forAnnotationKey: ReaderAnnotations.idKey)
            p.border = nil                                  // no longer dashed: accepted
        }
        ReaderAnnotations.markDirty(doc)
        session.saveActive()        // keeps Claude's exact quote and reason
        dropSuggestion(id)
        refreshRows()
    }

    func rejectSuggestion(_ id: String) {
        guard let doc = pdfView?.document else { return }
        for (page, p) in ReaderAnnotations.parts(id: id, in: doc) { page.removeAnnotation(p) }
        dropSuggestion(id)
        refreshRows()
    }

    private func dropSuggestion(_ id: String) {
        guard let url = suggestionsURL else { return }
        let rest = (session.store.read([LibraryAnnotation].self, from: url) ?? []).filter { $0.id != id }
        try? session.store.write(rest, to: url)
    }

    // MARK: annotations

    func annotationsChanged() {
        refreshRows()
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in self?.session.saveActive() }
    }

    func refreshRows() {
        rows = pdfView?.document.map(ReaderAnnotations.rows) ?? []
    }

    func highlight() {
        guard let pv = activeView else { return }
        if ReaderAnnotations.highlightSelection(in: pv, hex: highlightHex) { annotationsChanged() }
        else { status = LZ("先選取文字再標記") }
    }

    func setComment(_ c: String, id: String) {
        guard let d = pdfView?.document else { return }
        ReaderAnnotations.setComment(c, id: id, in: d); annotationsChanged()
    }

    func setColor(_ hex: String, id: String) {
        guard let d = pdfView?.document else { return }
        ReaderAnnotations.setColor(hex, id: id, in: d); annotationsChanged()
    }

    func delete(id: String) {
        guard let d = pdfView?.document else { return }
        ReaderAnnotations.remove(id: id, in: d); annotationsChanged()
    }

    func jump(toAnnotation id: String) {
        guard let pv = pdfView, let d = pv.document,
              let (page, a) = ReaderAnnotations.parts(id: id, in: d).first else { return }
        pv.go(to: PDFDestination(page: page, at: CGPoint(x: a.bounds.minX, y: a.bounds.maxY + 40)))
    }

    func jump(toPage i: Int) {
        guard let pv = pdfView, let page = pv.document?.page(at: i) else { return }
        pv.go(to: page)
    }

    /// The second view shows the same document, starting where the first is.
    func attachSecond() {
        guard let v = secondView else { return }
        let doc = pdfView?.document
        guard v.document !== doc else { return }
        v.document = doc
        v.displayMode = .singlePageContinuous
        if let dest = pdfView?.currentDestination { DispatchQueue.main.async { v.go(to: dest) } }
    }

    /// The view the user is working in: the second one when it has the
    /// selection or focus.
    var activeView: PDFView? {
        if let s = secondView, s.currentSelection != nil || s.window?.firstResponder === s { return s }
        return pdfView
    }

    func strokeDrawn(page: PDFPage, points: [CGPoint]) {
        guard let d = page.document else { return }
        ReaderAnnotations.addInk(points: points, page: d.index(for: page), width: penWidth, hex: highlightHex, doc: d)
        annotationsChanged()
    }

    // MARK: hover cards (§6.2)

    private var popover: NSPopover?
    var hoverCardShown: Bool { popover?.isShown ?? false }
    func closeHoverCard() { popover?.close() }
    private var popoverTarget: HoverTarget?
    private var popoverAnchor: CGPoint = .zero
    /// The open card came from a click: resting the mouse elsewhere leaves it.
    private var popoverFromClick = false

    /// A click on a citation or figure reference: its card, now.
    func click(page: PDFPage, point: CGPoint, viewPoint: CGPoint, in view: PDFView) -> Bool {
        let hit = hoverHit(page: page, point: point)
        guard let target = hit?.target ?? figureAt(page: page, point: point) else { return false }
        popover?.close()
        popoverTarget = nil
        show(target, viewPoint: viewPoint, anchor: hit?.rect.map { view.convert($0, from: page) }, in: view)
        popoverFromClick = true
        return true
    }

    /// For a click: the figure whose region holds the point, or whose
    /// caption line ("Fig. 2. …", "Table 1 …") was clicked.
    func figureAt(page: PDFPage, point: CGPoint) -> HoverTarget? {
        guard let folder = session.active?.folder, let doc = page.document else { return nil }
        let i = doc.index(for: page)
        let figs = session.store.read([LibraryFigure].self, from: session.store.folder(folder).appendingPathComponent("figures.json")) ?? []
        if let f = figs.filter({ $0.page == i && $0.located && ReaderAnnotations.rect($0.rect).contains(point) })
            .min(by: { ReaderAnnotations.rect($0.rect).width < ReaderAnnotations.rect($1.rect).width }) {
            HoverLog.write("click in the region of \(f.label)")
            return .figure(label: f.label)
        }
        let line = page.selectionForLine(at: point)?.string ?? ""
        if let m = LibraryFigures.matches(#"^\s*(Fig(?:ure)?\.?|Table)\s*((?:[A-Z]\.)?\d+)"#, in: line).first {
            let label = "\(m[1].lowercased().hasPrefix("tab") ? "Table" : "Figure") \(m[2])"
            HoverLog.write("click on the caption of \(label)")
            return .figure(label: label)
        }
        return nil
    }

    func hover(page: PDFPage, point: CGPoint, viewPoint: CGPoint, in view: PDFView) {
        guard UserDefaults.standard.object(forKey: "readerHoverCards") as? Bool ?? true else { HoverLog.write("hover cards are off"); return }
        let word = page.selectionForWord(at: point)?.string ?? ""
        let found = hoverHit(page: page, point: point)
        HoverLog.write("rest at page \(page.document.map { $0.index(for: page) + 1 } ?? 0) word \"\(word)\" line \"\((page.selectionForLine(at: point)?.string ?? "").prefix(80))\" → \(found.map { "\($0.target)" } ?? "nothing")")
        // An open card stays put while the mouse travels to it, even over
        // other citations: a click opens another one. One shown by resting
        // closes when the mouse rests well away from it on plain text.
        if let p = popover, p.isShown {
            if !popoverFromClick, found == nil, hypot(viewPoint.x - popoverAnchor.x, viewPoint.y - popoverAnchor.y) > 80 { p.close() }
            return
        }
        guard let hit = found else { return }
        show(hit.target, viewPoint: viewPoint, anchor: hit.rect.map { view.convert($0, from: page) }, in: view)
    }

    /// The card's arrow points at `anchor` (the citation's words, view
    /// coordinates) when known, else at the mouse.
    private func show(_ target: HoverTarget, viewPoint: CGPoint, anchor: CGRect? = nil, in view: PDFView) {
        popover?.close()
        let model = HoverModel()
        let pop = NSPopover()
        pop.behavior = .semitransient
        pop.contentViewController = NSHostingController(rootView: HoverCard(model: model))
        model.onClose = { [weak pop] in pop?.close() }
        popover = pop; popoverTarget = target; popoverAnchor = viewPoint; popoverFromClick = false
        fill(model, target)
        let at = anchor.flatMap { $0.width > 1 && $0.height > 1 && $0.width < 600 ? $0 : nil }
            ?? CGRect(x: viewPoint.x - 4, y: viewPoint.y - 4, width: 8, height: 8)
        pop.show(relativeTo: at, of: view, preferredEdge: .maxY)
        HoverLog.write("card shown \(pop.isShown) in window \(view.window?.title ?? "none") visible \(view.window?.isVisible ?? false) key \(view.window?.isKeyWindow ?? false)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak pop] in HoverLog.write("a second later: card shown \(pop?.isShown ?? false)") }
    }

    func hoverTarget(page: PDFPage, point: CGPoint) -> HoverTarget? { hoverHit(page: page, point: point)?.target }

    /// The citation or figure reference at this point (HoverLocate); else,
    /// on an internal link, the reference-list entry it points to ("[12]"
    /// styles).
    func hoverHit(page: PDFPage, point: CGPoint) -> HoverHit? {
        if let h = HoverLocate.hit(page: page, point: point) { return h }
        if let link = page.annotation(at: point), link.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Link" {
            let dest = link.destination ?? (link.action as? PDFActionGoTo)?.destination
            if let d = dest, let dp = d.page {
                let w = dp.bounds(for: .cropBox).width
                let r = CGRect(x: 0, y: d.point.y - 36, width: w, height: 40)
                if let entry = dp.selection(for: r)?.string, let t = HoverText.reference(entry) { return HoverHit(target: t, rect: link.bounds) }
            }
        }
        return nil
    }

    func fill(_ model: HoverModel, _ target: HoverTarget) {
        guard let tab = session.active, let folder = tab.folder else {
            model.state = .noReferences(LZ("只有論文庫的論文有引用卡片")); return
        }
        let store = session.store
        switch target {
        case .figure(let label):
            let figs = store.read([LibraryFigure].self, from: store.folder(folder).appendingPathComponent("figures.json")) ?? []
            guard let f = figs.first(where: { $0.label.lowercased() == label.lowercased() && $0.located })
                    ?? figs.first(where: { $0.label.lowercased() == label.lowercased() }) else {
                model.state = .noFigure(String(format: LZ("圖庫裡沒有這篇的 %@"), label)); return
            }
            let cite = session.label(tab)
            model.state = .figure(folder: folder, figure: f, cite: cite, image: nil)
            Task.detached(priority: .userInitiated) {
                let img = await MainActor.run { FigurePins.image(folder: folder, figure: f, maxSide: 640) }
                await MainActor.run { model.state = .figure(folder: folder, figure: f, cite: cite, image: img) }
            }
        case .citation(let surname, let year, let hint):
            model.state = .loading(String(format: LZ("在 ADS 參考文獻裡找 %@ %@…"), surname, year))
            Task.detached(priority: .userInitiated) {
                let refs = PaperReferences.load(folder: folder, store: store)
                await MainActor.run {
                    guard let refs else {
                        model.state = .noReferences(LZ("拿不到這篇的 ADS 參考文獻（沒有 bibcode 或沒有 ADS token）")); return
                    }
                    model.state = .citation(surname: surname, year: year, matches: PaperReferences.match(surname, year, hint: hint, in: refs))
                }
            }
        }
    }

    // MARK: marking a figure

    /// A dragged region becomes a figure in figures.json (source "user"):
    /// the gallery's figure when it sent one, else a label the user types.
    /// An old region or "not located" entry with that label is replaced.
    func markFigure(_ viewRect: CGRect, in view: PDFView) {
        guard let doc = view.document, let folder = session.active?.folder,
              let page = view.page(for: CGPoint(x: viewRect.midX, y: viewRect.midY), nearest: true) else {
            markMode = false; status = LZ("只有論文庫的論文可以標出圖"); return
        }
        let r = view.convert(viewRect, to: page)
        guard r.width > 12, r.height > 12 else { status = LZ("框選範圍太小"); return }
        let url = session.store.folder(folder).appendingPathComponent("figures.json")
        var figs = session.store.read([LibraryFigure].self, from: url) ?? []
        let target = session.figureToMark.flatMap { $0.folder == folder ? $0 : nil }
        var label = target?.label ?? ""
        if label.isEmpty {
            let alert = NSAlert()
            alert.messageText = LZ("這張圖的名稱")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
            let used = Set(figs.map(\.label))
            field.stringValue = (1...99).lazy.map { "Figure \($0)" }.first { !used.contains($0) } ?? "Figure"
            alert.accessoryView = field
            alert.addButton(withTitle: LZ("加入")); alert.addButton(withTitle: LZ("取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            label = field.stringValue.trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty else { return }
        }
        let old = figs.first { $0.label == label }
        figs.removeAll { $0.label == label }
        var f = LibraryFigure(label: label, page: doc.index(for: page), rect: ReaderAnnotations.array(r), source: "user",
                              caption: target?.caption.isEmpty == false ? target!.caption : (old?.caption ?? ""))
        f.claudeDescription = old?.claudeDescription
        f.coarse = old?.coarse
        figs.append(f)
        figs = LibraryFigures.tagged(figs.sorted { ($0.page, -($0.rect.last ?? 0)) < ($1.page, -($1.rect.last ?? 0)) })
        try? session.store.write(figs, to: url)
        // Regions the user drew keep their colours in dark mode.
        ReaderAnnotations.reloadFigureRegions(doc, folder: folder, store: session.store)
        redrawPages()
        LibraryAdd.notifyChanged()
        markMode = false
        status = String(format: LZ("已存成 %@，圖庫會顯示它"), label)
    }

    // MARK: dark mode regions

    private var darkURL: URL? {
        session.active?.folder.map { session.store.folder($0).appendingPathComponent("dark.json") }
    }

    private func saveOverrides(_ o: DarkOverrides) {
        guard let doc = pdfView?.document else { return }
        ReaderPage.setOverrides(o, for: doc)
        if let url = darkURL { try? session.store.write(o, to: url) }
        redrawPages()
    }

    /// Drag-out region (view coordinates of `view`) → kept in colour.
    func keepRegion(_ viewRect: CGRect, in view: PDFView) {
        keepMode = false
        guard let doc = view.document,
              let page = view.page(for: CGPoint(x: viewRect.midX, y: viewRect.midY), nearest: true) else { return }
        let r = view.convert(viewRect, to: page)
        guard r.width > 8, r.height > 8 else { status = LZ("框選範圍太小"); return }
        var o = ReaderPage.overrides(for: doc)
        o.keep.append(.init(page: doc.index(for: page), rect: ReaderAnnotations.array(r)))
        saveOverrides(o)
        status = darkURL == nil ? LZ("只有論文庫的論文會記住這個設定") : LZ("這個範圍在深色模式保留原色")
    }

    /// Right-click items for dark mode at a point on a page.
    func darkMenuItems(page: PDFPage, point: CGPoint) -> [NSMenuItem] {
        guard dark, let doc = page.document else { return [] }
        let i = doc.index(for: page)
        var o = ReaderPage.overrides(for: doc)
        var items: [NSMenuItem] = []
        func item(_ title: String, _ action: @escaping () -> Void) {
            items.append(ClosureMenuItem(title: title, action: action))
        }
        if let k = o.keep.firstIndex(where: { $0.page == i && ReaderAnnotations.rect($0.rect).contains(point) }) {
            item(LZ("這裡不再保留原色")) { [weak self] in o.keep.remove(at: k); self?.saveOverrides(o) }
        } else if let v = o.invert.firstIndex(where: { $0.page == i && ReaderAnnotations.rect($0.rect).contains(point) }) {
            item(LZ("這張圖恢復保留原色")) { [weak self] in o.invert.remove(at: v); self?.saveOverrides(o) }
        } else if let r = ReaderPage.keptRegions(page).first(where: { $0.contains(point) }) {
            item(LZ("這張圖也反轉成深色")) { [weak self] in
                o.invert.append(.init(page: i, rect: ReaderAnnotations.array(r))); self?.saveOverrides(o)
            }
        }
        item(LZ("框選要保留原色的範圍…")) { [weak self] in self?.keepMode = true }
        return items
    }

    func noteClicked(page: PDFPage, point: CGPoint) {
        guard let d = pdfView?.document else { return }
        ReaderAnnotations.addNote(on: page, at: point, doc: d)
        noteMode = false
        sidebar = .annotations; showSidebar = true
        annotationsChanged()
    }

    // MARK: find

    func runFind() {
        guard let pv = pdfView, let doc = pv.document else { return }
        let q = findQuery.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { clearFind(); return }
        findResults = doc.findString(q, withOptions: [.caseInsensitive, .diacriticInsensitive])
        for s in findResults { s.color = NSColor.systemOrange.withAlphaComponent(0.5) }
        pv.highlightedSelections = findResults
        findIndex = 0
        showFindResult()
    }

    func findStep(_ d: Int) {
        guard !findResults.isEmpty else { runFind(); return }
        findIndex = (findIndex + d + findResults.count) % findResults.count
        showFindResult()
    }

    private func showFindResult() {
        guard let pv = pdfView, findResults.indices.contains(findIndex) else { return }
        let s = findResults[findIndex]
        pv.setCurrentSelection(s, animate: false)
        pv.go(to: s)
    }

    func clearFind() {
        findResults = []; findIndex = 0
        pdfView?.highlightedSelections = nil
    }

    // MARK: view options

    func toggleDark() {
        dark.toggle()
        ReaderPage.dark = dark
        UserDefaults.standard.set(dark, forKey: "readerDark")
        if !dark { keepMode = false }
        redrawPages()
    }

    /// Pages cache their tiles; re-attaching the document redraws them.
    func redrawPages() {
        for pv in [pdfView, secondView].compactMap({ $0 }) {
            guard let doc = pv.document else { continue }
            let dest = pv.currentDestination
            pv.document = nil; pv.document = doc
            if let dest { pv.go(to: dest) }
        }
    }

    func setTwoUp(_ on: Bool) {
        twoUp = on
        pdfView?.displayMode = on ? .twoUpContinuous : .singlePageContinuous
    }

    func zoom(_ d: Int) {
        guard let pv = pdfView else { return }
        if d == 0 { pv.autoScales = true } else { pv.autoScales = false; d > 0 ? pv.zoomIn(nil) : pv.zoomOut(nil) }
        pageChanged()
    }

    // MARK: capture (figure → note + Keynote clipboard)

    func capture(_ viewRect: CGRect, in view: PDFView? = nil) {
        guard let pv = view ?? pdfView, let doc = pv.document,
              let page = pv.page(for: CGPoint(x: viewRect.midX, y: viewRect.midY), nearest: true) else { return }
        let pageRect = pv.convert(viewRect, to: page)
        guard pageRect.width > 8, pageRect.height > 8,
              let data = FigureClipboard.croppedPDF(page: page, rect: pageRect) else { status = LZ("框選範圍太小"); return }
        let key = session.active?.folder.flatMap { session.store.meta(folder: $0)?.citekey } ?? ""
        let pageNo = doc.index(for: page) + 1
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let base = "fig-\(key.isEmpty ? (session.active?.title ?? "paper") : key)-\(fmt.string(from: Date()))"
        FigureClipboard.copy(data, name: base)
        if let root = vault?.rootURL {
            let folder = (UserDefaults.standard.string(forKey: "attachmentFolder") ?? "Assets").trimmingCharacters(in: .whitespaces)
            let dir = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let pdfURL = dir.appendingPathComponent("\(base).pdf"), pngURL = dir.appendingPathComponent("\(base).png")
            try? data.write(to: pdfURL)
            if let clip = PDFDocument(data: data)?.page(at: 0) {
                let img = clip.thumbnail(of: CGSize(width: pageRect.width * 2, height: pageRect.height * 2), for: .cropBox)
                if let t = img.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: pngURL)
                }
            }
            let src = key.isEmpty ? (session.active?.url.lastPathComponent ?? "") : "[@\(key)]"
            NotificationCenter.default.post(name: .noteproInsertIntoNote, object: nil,
                                            userInfo: ["text": "\n![[\(pngURL.lastPathComponent)]]\n*Figure from \(src), p. \(pageNo)*\n"])
            vault?.refresh()
        }
        status = LZ("已複製 PDF，可直接貼進 Keynote")
    }

    // MARK: keys

    /// Show the library tab with the cursor in its search field.
    func openLibrarySearch() {
        session.showLibrary = true
        focusLibrarySearch += 1
    }

    /// ⌘W closes the paper tab (never the library tab), ⌘⇧T reopens,
    /// ⌃Tab / ⌃⇧Tab switch (library tab included), ⌘T searches the library,
    /// ⌘F finds, ⌘G next match. Paper keys do nothing on the library tab.
    func installKeys(window: NSWindow) {
        self.window = window
        // Hover cards (§6.2): the window reports mouse moves itself, and
        // whichever reader view the mouse is over starts its rest timer.
        window.acceptsMouseMovedEvents = true
        HoverLog.write("reader window set: \(type(of: window)) \"\(window.title)\" accepts mouse moves \(window.acceptsMouseMovedEvents) key \(window.isKeyWindow)")
        if let m = mouseMonitor { NSEvent.removeMonitor(m) }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self, weak window] e in
            // The event may carry no window (its location is then on the
            // screen), so the window is asked where the mouse is.
            guard let self, let window, window.isVisible, !self.session.showLibrary,
                  window.frame.contains(NSEvent.mouseLocation) else { return e }
            let inWindow = window.mouseLocationOutsideOfEventStream
            for v in [self.pdfView, self.secondView].compactMap({ $0 }) where !v.isHiddenOrHasHiddenAncestor {
                let p = v.convert(inWindow, from: nil)
                if v.bounds.contains(p) { v.scheduleHover(at: p) }
            }
            return e
        }
        showTitle(session.showLibrary ? nil : session.active)
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] e in
            guard let self, let window, e.window === window else { return e }
            let mods = e.modifierFlags.intersection([.command, .shift, .control, .option])
            let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
            let library = self.session.showLibrary
            switch (mods, ch) {
            case ([.command], "w"):
                // The library tab never closes; with no papers open ⌘W closes the window.
                if library { if self.session.tabs.isEmpty { window.performClose(nil) }; return nil }
                if let a = self.session.activeID { self.detachCurrent(); self.attachedID = nil; self.session.close(a) }
                return nil
            case ([.command, .shift], "t"): self.session.reopenClosed(); return nil
            case ([.command], "t"): self.openLibrarySearch(); return nil
            case ([.control], "\t"): self.session.selectNext(1); return nil
            case ([.control, .shift], "\t"): self.session.selectNext(-1); return nil
            case ([.command], "g") where !library: self.findStep(1); return nil
            case ([.command, .shift], "g") where !library: self.findStep(-1); return nil
            case ([.command], "e") where !library: self.highlight(); return nil
            case ([.command], "="), ([.command], "+"), ([.command, .shift], "="), ([.command, .shift], "+"):
                if library { return e }; self.zoom(1); return nil
            case ([.command], "-") where !library: self.zoom(-1); return nil
            case ([.command], "0") where !library: self.zoom(0); return nil
            case ([.command, .option], "i") where !library: self.showChat.toggle(); return nil
            default: return e
            }
        }
    }

    /// Full screen (green button, ⌃⌘F, toolbar). It works because the reader
    /// scene is a principal window (NoteproApp); SwiftUI resets AppKit's
    /// collection behaviour, so setting it here would not stick.
    func toggleFullScreen() { window?.toggleFullScreen(nil) }

    // MARK: outline

    static func flatten(_ node: PDFOutline?, depth: Int, doc: PDFDocument) -> [OutlineRow] {
        guard let node else { return [] }
        var out: [OutlineRow] = []
        for i in 0..<node.numberOfChildren {
            guard let c = node.child(at: i) else { continue }
            let page = c.destination?.page.map { doc.index(for: $0) } ?? 0
            out.append(OutlineRow(label: c.label ?? "", depth: depth, page: page))
            if depth < 3 { out += flatten(c, depth: depth + 1, doc: doc) }
        }
        return out
    }
}

/// The reader's PDFView: capture, note and pen modes on top of normal
/// reading, and dark-mode items in the right-click menu.
final class ReaderPDFView: CapturePDFView {
    var noteActive: () -> Bool = { false }
    var onNote: ((PDFPage, CGPoint) -> Void)?
    var penActive: () -> Bool = { false }
    var penStyle: () -> (width: Double, hex: String) = { (1.5, "#ffd400") }
    /// A finished stroke, in the page's coordinates.
    var onStroke: ((PDFPage, [CGPoint]) -> Void)?
    var extraMenuItems: ((PDFPage, CGPoint) -> [NSMenuItem])?
    /// The mouse rested here (page, point on the page, point in the view).
    var onHover: ((PDFPage, CGPoint, CGPoint) -> Void)?
    /// A click here: true when it opened a card.
    var onClickCard: ((PDFPage, CGPoint, CGPoint) -> Bool)?
    private var hoverTimer: Timer?
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = hoverArea { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(a)
        hoverArea = a
    }

    // Pinch zoom leaving "fit to window": CapturePDFView.

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        // Tracking-area moves can arrive with no window, and then their
        // location is in screen coordinates: ask the window instead.
        guard let w = window else { return }
        let p = convert(w.mouseLocationOutsideOfEventStream, from: nil)
        if bounds.contains(p) { scheduleHover(at: p) }
    }

    /// The mouse is at `p` (view coordinates): after a short rest there,
    /// report it. Called from mouseMoved and from the window's own monitor
    /// (ReaderController), since PDFView's inner views can keep mouse-moved
    /// events from reaching this view.
    func scheduleHover(at p: CGPoint) {
        hoverTimer?.invalidate()
        HoverLog.moved()
        guard !penActive(), !noteActive(), !captureActive() else { HoverLog.write("a tool mode is on: no hover"); return }
        // A short rest, so passing over text shows nothing.
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let page = self.page(for: p, nearest: false) else { HoverLog.write("rest outside a page"); return }
                if self.onHover == nil { HoverLog.write("no hover handler on this view") }
                self.onHover?(page, self.convert(p, to: page), p)
            }
        }
    }

    private var strokePage: PDFPage?
    private var strokePoints: [CGPoint] = []         // page space
    private lazy var strokeLayer: CAShapeLayer = {
        let l = CAShapeLayer()
        l.fillColor = nil
        l.lineCap = .round; l.lineJoin = .round
        wantsLayer = true
        layer?.addSublayer(l)
        return l
    }()

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if noteActive() {
            if let page = page(for: p, nearest: true) { onNote?(page, convert(p, to: page)) }
            return
        }
        if penActive(), let page = page(for: p, nearest: true) {
            strokePage = page
            strokePoints = [convert(p, to: page)]
            let style = penStyle()
            strokeLayer.strokeColor = (NSColor(hex: style.hex) ?? .systemYellow).cgColor
            strokeLayer.lineWidth = CGFloat(style.width) * scaleFactor
            strokeLayer.frame = bounds
            updateStrokeLayer()
            return
        }
        // A plain click on "Fig. 3" or a citation opens its card at once
        // (the card has "Go to figure" / "Open", so a link there is not followed).
        if !captureActive(), event.clickCount == 1,
           event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
           let page = page(for: p, nearest: false), onClickCard?(page, convert(p, to: page), p) == true {
            hoverTimer?.invalidate()
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let page = strokePage {
            let p = convert(convert(event.locationInWindow, from: nil), to: page)
            // Skip points closer than half a point: they add size, not shape.
            if let last = strokePoints.last, hypot(p.x - last.x, p.y - last.y) < 0.5 { return }
            strokePoints.append(p)
            updateStrokeLayer()
            return
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let page = strokePage {
            strokePage = nil
            strokeLayer.path = nil
            let pts = strokePoints
            strokePoints = []
            if pts.count >= 2 { onStroke?(page, pts) }
            return
        }
        super.mouseUp(with: event)
    }

    private func updateStrokeLayer() {
        guard let page = strokePage, let first = strokePoints.first else { return }
        let path = CGMutablePath()
        path.move(to: convert(first, from: page))
        for p in strokePoints.dropFirst() { path.addLine(to: convert(p, from: page)) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        strokeLayer.frame = bounds
        strokeLayer.path = path
        CATransaction.commit()
    }

    override func cursorUpdate(with event: NSEvent) {
        if penActive() { NSCursor.crosshair.set() } else { super.cursorUpdate(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let p = convert(event.locationInWindow, from: nil)
        if let page = page(for: p, nearest: true), let items = extraMenuItems?(page, convert(p, to: page)), !items.isEmpty {
            menu.insertItem(.separator(), at: 0)
            for item in items.reversed() { menu.insertItem(item, at: 0) }
        }
        return menu
    }
}

/// Hover diagnostics, written only while `defaults write com.notepro.app
/// readerHoverDebug -bool YES` is set, to ~/Library/Logs/Nebula/reader-hover.log.
enum HoverLog {
    nonisolated(unsafe) private static var moves = 0
    static var on: Bool { UserDefaults.standard.bool(forKey: "readerHoverDebug") }
    nonisolated(unsafe) private static var raws = 0
    /// The first few raw events, then one in 500.
    static func raw(_ line: String) {
        guard on else { return }
        raws += 1
        if raws <= 3 || raws % 500 == 0 { write("[\(raws)] \(line)") }
    }

    static func moved() {
        guard on else { return }
        moves += 1
        if moves == 1 || moves % 200 == 0 { write("mouse moves reaching the reader: \(moves)") }
    }
    static func write(_ line: String) {
        guard on else { return }
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Nebula")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("reader-hover.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("\(stamp) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, action: @escaping () -> Void) {
        run = action
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() { run() }
}
