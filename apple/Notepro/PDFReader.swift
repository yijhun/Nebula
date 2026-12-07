import SwiftUI
import PDFKit
import AppKit

/// Controls a live PDFView: highlight selections, save annotations back into the
/// PDF, and turn highlights into a linked literature note. One per reader window.
final class PDFController: ObservableObject {
    let url: URL
    let document: PDFDocument?
    weak var pdfView: PDFView?

    @Published var citekey: String = ""
    @Published var status: String = ""
    @Published var zoteroQuery: String = ""
    @Published var zoteroResults: [ZoteroItem] = []
    /// Figure-capture mode: drag a rectangle over the page to clip it out.
    @Published var captureMode = false

    init(url: URL) {
        self.url = url
        self.document = PDFDocument(url: url)
    }

    /// A region was rubber-band selected (view coords). Clip it out of the page
    /// as BOTH a 2x PNG (for note preview) and a cropped vector PDF (for LaTeX
    /// export), save them to the vault, insert the embed into the open note,
    /// and put the cropped PDF on the clipboard so ⌘V in Keynote pastes the
    /// figure itself.
    func captureRegion(_ viewRect: CGRect, in vault: VaultModel) {
        guard let pv = pdfView,
              let page = pv.page(for: CGPoint(x: viewRect.midX, y: viewRect.midY), nearest: true)
        else { return }
        guard let root = vault.rootURL else { status = "請先開啟資料夾"; return }
        let pageRect = pv.convert(viewRect, to: page)
        guard pageRect.width > 8, pageRect.height > 8 else { status = "框選範圍太小"; return }

        // Cropped vector PDF (keeps figures scalable in LaTeX and Keynote).
        // Works on a copy of the page, so the on-screen page keeps its bounds.
        guard let vecData = FigureClipboard.croppedPDF(page: page, rect: pageRect),
              let clip = PDFDocument(data: vecData)?.page(at: 0)
        else { status = "擷取失敗"; return }

        // 2x raster for markdown preview.
        let png2x = clip.thumbnail(of: CGSize(width: pageRect.width * 2, height: pageRect.height * 2),
                                   for: .cropBox)

        // Save both under one basename in the attachment folder.
        let d = UserDefaults.standard
        let folderName = (d.string(forKey: "attachmentFolder") ?? "Assets")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = folderName.isEmpty ? root : root.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = citekey.trimmingCharacters(in: .whitespacesAndNewlines)
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let base = "fig-\(key.isEmpty ? url.deletingPathExtension().lastPathComponent : key)-\(fmt.string(from: Date()))"
        let pngURL = dir.appendingPathComponent("\(base).png")
        let pdfURL = dir.appendingPathComponent("\(base).pdf")
        guard let tiff = png2x.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { status = "擷取失敗（無法轉圖）"; return }
        do { try png.write(to: pngURL) } catch { status = "存檔失敗：\(error.localizedDescription)"; return }
        try? vecData.write(to: pdfURL)

        // Embed markdown, with source attribution (generated content is English).
        let pageNo = (document?.index(for: page) ?? 0) + 1
        let source = key.isEmpty ? url.lastPathComponent : "[@\(key)]"
        let md = "\n![[\(pngURL.lastPathComponent)]]\n*Figure from \(source), p. \(pageNo)*\n"
        // Straight into the note being edited in the main window.
        NotificationCenter.default.post(name: .noteproInsertIntoNote, object: nil,
                                        userInfo: ["text": md])
        // The clipboard gets the figure itself, for ⌘V in Keynote (or Finder).
        let copied = FigureClipboard.copy(vecData, name: base)
        vault.refresh()
        status = copied
            ? "已插入 \(pngURL.lastPathComponent)，並複製 PDF（可直接貼進 Keynote）"
            : "已插入 \(pngURL.lastPathComponent)（複製 PDF 失敗）"
        // Capture mode stays ON so several figures can be grabbed in a row;
        // toggle it off (or press Esc mid-drag) when done.
    }

    /// Find the citekey for this PDF by looking for a literature note in the
    /// vault that references the file (frontmatter `pdf:` or anywhere in the
    /// body). Runs off-main; leaves `citekey` untouched when nothing matches or
    /// the user already picked one.
    func resolveCitekey(in vault: VaultModel) {
        guard citekey.isEmpty, let root = vault.rootURL else { return }
        let fileName = url.lastPathComponent
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles]) else { return }
            var found: String?
            var scanned = 0
            for case let f as URL in en where f.pathExtension.lowercased() == "md" {
                scanned += 1
                if scanned > 3000 { break }          // bound the walk on huge vaults
                guard let text = try? String(contentsOf: f, encoding: .utf8),
                      text.contains(fileName),
                      let key = IndexService.parseFrontmatterValue(text, key: "cite"),
                      !key.isEmpty else { continue }
                found = key
                break
            }
            guard let found else { return }
            DispatchQueue.main.async {
                guard let self, self.citekey.isEmpty else { return }
                self.citekey = found
                self.status = "已自動連結 [@\(found)]"
            }
        }
    }

    /// Highlight the current text selection (yellow), line by line.
    func highlightSelection() {
        guard let pv = pdfView, let sel = pv.currentSelection else { status = "先選取文字再標記"; return }
        var n = 0
        for line in sel.selectionsByLine() {
            guard let page = line.pages.first else { continue }
            let ann = PDFAnnotation(bounds: line.bounds(for: page), forType: .highlight, withProperties: nil)
            ann.color = NSColor.systemYellow.withAlphaComponent(0.45)
            page.addAnnotation(ann)
            n += 1
        }
        pv.clearSelection()
        status = n > 0 ? "已標記" : "沒有可標記的選取"
    }

    /// Write annotations back into the PDF file on disk.
    func saveAnnotations() {
        guard let doc = document else { return }
        status = doc.write(to: url) ? "標註已存回 PDF" : "存檔失敗"
    }

    /// Collect every highlight's text, in reading order (page, then top-down).
    private func collectHighlights() -> [(page: Int, text: String)] {
        guard let doc = document else { return [] }
        var out: [(Int, String)] = []
        for p in 0 ..< doc.pageCount {
            guard let page = doc.page(at: p) else { continue }
            let highs = page.annotations.filter { $0.type == "Highlight" || $0.type == "/Highlight" }
            let sorted = highs.sorted { $0.bounds.maxY > $1.bounds.maxY } // top-down
            for ann in sorted {
                let text = page.selection(for: ann.bounds)?.string?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !text.isEmpty { out.append((p + 1, text)) }
            }
        }
        return out
    }

    /// Search Zotero for a paper to attach (so the note links to a citekey).
    func searchZotero() {
        let q = zoteroQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        LibraryService.search(q) { [weak self] items in self?.zoteroResults = items }
    }

    /// Build a literature note from the highlights, linked to the PDF + citekey.
    @discardableResult
    func makeNote(in vault: VaultModel) -> URL? {
        let highs = collectHighlights()
        guard !highs.isEmpty else { status = "還沒有任何螢光標記"; return nil }
        guard let root = vault.rootURL else { status = "請先開啟資料夾"; return nil }

        let base = url.deletingPathExtension().lastPathComponent
        let key = citekey.trimmingCharacters(in: .whitespacesAndNewlines)
        var fm = "---\ntitle: \(base)\ntype: literature-note\n"
        if !key.isEmpty { fm += "cite: \(key)\n" }
        fm += "---\n\n"
        var body = "# \(base)\n\n[[\(url.lastPathComponent)]]"
        if !key.isEmpty { body += " · [@\(key)]" }
        body += "\n\n## 重點摘錄\n\n"
        for h in highs {
            body += "> [p.\(h.page)] \(h.text)\n\n"
        }

        let fmgr = FileManager.default
        var noteURL = root.appendingPathComponent("\(base).md")
        var i = 2
        while fmgr.fileExists(atPath: noteURL.path) {
            noteURL = root.appendingPathComponent("\(base) \(i).md"); i += 1
        }
        do {
            try (fm + body).write(to: noteURL, atomically: true, encoding: .utf8)
            saveAnnotations() // persist the highlights into the PDF too
            vault.refresh()
            status = "已建立文獻筆記：\(noteURL.lastPathComponent)（\(highs.count) 條摘錄）"
            return noteURL
        } catch {
            status = "建立筆記失敗：\(error.localizedDescription)"
            return nil
        }
    }
}

/// A trackpad pinch goes to PDFKit's own scroll view, not to
/// PDFView.magnify(with:), so "fit to window" (autoScales) stayed on and the
/// next layout fitted the page again: the zoom jumped back. `observe` calls
/// `zoomed` as that scroll view starts to magnify; keep the token.
enum PDFPinch {
    static func observe(_ view: PDFView, _ zoomed: @escaping () -> Void) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveMagnifyNotification,
                                               object: nil, queue: .main) { [weak view] n in
            guard let view, let sv = n.object as? NSView, sv.isDescendant(of: view) else { return }
            zoomed()
        }
    }
}

/// PDFView with a rubber-band figure-capture mode: while active, a drag draws
/// a selection rectangle instead of selecting text; releasing hands the rect
/// to `onCapture`. Escape (or the toolbar toggle) leaves the mode.
class CapturePDFView: PDFView {
    var captureActive: () -> Bool = { false }

    /// A pinch zooms and leaves "fit to window", so the zoom stays when
    /// the window, full screen or a sidebar changes the layout.
    override func magnify(with event: NSEvent) {
        if autoScales { autoScales = false }
        super.magnify(with: event)
    }
    override func smartMagnify(with event: NSEvent) {
        if autoScales { autoScales = false }
        super.smartMagnify(with: event)
    }
    private var pinch: NSObjectProtocol?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pinch == nil, window != nil {
            pinch = PDFPinch.observe(self) { [weak self] in if self?.autoScales == true { self?.autoScales = false } }
        }
    }
    deinit { pinch.map(NotificationCenter.default.removeObserver) }
    var onCapture: ((CGRect) -> Void)?

    private var dragStart: CGPoint?
    private let band: NSView = {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderColor = NSColor.controlAccentColor.cgColor
        v.layer?.borderWidth = 1.5
        v.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        v.isHidden = true
        return v
    }()

    private func ensureBand() {
        if band.superview !== self { addSubview(band) }
    }

    override func mouseDown(with event: NSEvent) {
        guard captureActive() else { return super.mouseDown(with: event) }
        ensureBand()
        dragStart = convert(event.locationInWindow, from: nil)
        band.frame = CGRect(origin: dragStart!, size: .zero)
        band.isHidden = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard captureActive(), let start = dragStart else { return super.mouseDragged(with: event) }
        let p = convert(event.locationInWindow, from: nil)
        band.frame = CGRect(x: min(start.x, p.x), y: min(start.y, p.y),
                            width: abs(p.x - start.x), height: abs(p.y - start.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard captureActive(), dragStart != nil else { return super.mouseUp(with: event) }
        dragStart = nil
        band.isHidden = true
        if band.frame.width > 6, band.frame.height > 6 { onCapture?(band.frame) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, captureActive() {   // Esc cancels the drag
            dragStart = nil; band.isHidden = true
        }
        super.keyDown(with: event)
    }
}

/// NSViewRepresentable wrapper around PDFView (selection + annotation enabled).
struct PDFKitView: NSViewRepresentable {
    let controller: PDFController
    @EnvironmentObject var vault: VaultModel
    func makeNSView(context: Context) -> PDFView {
        let v = CapturePDFView()
        v.autoScales = true
        v.displayMode = .singlePageContinuous
        v.displaysPageBreaks = true
        v.document = controller.document
        v.captureActive = { [weak controller] in controller?.captureMode ?? false }
        v.onCapture = { [weak controller, weak vault] rect in
            guard let vault else { return }
            controller?.captureRegion(rect, in: vault)
        }
        controller.pdfView = v
        return v
    }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

/// A paper-reading window: read a PDF, highlight, and turn highlights into a
/// literature note linked to a Zotero citekey. Closes the research loop
/// (read → highlight → note → cite).
struct PDFReaderView: View {
    @EnvironmentObject var vault: VaultModel
    @StateObject private var ctrl: PDFController

    init(url: URL) { _ctrl = StateObject(wrappedValue: PDFController(url: url)) }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            PDFKitView(controller: ctrl)
                .frame(minWidth: 480, minHeight: 400)
        }
        .navigationTitle(ctrl.url.lastPathComponent)
        .onAppear { ctrl.resolveCitekey(in: vault) }
    }

    private var toolbar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button { ctrl.highlightSelection() } label: { Label("螢光標記", systemImage: "highlighter") }
                Button { ctrl.saveAnnotations() } label: { Label("存標註", systemImage: "tray.and.arrow.down") }
                Divider().frame(height: 16)
                Button { ctrl.makeNote(in: vault) } label: { Label("建立文獻筆記", systemImage: "note.text.badge.plus") }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Toggle(isOn: $ctrl.captureMode) { Label(LZ("擷取圖"), systemImage: "crop") }
                    .toggleStyle(.button)
                    .help(LZ("開啟後在頁面上框選：存成 PNG＋向量 PDF，嵌入語法自動複製"))
                Spacer()
                Text(ctrl.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 6) {
                Image(systemName: "books.vertical").foregroundStyle(.secondary)
                TextField(LZ("連結論文庫的論文（搜尋作者/標題）…"), text: $ctrl.zoteroQuery)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                    .onSubmit { ctrl.searchZotero() }
                if !ctrl.citekey.isEmpty {
                    Text("已連結 [@\(ctrl.citekey)]").font(.caption).foregroundStyle(.blue)
                }
                if !ctrl.zoteroResults.isEmpty {
                    Menu("選擇 (\(ctrl.zoteroResults.count))") {
                        ForEach(ctrl.zoteroResults) { item in
                            Button("\(item.citekey) — \(item.title)") {
                                ctrl.citekey = item.citekey; ctrl.zoteroResults = []
                            }
                        }
                    }
                    .frame(maxWidth: 120)
                }
                Spacer()
            }
        }
        .padding(8)
    }
}
