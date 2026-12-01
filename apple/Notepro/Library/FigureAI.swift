import Foundation
import PDFKit
import AppKit

// Local models for figures (PAPER-LIBRARY.md §7.2, §7.4), through Ollama:
// - a coarse class for every figure from the vision model (gemma4), stored
//   in figures.json;
// - caption embeddings (nomic-embed-text) for search by meaning, kept in a
//   cache that can be rebuilt.
// Nothing leaves the machine.

enum FigureVision {
    static let classes = ["sky map", "data plot", "spectrum", "schematic", "other"]
    static var model: String { UserDefaults.standard.string(forKey: "figureVisionModel") ?? "gemma4:latest" }
    static let base = URL(string: "http://localhost:11434")!

    /// The figure as a PNG no larger than `maxSide`, for the model.
    static func png(_ f: LibraryFigure, pdf: PDFDocument, maxSide: CGFloat = 768) -> Data? {
        guard f.located, let page = pdf.page(at: f.page) else { return nil }
        let r = ReaderAnnotations.rect(f.rect)
        guard r.width > 4, r.height > 4 else { return nil }
        let scale = min(3, maxSide / max(r.width, r.height))
        let size = NSSize(width: r.width * scale, height: r.height * scale)
        let img = NSImage(size: size)
        img.lockFocus()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(origin: .zero, size: size))
            ctx.scaleBy(x: scale, y: scale); ctx.translateBy(x: -r.minX, y: -r.minY)
            page.draw(with: .cropBox, to: ctx)
        }
        img.unlockFocus()
        guard let t = img.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:])
    }

    /// Turns a model's answer into one of `classes`.
    static func parse(_ answer: String) -> String? {
        let a = answer.lowercased()
        if a.contains("sky") || a.contains("map") || a.contains("image") { return "sky map" }
        if a.contains("spectr") { return "spectrum" }
        if a.contains("schematic") || a.contains("diagram of") || a.contains("cartoon") { return "schematic" }
        if a.contains("plot") || a.contains("graph") || a.contains("chart") { return "data plot" }
        if a.contains("other") { return "other" }
        return nil
    }

    typealias Ask = (_ png: Data) throws -> String

    /// One call to Ollama, waiting for the answer. Temperature 0, no thinking.
    static func liveAsk() -> Ask {
        { png in
            var req = URLRequest(url: base.appendingPathComponent("api/generate"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.timeoutInterval = 120
            let prompt = """
            This is a figure from an astronomy paper. Which one of these best describes it: \
            sky map (an image or map of the sky or of a source, with RA/Dec or offset axes), \
            data plot (a graph of measured or modelled quantities), spectrum (intensity against \
            frequency, velocity or wavelength), schematic (a drawing or cartoon), other. \
            Answer with the class name only.
            """
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "model": model, "prompt": prompt, "images": [png.base64EncodedString()],
                "stream": false, "think": false, "options": ["temperature": 0],
            ])
            var out: Result<String, Error> = .failure(URLError(.cannotConnectToHost))
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { data, _, err in
                defer { done.signal() }
                if let err { out = .failure(err); return }
                let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                out = .success(obj?["response"] as? String ?? "")
            }.resume()
            done.wait()
            return try out.get()
        }
    }

    static var available: Bool {
        var req = URLRequest(url: base.appendingPathComponent("api/tags")); req.timeoutInterval = 2
        var ok = false
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, _, _ in
            defer { done.signal() }
            let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["models"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String } ?? []
            ok = names.contains(model) || names.contains(model + ":latest")
        }.resume()
        done.wait()
        return ok
    }

    struct Outcome { var classified = 0, failed = 0, papers = 0 }

    /// Gives every located figure (not tables) without a class one. Writes
    /// each paper's figures.json as it goes, so it can be stopped.
    @discardableResult
    static func classify(store: PaperLibraryStore, apply: Bool, limit: Int = .max, only: Set<String>? = nil,
                         ask: Ask = liveAsk(), progress: ((Int) -> Void)? = nil) -> Outcome {
        var r = Outcome()
        for p in store.allPapers() where only?.contains(p.folder) ?? true {
            guard r.classified + r.failed < limit, let name = p.meta.pdf else { continue }
            let url = store.folder(p.folder).appendingPathComponent("figures.json")
            guard var figs = store.read([LibraryFigure].self, from: url),
                  figs.contains(where: { $0.located && !$0.isTable && $0.coarse == nil }),
                  let doc = PDFDocument(url: store.folder(p.folder).appendingPathComponent(name)) else { continue }
            r.papers += 1
            var changed = false
            for i in figs.indices where figs[i].located && !figs[i].isTable && figs[i].coarse == nil {
                guard r.classified + r.failed < limit else { break }
                guard let png = png(figs[i], pdf: doc), let answer = try? ask(png), let c = parse(answer) else {
                    r.failed += 1; continue
                }
                figs[i].coarse = c
                changed = true
                r.classified += 1
                progress?(r.classified)
            }
            if apply, changed { try? store.write(figs, to: url) }
        }
        if apply, r.classified > 0 { LibraryAdd.notifyChanged() }
        return r
    }
}

/// Caption embeddings for search by meaning. Vectors are kept per caption
/// text (a hash of it) in Caches/Nebula/figure-embeddings.bin, so only new
/// or changed captions are embedded.
final class FigureEmbeddings: @unchecked Sendable {
    static let shared = FigureEmbeddings()
    private let lock = NSLock()
    private var vectors: [UInt64: [Float]] = [:]
    private var loaded = false
    private let file: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Nebula", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("figure-embeddings.bin")
    }()

    static func text(_ f: LibraryFigure) -> String { "\(f.label). \(f.caption)" }

    static func hash(_ s: String) -> UInt64 {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return h
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let d = try? Data(contentsOf: file), d.count >= 8 else { return }
        // Layout: count, dim, then (hash, dim floats) per entry.
        d.withUnsafeBytes { raw in
            let count = Int(raw.load(fromByteOffset: 0, as: UInt32.self))
            let dim = Int(raw.load(fromByteOffset: 4, as: UInt32.self))
            var o = 8
            for _ in 0..<count where o + 8 + dim * 4 <= d.count {
                let h = raw.loadUnaligned(fromByteOffset: o, as: UInt64.self); o += 8
                var v = [Float](repeating: 0, count: dim)
                for k in 0..<dim { v[k] = raw.loadUnaligned(fromByteOffset: o + 4 * k, as: Float.self) }
                o += 4 * dim
                vectors[h] = v
            }
        }
    }

    private func save() {
        guard let dim = vectors.first?.value.count else { return }
        var d = Data()
        var c = UInt32(vectors.count), m = UInt32(dim)
        d.append(Data(bytes: &c, count: 4)); d.append(Data(bytes: &m, count: 4))
        for (h, v) in vectors where v.count == dim {
            var hh = h
            d.append(Data(bytes: &hh, count: 8))
            v.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        }
        try? d.write(to: file, options: .atomic)
    }

    /// How many of these captions still need a vector.
    func missing(_ figs: [LibraryFigure]) -> Int {
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return Set(figs.filter { !$0.caption.isEmpty }.map { Self.hash(Self.text($0)) }).subtracting(vectors.keys).count
    }

    /// Embeds the captions that have no vector yet, in batches. Blocking.
    func update(_ figs: [LibraryFigure], progress: ((Int, Int) -> Void)? = nil) throws {
        lock.lock(); loadIfNeeded()
        var todo: [(UInt64, String)] = []
        var seen = Set<UInt64>()
        for f in figs where !f.caption.isEmpty {
            let t = Self.text(f), h = Self.hash(t)
            if vectors[h] == nil, seen.insert(h).inserted { todo.append((h, t)) }
        }
        lock.unlock()
        guard !todo.isEmpty else { return }
        var done = 0
        for start in stride(from: 0, to: todo.count, by: 64) {
            let part = Array(todo[start..<min(start + 64, todo.count)])
            let vecs = try Self.embedSync(part.map { "search_document: " + String($0.1.prefix(2000)) })
            lock.lock()
            for (i, v) in vecs.enumerated() where i < part.count { vectors[part[i].0] = v }
            lock.unlock()
            done += part.count
            progress?(done, todo.count)
        }
        lock.lock(); save(); lock.unlock()
    }

    static func embedSync(_ texts: [String]) throws -> [[Float]] {
        var out: Swift.Result<[[Float]], Error> = .failure(URLError(.unknown))
        let done = DispatchSemaphore(value: 0)
        EmbeddingService.embed(texts) { out = $0; done.signal() }
        done.wait()
        return try out.get()
    }

    /// Similarity of every figure's caption to the query (0 when it has no
    /// vector), keyed by the caption hash.
    func scores(query: String) throws -> [UInt64: Float] {
        guard let q = try Self.embedSync(["search_query: " + query]).first else { return [:] }
        let qn = sqrt(q.reduce(0) { $0 + $1 * $1 })
        lock.lock(); defer { lock.unlock() }
        var out: [UInt64: Float] = [:]
        for (h, v) in vectors where v.count == q.count {
            var dot: Float = 0, n: Float = 0
            for k in 0..<v.count { dot += v[k] * q[k]; n += v[k] * v[k] }
            out[h] = dot / max(1e-6, sqrt(n) * qn)
        }
        return out
    }
}
