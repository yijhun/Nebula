import SwiftUI
import AppKit
import PDFKit

/// `Nebula --reader-snapshot <out-dir>`: builds the real reader window off
/// screen, drives it through a few states (tabs, annotations, dark mode,
/// thumbnails + find, a new highlight) and writes a PNG of each, so the UI
/// can be checked without anyone clicking. Reads the library at
/// `$NEBULA_LIBRARY` (point it at a copy); run it from a separate build if
/// the user's own Nebula settings must stay untouched.
@MainActor
enum ReaderSnapshot {

    static func run() -> Never {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--reader-snapshot"), i + 1 < args.count else {
            print("usage: Nebula --reader-snapshot <out-dir>"); exit(2)
        }
        let out = URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let session = ReaderSession.shared
        let papers = session.store.allPapers().filter { $0.meta.pdf != nil }
        print("library \(session.store.root.path): \(papers.count) papers with a PDF")
        for t in session.tabs { session.close(t.id) }

        let ctrl = ReaderController()
        let root = ReaderWindowView(controller: ctrl).environmentObject(VaultModel())
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: root)
        window.setFrameOrigin(CGPoint(x: -4000, y: -4000))   // off screen
        window.orderBack(nil)

        func pump(_ s: Double = 0.6) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        func shot(_ name: String) {
            pump()
            guard let v = window.contentView else { return }
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            // The cache leaves the window background out (transparent → black);
            // paint it in so black text on it stays readable.
            let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                NSColor.windowBackgroundColor.setFill(); r.fill()
                rep.draw(in: r)
                return true
            }
            if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
            }
            // PDFView draws in tiled layers that an off-screen cache does not
            // capture, so the page it is showing is rendered separately.
            var pageInfo = "no page"
            if let pv = ctrl.pdfView, let page = pv.currentPage, let doc = pv.document {
                let b = page.bounds(for: .cropBox)
                let img = NSImage(size: b.size, flipped: false) { _ in
                    NSColor.white.setFill(); NSRect(origin: .zero, size: b.size).fill()
                    guard let cg = NSGraphicsContext.current?.cgContext else { return true }
                    cg.translateBy(x: -b.minX, y: -b.minY)
                    page.draw(with: .cropBox, to: cg)
                    return true
                }
                if let t = img.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                    try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name)-page.png"))
                }
                pageInfo = "page \(doc.index(for: page) + 1)/\(doc.pageCount), \(page.annotations.count) annotations on it, scale \(String(format: "%.2f", pv.scaleFactor))"
            }
            print("wrote \(name).png — \(pageInfo) — tabs \(session.tabs.count), live \(session.tabs.filter { session.isLive($0.id) }.count), rows \(ctrl.rows.count), find \(ctrl.findResults.count), status \"\(ctrl.status)\"")
        }

        // The library tab: all papers, a project, then a search with one
        // paper selected so its details show.
        session.library.reload()
        for _ in 0..<40 where !session.library.loadedOnce { pump(0.1) }
        let lib = session.library
        print("library tab in front \(session.showLibrary); \(lib.entries.count) papers, \(lib.files.count) other files, projects \(lib.projectTree.map(\.path)), \(lib.tagCounts.count) tags")
        shot("0-library")
        if let p = lib.projectTree.first(where: { $0.children != nil }) ?? lib.projectTree.first {
            ctrl.librarySource = .project(p.path)
            pump(0.2)
            print("project \(p.path): \(lib.count(.project(p.path))) papers")
            shot("0b-library-project")
        }
        if let t = lib.tagCounts.first?.tag {
            ctrl.librarySource = .tag(t)
            print("tag \(t): \(lib.count(.tag(t))) papers")
            shot("0b2-library-tag")
        }
        ctrl.librarySource = .all
        pump(0.2)
        ctrl.libraryQuery = "infall"
        pump(0.2)            // typed first, then clicked, as a person would
        let hits = LibraryIndex.search(lib.entries, "infall").sorted(using: ctrl.librarySort)
        if let first = hits.first { ctrl.librarySelection = [first.id] }
        print("search \"infall\": \(hits.count) papers; selected \(hits.first?.folder ?? "none")")
        shot("0c-library-search-info")
        ctrl.librarySource = .files
        shot("0d-library-files")
        ctrl.librarySource = .all
        ctrl.libraryQuery = ""
        // Open up to three papers, the most-annotated one last (active).
        let ordered = papers.sorted { annCount($0.folder, session.store) < annCount($1.folder, session.store) }
        for p in ordered.suffix(3) { session.openFolder(p.folder) }
        ctrl.sidebar = .annotations
        shot("1-tabs-annotations")

        ctrl.toggleDark()
        shot("2-dark")
        ctrl.toggleDark()

        ctrl.sidebar = .thumbnails
        ctrl.findQuery = "the"
        pump(0.2)            // let the field's change handler run first, as typing would
        ctrl.runFind()
        shot("3-thumbnails-find")

        ctrl.sidebar = .outline
        shot("4-outline")

        // A new highlight on the first find result, with a comment.
        if let pv = ctrl.pdfView, let sel = ctrl.findResults.first {
            ctrl.clearFind()
            pv.setCurrentSelection(sel, animate: false)
            ctrl.highlightHex = "#5fb236"
            ctrl.highlight()
            if let r = ctrl.rows.first(where: { $0.id.hasPrefix("n:") }) { ctrl.setComment("snapshot test", id: r.id) }
        }
        ctrl.sidebar = .annotations
        shot("5-new-highlight")

        session.selectNext(-1)
        shot("6-switched-tab")
        UserDefaults.standard.set(true, forKey: "readerOpenListPinned")
        shot("6a-open-list-pinned")
        UserDefaults.standard.removeObject(forKey: "readerOpenListPinned")
        pump(0.3)
        print("tab labels: \(session.tabs.map { session.label($0) }); active title \(session.active.map { session.label($0) } ?? "") / \(session.active.flatMap { session.paperTitle($0) } ?? "")")

        // To the library tab and back: the paper keeps its page and the
        // annotations made before leaving are saved.
        if let pv = ctrl.pdfView, let doc = pv.document, doc.pageCount > 2, let page = doc.page(at: 2) {
            pv.go(to: page); pump(0.3)
        }
        let before = ctrl.pdfView.flatMap { pv in pv.currentPage.flatMap { pv.document?.index(for: $0) } } ?? -1
        let beforeID = session.activeID
        let recentBefore = lib.count(.recent)
        session.showLibrary = true
        ctrl.librarySource = .recent
        shot("6b-library-over-tabs")
        print("recently opened: \(recentBefore) before this session's tabs → \(lib.count(.recent)) after; first \(LibraryIndex.search(lib.entries.filter { LibraryIndex.matches($0, .recent) }, "").sorted(using: ctrl.librarySort).first?.folder ?? "none")")
        if let id = beforeID { session.select(id) }
        pump(0.4)
        let after = ctrl.pdfView.flatMap { pv in pv.currentPage.flatMap { pv.document?.index(for: $0) } } ?? -1
        print("library and back: page \(before + 1) → \(after + 1), same document \(ctrl.pdfView?.document != nil)")

        // Back to the most-annotated paper with the chat open; any
        // suggestions.json in its folder shows as pending Claude rows.
        let lastFolder = ordered.last?.folder ?? ""
        if let t = session.tabs.first(where: { $0.folder == lastFolder }) { session.select(t.id) }
        ctrl.showChat = true
        ctrl.sidebar = .annotations
        pump(1.5)
        let pending = ctrl.rows.filter { $0.id.hasPrefix("s:") }
        print("chat available \(ctrl.chatAvailable), bound to \(ctrl.chat.paper?.citekey ?? "none"); pending suggestions \(pending.count)")
        shot("7-chat-suggestions")
        if let first = pending.first {
            ctrl.acceptSuggestion(first.id)
            if let second = pending.dropFirst().first { ctrl.rejectSuggestion(second.id) }
            print("after accept/reject: pending \(ctrl.rows.filter { $0.id.hasPrefix("s:") }.count), accepted rows \(ctrl.rows.filter { $0.id.hasPrefix("c:") }.count)")
        }
        session.openLink(URL(string: "nebula://paper/\(lastFolder)?page=1&quote=dominated%20by%20protostellar%20feedback")!)
        pump(0.8)
        print("link opened: page \((ctrl.pdfView?.currentPage).flatMap { ctrl.pdfView?.document?.index(for: $0) }.map { $0 + 1 } ?? 0), selection \"\(ctrl.pdfView?.currentSelection?.string ?? "")\"")

        // Pen, split view, and dark mode on a page with raster images.
        if let pv = ctrl.pdfView, let doc = pv.document,
           let page = (0..<doc.pageCount).lazy.compactMap({ doc.page(at: $0) }).first(where: { !PageImageRegions.rects(for: $0).isEmpty }) {
            pv.go(to: page); pump(0.4)
            let b = page.bounds(for: .cropBox)
            let pts = stride(from: 0.0, through: 1.0, by: 0.05).map { t in
                CGPoint(x: b.minX + 80 + 200 * t, y: b.maxY - 120 - 30 * sin(t * 6))
            }
            ctrl.strokeDrawn(page: page, points: pts)
            print("pen: rows with ink \(ctrl.rows.filter { $0.kind == .ink }.count); images on page \(doc.index(for: page) + 1): \(PageImageRegions.rects(for: page).map { "\(Int($0.width))×\(Int($0.height))" })")
            shot("11-pen")
            ctrl.split = true
            pump(1.0)
            if let s2 = ctrl.secondView, let last = doc.page(at: doc.pageCount - 1) { s2.go(to: last) }
            print("split: second view \(ctrl.secondView != nil), same document \(ctrl.secondView?.document === doc)")
            shot("12-split")
            ctrl.split = false
            if !ctrl.dark { ctrl.toggleDark() }
            pv.go(to: page); pump(0.8)
            shot("13-dark-images")
            ctrl.toggleDark()
        }

        // Hover cards: a real "Fig." and a real "et al." citation on the
        // open paper, as the mouse would find them.
        if let pv = ctrl.pdfView, let doc = pv.document {
            let cardWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 444, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
            cardWindow.appearance = NSAppearance(named: .aqua)
            cardWindow.setFrameOrigin(CGPoint(x: -7000, y: -4000))
            cardWindow.orderBack(nil)
            func cardShot(_ name: String, _ target: HoverTarget) {
                let model = HoverModel()
                cardWindow.contentView = NSHostingView(rootView: HoverCard(model: model))
                ctrl.fill(model, target)
                for _ in 0..<60 { pump(0.25); if case .loading = model.state { continue }; break }
                pump(1.0)
                guard let v = cardWindow.contentView else { return }
                cardWindow.setContentSize(v.fittingSize)
                v.layoutSubtreeIfNeeded()
                guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                v.cacheDisplay(in: v.bounds, to: rep)
                let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                    NSColor.windowBackgroundColor.setFill(); r.fill(); rep.draw(in: r); return true
                }
                if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                    try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
                }
            }
            let areas = pv.trackingAreas.filter { $0.options.contains(.mouseMoved) && ($0.owner as AnyObject?) === pv }
            print("hover tracking areas on the reader view: \(areas.count)")
            if let sel = doc.findString("Fig. 1", withOptions: []).first, let page = sel.pages.first {
                // The whole path a resting mouse takes: mouseMoved → timer → card.
                pv.go(to: sel); pump(0.5)
                let fb = sel.bounds(for: page)
                let vp = pv.convert(CGPoint(x: fb.maxX - 2, y: fb.midY), from: page)
                // From the rest step on (an offscreen window has no real mouse over it).
                pv.scheduleHover(at: vp)
                pump(1.2)
                print("after resting on \"Fig. 1\": card shown \(ctrl.hoverCardShown)")
                ctrl.closeHoverCard()
                let clicked = ctrl.click(page: page, point: CGPoint(x: fb.maxX - 2, y: fb.midY), viewPoint: vp, in: pv)
                print("after clicking \"Fig. 1\": handled \(clicked), card shown \(ctrl.hoverCardShown)")
                ctrl.closeHoverCard()
                if let folder = session.active?.folder,
                   let f = (session.store.read([LibraryFigure].self, from: session.store.folder(folder).appendingPathComponent("figures.json")) ?? [])
                    .first(where: { $0.located && !$0.isTable }), let fp = doc.page(at: f.page) {
                    let r = ReaderAnnotations.rect(f.rect)
                    let c = CGPoint(x: r.midX, y: r.midY)
                    print("click inside \(f.label)'s image: target \(String(describing: ctrl.figureAt(page: fp, point: c))), handled \(ctrl.click(page: fp, point: c, viewPoint: pv.convert(c, from: fp), in: pv))")
                    ctrl.closeHoverCard()
                }
                let b = sel.bounds(for: page)
                let t = ctrl.hoverTarget(page: page, point: CGPoint(x: b.maxX - 2, y: b.midY))
                print("hover on \"Fig. 1\" (p. \(doc.index(for: page) + 1)): \(String(describing: t))")
                if let t { cardShot("17-hover-figure", t) }
            }
            if let sel = doc.findString("et al.", withOptions: []).first(where: { $0.pages.first.map { doc.index(for: $0) } ?? 0 > 0 }),
               let page = sel.pages.first {
                let b = sel.bounds(for: page)
                let t = ctrl.hoverTarget(page: page, point: CGPoint(x: b.minX - 12, y: b.midY))
                print("hover before \"et al.\" (p. \(doc.index(for: page) + 1)): \(String(describing: t))")
                if let t { cardShot("18-hover-citation", t) }
            }
            let f = (session.store.read([LibraryFigure].self,
                                        from: session.store.folder(session.active?.folder ?? "").appendingPathComponent("figures.json")) ?? [])
                .first { $0.located }
            if let f, let folder = session.active?.folder {
                FigurePins.pin(folder: folder, figure: f, cite: "test")
                print("pinned: \(FigurePins.count) floating window(s)")
                pump(1.0)
                if let panel = NSApp.windows.compactMap({ $0 as? NSPanel }).last(where: { $0.isVisible && $0.title.hasPrefix("test") }),
                   let v = panel.contentView {
                    v.layoutSubtreeIfNeeded()
                    func all(_ x: NSView) -> [NSView] { [x] + x.subviews.flatMap(all) }
                    let pdfs = all(v).compactMap { $0 as? PinnedPDFView }
                    let buttons = all(v).filter { String(describing: type(of: $0)).contains("Button") }.count
                    print("pinned window \(Int(panel.frame.width))×\(Int(panel.frame.height)): PDF views \(pdfs.count), pages \(pdfs.first?.document?.pageCount ?? 0), page size \(pdfs.first?.document?.page(at: 0)?.bounds(for: .cropBox).size ?? .zero), PDF view \(pdfs.first.map { "\(Int($0.frame.width))×\(Int($0.frame.height))" } ?? "-"), scale \(String(format: "%.2f", pdfs.first?.scaleFactor ?? 0)), button-ish views \(buttons)")
                    if let pv2 = pdfs.first { pv2.fit = false; pv2.zoomIn(nil); print("after zoom in: scale \(String(format: "%.2f", pv2.scaleFactor)), fit \(pv2.fit)") }
                    if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                            NSColor.windowBackgroundColor.setFill(); r.fill(); rep.draw(in: r); return true
                        }
                        if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                            try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("19-pinned.png"))
                        }
                    }
                    panel.close()
                }
            }
        }

        ctrl.detachCurrent(); session.saveAll()

        // The figure gallery: all figures, then moment maps with a board.
        let gallery = FigureGallery.shared
        gallery.board = []
        gallery.reload()
        for _ in 0..<40 where gallery.items.isEmpty || gallery.loading { pump(0.25) }
        let gWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800),
                               styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        gWindow.appearance = NSAppearance(named: .aqua)
        gWindow.contentView = NSHostingView(rootView: FigureGalleryView().environmentObject(VaultModel()))
        gWindow.setFrameOrigin(CGPoint(x: -6000, y: -4000))
        gWindow.orderBack(nil)
        func galleryShot(_ name: String) {
            pump(2.5)
            guard let v = gWindow.contentView else { return }
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                NSColor.windowBackgroundColor.setFill(); r.fill(); rep.draw(in: r); return true
            }
            if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
            }
        }
        print("gallery: \(gallery.items.count) figures, \(gallery.shown.count) shown; types \(gallery.counts(\.types, limit: 5))")
        galleryShot("14-gallery")
        gallery.types = ["moment map"]
        let moments = gallery.shown
        if let first = moments.first { gallery.selection = first.id }
        for g in moments.prefix(3) { gallery.toggleBoard(g) }
        print("moment maps: \(moments.count); board \(gallery.boardFigures.map { "\($0.cite) \($0.fig.label)" })")
        galleryShot("15-gallery-moment-maps")
        gallery.board = []; gallery.clearFilters()
        gallery.byMeaning = true
        gallery.query = "magnetic field morphology from dust polarization"
        gallery.runMeaningSearch()
        for _ in 0..<120 where gallery.meaningBusy { pump(0.25) }
        print("by meaning: \(gallery.shown.prefix(5).map { "\($0.cite) \($0.fig.label): \($0.fig.caption.prefix(60))" })")
        galleryShot("16-gallery-meaning")
        gallery.byMeaning = false; gallery.clearFilters()

        // The Add sheet, in its own window: empty, then with a proposal
        // (an invented paper; nothing is looked up or written).
        let adder = LibraryAddModel(store: session.store)
        let addWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 420),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        addWindow.appearance = NSAppearance(named: .aqua)
        addWindow.contentView = NSHostingView(rootView: LibraryAddSheet(model: adder, onClose: {}))
        addWindow.setFrameOrigin(CGPoint(x: -5000, y: -4000))
        addWindow.orderBack(nil)
        func addShot(_ name: String) {
            pump()
            guard let v = addWindow.contentView else { return }
            addWindow.setContentSize(v.fittingSize)
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                NSColor.windowBackgroundColor.setFill(); r.fill(); rep.draw(in: r); return true
            }
            if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
            }
        }
        addShot("8-add-empty")
        var demo = LibraryAdd.newMeta(itemType: "journalArticle", title: "Dust rings around a young star in the ZQ Xyz cloud",
                                      year: "2031", creators: [PersonName(family: "Quill", given: "A."), PersonName(family: "Roe", given: "B.")],
                                      fields: ["publicationTitle": "The Astrophysical Journal", "volume": "999", "pages": "12"],
                                      ids: PlanIDs(doi: "10.9999/demo", arxiv: "3101.00001", bibcode: nil), version: "published")
        demo.citekey = "quillDustRingsYoung2031"
        adder.input = "10.9999/demo"
        adder.proposal = LibraryAdd.Proposal(meta: demo, source: "ADS", arxivPDF: URL(string: "https://arxiv.org/pdf/3101.00001"))
        addShot("9-add-proposal")
        adder.proposal?.duplicate = papers.first?.folder
        adder.proposal?.duplicateHasPDF = true
        addShot("10-add-duplicate")
        exit(0)
    }

    private static func annCount(_ folder: String, _ store: PaperLibraryStore) -> Int {
        (store.read([LibraryAnnotation].self, from: store.folder(folder).appendingPathComponent("annotations.json")) ?? []).count
    }
}
