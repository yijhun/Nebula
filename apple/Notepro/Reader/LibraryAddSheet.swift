import SwiftUI
import AppKit

/// What the Add sheet is doing. One paper at a time; dropped PDFs queue up.
@MainActor
final class LibraryAddModel: ObservableObject {
    @Published var input = ""
    @Published var results: [Paper] = []
    @Published var proposal: LibraryAdd.Proposal?
    @Published var busy = false
    @Published var message = ""
    @Published var downloadPDF = true
    /// The dropped PDF being identified, and the ones after it.
    @Published var pdfFile: URL?
    @Published var queue: [URL] = []
    /// Set when the dropped PDF shows no identifier: the user types one.
    @Published var askForIdentifier = false

    let store: PaperLibraryStore
    var onAdded: (String) -> Void = { _ in }

    init(store: PaperLibraryStore) { self.store = store }

    func reset() {
        input = ""; results = []; proposal = nil; busy = false; message = ""
        downloadPDF = true; pdfFile = nil; askForIdentifier = false
    }

    /// Dropped PDFs: identify the first, keep the rest for after it.
    func drop(_ urls: [URL]) {
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        guard let first = pdfs.first else { return }
        reset()
        queue = Array(pdfs.dropFirst())
        identify(first)
    }

    private func identify(_ url: URL) {
        pdfFile = url
        busy = true
        message = LZ("在 PDF 上找 DOI 或 arXiv 編號…")
        let store = store
        Task.detached(priority: .userInitiated) {
            let p = try? LibraryAdd.proposeForPDF(url, store: store, net: .live())
            await MainActor.run {
                self.busy = false
                guard let p else {
                    self.askForIdentifier = true
                    self.message = LZ("這個 PDF 上找不到 DOI 或 arXiv 編號。貼上它的 DOI、arXiv 編號、bibcode 或網址：")
                    return
                }
                self.proposal = p
                self.message = ""
            }
        }
    }

    /// Return in the field: an identifier is looked up; other words search
    /// ADS (or arXiv, without an ADS token).
    func submit() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        if let id = LibraryAdd.parse(text) { lookUp(id); return }
        if pdfFile != nil { message = LZ("看不出這是 DOI、arXiv 編號、bibcode 或網址"); return }
        busy = true; proposal = nil; results = []; message = ""
        if LiteratureSearch.adsToken.isEmpty {
            LiteratureSearch.arxiv(text) { [weak self] r in
                self?.busy = false; self?.results = r
                if r.isEmpty { self?.message = LZ("沒有結果") }
            }
        } else {
            LiteratureSearch.ads(text) { [weak self] result in
                self?.busy = false
                switch result {
                case .success(let r): self?.results = r; if r.isEmpty { self?.message = LZ("沒有結果") }
                case .failure(let e): self?.message = e.localizedDescription
                }
            }
        }
    }

    func pick(_ p: Paper) {
        let id: LibraryAdd.Identifier? = p.source == "ADS" ? .bibcode(p.identifier) : LibraryAdd.parse("arXiv:" + p.identifier)
        if let id { lookUp(id) }
    }

    func lookUp(_ id: LibraryAdd.Identifier) {
        busy = true; message = "\(LZ("查詢")) \(id.label)…"; proposal = nil
        let store = store, pdf = pdfFile
        Task.detached(priority: .userInitiated) {
            let result = Result { try LibraryAdd.propose(id, store: store, net: .live(), pdfFile: pdf) }
            await MainActor.run {
                self.busy = false
                switch result {
                case .success(let p):
                    self.proposal = p; self.message = ""; self.askForIdentifier = false
                case .failure(let e):
                    self.message = e.localizedDescription
                }
            }
        }
    }

    func commit() {
        guard let p = proposal, !busy else { return }
        busy = true; message = p.arxivPDF != nil && downloadPDF && p.pdfFile == nil ? LZ("下載 arXiv PDF…") : ""
        let store = store, download = downloadPDF
        Task.detached(priority: .userInitiated) {
            let result = Result { try LibraryAdd.commit(p, store: store, net: .live(), downloadPDF: download) }
            await MainActor.run {
                self.busy = false
                switch result {
                case .success(let folder):
                    LibraryFigures.extractInBackground(folder: folder, store: store)
                    self.onAdded(folder)
                    self.next()
                case .failure(let e):
                    self.message = e.localizedDescription
                }
            }
        }
    }

    /// The next dropped PDF, if any; else the sheet is done.
    @discardableResult
    func next() -> Bool {
        guard !queue.isEmpty else { reset(); return false }
        let url = queue.removeFirst()
        let rest = queue
        reset()
        queue = rest
        identify(url)
        return true
    }
}

/// Add a paper (PAPER-LIBRARY.md §4.6): paste an identifier or URL, or
/// search ADS / arXiv, or drop PDFs on the library. Shows exactly what will
/// be added, and whether the library already has it, before writing.
struct LibraryAddSheet: View {
    @ObservedObject var model: LibraryAddModel
    let onClose: () -> Void
    @FocusState private var fieldFocused: Bool

    static func summary(_ m: PaperMeta) -> String {
        let who = LibraryEntry.creatorLabel(m.bibliographic.creators)
        return "\(who) (\(m.year)) — \(LibraryEntry.plain(m.title))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.pdfFile == nil ? LZ("加入論文") : LZ("加入 PDF")).font(.headline)
                if let f = model.pdfFile {
                    Text(f.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if !model.queue.isEmpty {
                    Text("\(LZ("還有")) \(model.queue.count) \(LZ("個 PDF"))").font(.caption).foregroundStyle(.secondary)
                }
            }
            // With a PDF the field stays, so a wrong match can be replaced.
            HStack {
                TextField(model.pdfFile != nil ? LZ("DOI、arXiv 編號、bibcode 或網址")
                                               : LZ("DOI、arXiv 編號、bibcode、網址，或搜尋 ADS 的關鍵字"),
                          text: $model.input)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit { model.submit() }
                Button(LZ("查詢")) { model.submit() }.disabled(model.input.isEmpty || model.busy)
            }
            if !model.message.isEmpty || model.busy {
                HStack(spacing: 6) {
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let p = model.proposal {
                proposalView(p)
            } else if !model.results.isEmpty {
                List(model.results) { r in
                    Button { model.pick(r) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).lineLimit(2)
                            Text("\(r.authorLine) (\(r.year)) · \(r.source) \(r.identifier)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .frame(minHeight: 220)
            }
            HStack {
                if model.pdfFile != nil, !model.queue.isEmpty {
                    Button(LZ("略過這個 PDF")) { model.next() }
                }
                Spacer()
                Button(LZ("關閉"), action: onClose).keyboardShortcut(.cancelAction)
                if let p = model.proposal {
                    Button(addLabel(p)) { model.commit() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy || (p.duplicate != nil && (p.duplicateHasPDF || p.pdfFile == nil)))
                }
            }
        }
        .padding(16)
        .frame(width: 560)
        .onAppear { fieldFocused = true }
    }

    private func addLabel(_ p: LibraryAdd.Proposal) -> String {
        if p.duplicate != nil { return LZ("把 PDF 加到這篇") }
        return LZ("加入論文庫")
    }

    @ViewBuilder private func proposalView(_ p: LibraryAdd.Proposal) -> some View {
        let m = p.meta
        let f = m.bibliographic.fields
        VStack(alignment: .leading, spacing: 6) {
            Text(LibraryEntry.plain(m.title)).font(.title3).fixedSize(horizontal: false, vertical: true)
            Text(m.bibliographic.creators.prefix(6).map { "\($0.given) \($0.family)" }.joined(separator: ", ")
                 + (m.bibliographic.creators.count > 6 ? " et al." : ""))
                .foregroundStyle(.secondary).lineLimit(2)
            let journal = LibraryEntry.journal(f["publicationTitle"] ?? f["proceedingsTitle"] ?? f["bookTitle"] ?? f["repository"] ?? "")
            Text([m.year, journal, f["volume"].map { "\(LZ("卷")) \($0)" }, f["pages"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.callout)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                GridRow { Text("citekey").foregroundStyle(.secondary); Text(m.citekey).monospaced().textSelection(.enabled) }
                if let d = m.ids.doi { GridRow { Text("DOI").foregroundStyle(.secondary); Text(d).monospaced() } }
                if let a = m.ids.arxiv { GridRow { Text("arXiv").foregroundStyle(.secondary); Text(a).monospaced() } }
                if let b = m.ids.bibcode { GridRow { Text("ADS").foregroundStyle(.secondary); Text(b).monospaced() } }
                GridRow { Text(LZ("資料來源")).foregroundStyle(.secondary); Text(p.source) }
            }
            .font(.callout)
            Divider()
            if !p.titleMatchesPDF {
                Label(LZ("PDF 第一頁的標題和這筆資料對不太上：可能找到的是別篇的編號。不對的話在上面貼正確的 DOI 或 arXiv 編號。"),
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let dup = p.duplicate {
                let key = model.store.meta(folder: dup)?.citekey ?? dup
                if p.pdfFile != nil && !p.duplicateHasPDF {
                    Label("\(LZ("論文庫已經有這篇，但沒有 PDF")) [@\(key)]", systemImage: "doc.badge.plus")
                } else {
                    Label("\(LZ("論文庫已經有這篇")) [@\(key)]", systemImage: "checkmark.circle").foregroundStyle(.orange)
                }
            } else if let f = p.pdfFile {
                Label("PDF: \(f.lastPathComponent)", systemImage: "doc.richtext")
            } else if p.arxivPDF != nil {
                Toggle(LZ("從 arXiv 下載 PDF"), isOn: $model.downloadPDF)
            } else {
                Label(LZ("沒有可下載的 PDF：之後把 PDF 拖到論文庫就會接上"), systemImage: "doc").foregroundStyle(.secondary)
            }
        }
    }
}
