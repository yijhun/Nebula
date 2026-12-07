import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// Overlay (PAPER-LIBRARY.md §7.5): figures from papers, or the user's own
// images, stacked as layers with their backgrounds removed, lined up by two
// points (axis ticks, a star, a source peak) and exported as one picture or
// layer by layer for Keynote.

/// Where a layer's picture comes from.
enum OverlaySource: Codable, Hashable {
    /// A figure in the library: its paper folder, page and region (PDF
    /// points, bottom-left origin, as in figures.json).
    case figure(folder: String, page: Int, rect: [Double], label: String, cite: String)
    /// A file the user dropped in, copied into `OverlayModel.filesDir`.
    case file(String)
}

/// Layer → canvas: scale (x and y apart, for plots with other axes), turn,
/// then move. Canvas and layer coordinates are points, y down.
struct OverlayTransform: Codable, Equatable, Hashable {
    var tx: Double = 0
    var ty: Double = 0
    var sx: Double = 1
    var sy: Double = 1
    var rotation: Double = 0        // radians

    var affine: CGAffineTransform {
        let c = cos(rotation), s = sin(rotation)
        return CGAffineTransform(a: CGFloat(sx * c), b: CGFloat(sx * s), c: CGFloat(-sy * s), d: CGFloat(sy * c),
                                 tx: CGFloat(tx), ty: CGFloat(ty))
    }
    func apply(_ p: CGPoint) -> CGPoint { p.applying(affine) }
    func invert(_ p: CGPoint) -> CGPoint { p.applying(affine.inverted()) }
}

enum OverlayBlend: String, Codable, CaseIterable, Hashable {
    case normal, multiply, screen, darken, lighten, difference

    var cg: CGBlendMode {
        switch self {
        case .normal: return .normal
        case .multiply: return .multiply
        case .screen: return .screen
        case .darken: return .darken
        case .lighten: return .lighten
        case .difference: return .difference
        }
    }
    var title: String {
        switch self {
        case .normal: return LZ("正常")
        case .multiply: return LZ("色彩增值（白色變透明）")
        case .screen: return LZ("濾色（黑色變透明）")
        case .darken: return LZ("變暗")
        case .lighten: return LZ("變亮")
        case .difference: return LZ("差異化（看對齊）")
        }
    }
}

struct OverlayLayer: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var source: OverlaySource
    var name: String
    /// The part of the source shown, 0…1 from its top left.
    var crop: [Double] = [0, 0, 1, 1]
    var matte = MatteSettings()
    var opacity: Double = 1
    var blend: OverlayBlend = .normal
    var visible = true
    /// Size of the cropped picture in its own points.
    var width: Double
    var height: Double
    var transform = OverlayTransform()

    var cropRect: CGRect { CGRect(x: crop[0], y: crop[1], width: crop[2], height: crop[3]) }
    var size: CGSize { CGSize(width: width, height: height) }

    /// The layer's corners on the canvas, clockwise from its top left.
    var corners: [CGPoint] {
        [CGPoint.zero, CGPoint(x: width, y: 0), CGPoint(x: width, y: height), CGPoint(x: 0, y: height)].map(transform.apply)
    }
    var bounds: CGRect {
        let c = corners
        let xs = c.map(\.x), ys = c.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }
    func contains(_ canvas: CGPoint) -> Bool {
        let p = transform.invert(canvas)
        return p.x >= 0 && p.y >= 0 && p.x <= width && p.y <= height
    }
    /// How many canvas points one of the layer's points becomes.
    var canvasScale: Double { max(abs(transform.sx), abs(transform.sy)) }
}

// MARK: - Two-point alignment

enum OverlayAlign {
    enum Mode: String, CaseIterable { case axes, similarity }

    /// Move and scale a layer so its points p1, p2 (layer points) land on
    /// q1, q2 (canvas points). `.axes` scales x and y apart and does not
    /// turn: for plots and maps whose axes are already upright. When the two
    /// points share an x (or a y), that axis takes the other's scale.
    static func transform(_ mode: Mode, p1: CGPoint, p2: CGPoint, q1: CGPoint, q2: CGPoint) -> OverlayTransform? {
        let dp = CGPoint(x: p2.x - p1.x, y: p2.y - p1.y), dq = CGPoint(x: q2.x - q1.x, y: q2.y - q1.y)
        let lp = hypot(dp.x, dp.y), lq = hypot(dq.x, dq.y)
        guard lp > 1e-9, lq > 1e-9 else { return nil }
        switch mode {
        case .axes:
            // An axis is usable when the points are apart along it by at
            // least 5 % of their distance.
            let okX = abs(dp.x) >= 0.05 * lp && abs(dq.x) >= 0.05 * lq
            let okY = abs(dp.y) >= 0.05 * lp && abs(dq.y) >= 0.05 * lq
            var sx = okX ? Double(dq.x / dp.x) : nil
            var sy = okY ? Double(dq.y / dp.y) : nil
            if sx == nil, let y = sy { sx = abs(y) }
            if sy == nil, let x = sx { sy = abs(x) }
            guard let fx = sx, let fy = sy else { return nil }
            return OverlayTransform(tx: Double(q1.x) - fx * Double(p1.x), ty: Double(q1.y) - fy * Double(p1.y), sx: fx, sy: fy, rotation: 0)
        case .similarity:
            let s = Double(lq / lp)
            let r = Double(atan2(dq.y, dq.x) - atan2(dp.y, dp.x))
            var t = OverlayTransform(tx: 0, ty: 0, sx: s, sy: s, rotation: r)
            let m = t.apply(p1)
            t.tx = Double(q1.x - m.x); t.ty = Double(q1.y - m.y)
            return t
        }
    }
}

// MARK: - Rendering

enum OverlayRender {

    /// The source's picture for `crop`, at `ppp` pixels per point (capped at
    /// `maxSide` pixels), and the cropped size in points.
    static func base(_ src: OverlaySource, crop: CGRect, ppp: CGFloat, maxSide: CGFloat,
                     store: PaperLibraryStore, filesDir: URL) -> (CGImage, CGSize)? {
        func fromPDF(_ page: PDFPage, full: CGRect) -> (CGImage, CGSize)? {
            let sub = CGRect(x: full.minX + crop.minX * full.width, y: full.maxY - crop.maxY * full.height,
                             width: crop.width * full.width, height: crop.height * full.height)
            guard let img = FigureMatte.render(page: page, rect: sub, scale: ppp, maxSide: maxSide) else { return nil }
            return (img, sub.size)
        }
        switch src {
        case let .figure(folder, page, rect, _, _):
            guard rect.count == 4, let m = store.meta(folder: folder), let name = m.pdf,
                  let doc = PDFDocument(url: store.folder(folder).appendingPathComponent(name)),
                  let p = doc.page(at: page) else { return nil }
            return withExtendedLifetime(doc) { fromPDF(p, full: ReaderAnnotations.rect(rect)) }
        case let .file(name):
            let url = filesDir.appendingPathComponent(name)
            if url.pathExtension.lowercased() == "pdf" {
                guard let doc = PDFDocument(url: url), let p = doc.page(at: 0) else { return nil }
                return withExtendedLifetime(doc) { fromPDF(p, full: p.bounds(for: .cropBox)) }
            }
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let full = CGImageSourceCreateImageAtIndex(src, 0, nil),
                  let img = FigureMatte.crop(full, crop) else { return nil }
            let size = CGSize(width: CGFloat(full.width) * crop.width, height: CGFloat(full.height) * crop.height)
            // Scale down to what was asked for.
            let want = min(ppp, maxSide / max(size.width, size.height, 1))
            if want < 0.99, let small = scaled(img, by: want * size.width / CGFloat(img.width)) { return (small, size) }
            return (img, size)
        }
    }

    static func scaled(_ img: CGImage, by k: CGFloat) -> CGImage? {
        let w = max(1, Int(CGFloat(img.width) * k)), h = max(1, Int(CGFloat(img.height) * k))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// The layer's picture with its background removed. Subject mode that
    /// finds nothing gives the picture unchanged and `lifted == false`.
    static func layerImage(_ l: OverlayLayer, ppp: CGFloat, maxSide: CGFloat,
                           store: PaperLibraryStore, filesDir: URL) -> (base: CGImage, matted: CGImage, lifted: Bool)? {
        guard let (img, _) = base(l.source, crop: l.cropRect, ppp: ppp, maxSide: maxSide, store: store, filesDir: filesDir) else { return nil }
        if let m = FigureMatte.apply(l.matte, to: img) { return (img, m, true) }
        return (img, img, false)
    }

    /// Draw the layers, bottom first, into a context whose user space is the
    /// canvas (points, y down). Shared by the screen, PNG and PDF.
    static func draw(_ layers: [(OverlayLayer, CGImage)], in ctx: CGContext) {
        for (l, img) in layers where l.visible {
            ctx.saveGState()
            ctx.setAlpha(CGFloat(l.opacity))
            ctx.setBlendMode(l.blend.cg)
            ctx.interpolationQuality = .high
            ctx.concatenate(l.transform.affine)
            ctx.translateBy(x: 0, y: CGFloat(l.height))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: l.width, height: l.height))
            ctx.restoreGState()
        }
    }

    static func bounds(_ layers: [OverlayLayer]) -> CGRect? {
        let shown = layers.filter(\.visible)
        guard let first = shown.first else { return nil }
        return shown.dropFirst().reduce(first.bounds) { $0.union($1.bounds) }
    }

    /// The composite as one bitmap, its long side `longSide` pixels, with a
    /// clear background (or `background`).
    static func composite(_ layers: [OverlayLayer], longSide: CGFloat, background: CGColor? = nil,
                          store: PaperLibraryStore, filesDir: URL) -> CGImage? {
        guard let box = bounds(layers), box.width > 0, box.height > 0 else { return nil }
        let k = longSide / max(box.width, box.height)
        let w = max(1, Int((box.width * k).rounded())), h = max(1, Int((box.height * k).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background { ctx.setFillColor(background); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: k, y: -k)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        draw(full(layers, k: k, store: store, filesDir: filesDir), in: ctx)
        return ctx.makeImage()
    }

    /// The composite as a one-page PDF the size of the canvas (the pictures
    /// inside are bitmaps at `k` pixels per canvas point).
    static func compositePDF(_ layers: [OverlayLayer], k: CGFloat = 4, store: PaperLibraryStore, filesDir: URL) -> Data? {
        guard let box = bounds(layers), box.width > 0, box.height > 0 else { return nil }
        let data = NSMutableData()
        var media = CGRect(origin: .zero, size: box.size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else { return nil }
        ctx.beginPDFPage(nil)
        ctx.translateBy(x: 0, y: box.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -box.minX, y: -box.minY)
        draw(full(layers, k: k, store: store, filesDir: filesDir), in: ctx)
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// Each visible layer rendered for `k` pixels per canvas point.
    private static func full(_ layers: [OverlayLayer], k: CGFloat, store: PaperLibraryStore, filesDir: URL) -> [(OverlayLayer, CGImage)] {
        layers.filter(\.visible).compactMap { l in
            layerImage(l, ppp: k * CGFloat(l.canvasScale), maxSide: 8000, store: store, filesDir: filesDir).map { (l, $0.matted) }
        }
    }
}

// MARK: - Pasteboard

enum OverlayClipboard {
    /// Write a temp file (PNG or PDF) named `name` and return its URL.
    static func tempFile(_ data: Data, name: String, ext: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("np-figure-overlay", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent(safe).appendingPathExtension(ext)
        do { try data.write(to: url) } catch { return nil }
        return url
    }

    /// PNG data and its file URL on the pasteboard, so Keynote pastes the
    /// picture with its transparency.
    @discardableResult
    static func copyPNG(_ image: CGImage, name: String, to pb: NSPasteboard = .general) -> Bool {
        guard let data = FigureMatte.png(image) else { return false }
        return copyPNG(data: data, name: name, to: pb)
    }

    @discardableResult
    static func copyPNG(data: Data, name: String, to pb: NSPasteboard = .general) -> Bool {
        guard let url = tempFile(data, name: name, ext: "png") else { return false }
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        item.setString(url.absoluteString, forType: .fileURL)
        pb.clearContents()
        return pb.writeObjects([item])
    }
}

// MARK: - Model

@MainActor
final class OverlayModel: ObservableObject {
    static let shared = OverlayModel()

    enum Tool: String, CaseIterable { case move, pick, crop }
    enum Backdrop: String, CaseIterable {
        case checker, white, black, slate
        var color: NSColor? {
            switch self {
            case .checker: return nil
            case .white: return .white
            case .black: return .black
            case .slate: return NSColor(srgbRed: 0.16, green: 0.17, blue: 0.2, alpha: 1)
            }
        }
        var title: String {
            switch self {
            case .checker: return LZ("棋盤格")
            case .white: return LZ("白")
            case .black: return LZ("黑")
            case .slate: return LZ("深灰")
            }
        }
    }

    @Published var layers: [OverlayLayer] = [] { didSet { if layers != oldValue { save() } } }
    @Published var selected: UUID?
    @Published var tool: Tool = .move
    @Published var backdrop: Backdrop = Backdrop(rawValue: UserDefaults.standard.string(forKey: "overlayBackdrop") ?? "") ?? .checker {
        didSet { if !defaultsKey.isEmpty { UserDefaults.standard.set(backdrop.rawValue, forKey: "overlayBackdrop") } }
    }
    @Published var exportLongSide: Int = OverlayModel.savedLongSide {
        didSet { if !defaultsKey.isEmpty { UserDefaults.standard.set(exportLongSide, forKey: "overlayExportLongSide") } }
    }
    /// Pictures on screen: background removed, and as rendered (for picking
    /// colours). Long side about `previewSide` pixels.
    @Published private(set) var previews: [UUID: CGImage] = [:]
    @Published private(set) var bases: [UUID: CGImage] = [:]
    @Published private(set) var busy = Set<UUID>()
    /// Layers whose subject mode found no subject.
    @Published private(set) var noSubject = Set<UUID>()
    @Published var status = ""
    /// Bumped to ask the canvas to fit everything in view.
    @Published var fitRequest = 0

    let store: PaperLibraryStore
    let filesDir: URL
    /// Long side of exported pictures, in pixels (3000 unless changed).
    nonisolated static var savedLongSide: Int {
        (UserDefaults.standard.object(forKey: "overlayExportLongSide") as? Int).map { max(800, $0) } ?? 3000
    }
    private let defaultsKey: String
    static let previewSide: CGFloat = 1800
    private var tokens: [UUID: UUID] = [:]
    private var rendered: [UUID: (crop: [Double], matte: MatteSettings, source: OverlaySource)] = [:]

    init(store: PaperLibraryStore = PaperLibraryStore(root: PaperLibraryStore.defaultRoot),
         filesDir: URL? = nil, defaultsKey: String = "overlayLayers") {
        self.store = store
        self.defaultsKey = defaultsKey
        self.filesDir = filesDir ?? {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Nebula", isDirectory: true)
                .appendingPathComponent("Overlay", isDirectory: true)
        }()
        try? FileManager.default.createDirectory(at: self.filesDir, withIntermediateDirectories: true)
        if !defaultsKey.isEmpty, let data = UserDefaults.standard.data(forKey: defaultsKey),
           let saved = try? JSONDecoder().decode([OverlayLayer].self, from: data) {
            layers = saved
            selected = saved.last?.id
            saved.forEach { refresh($0.id) }
        }
    }

    private func save() {
        guard !defaultsKey.isEmpty, let data = try? JSONEncoder().encode(layers) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    func layer(_ id: UUID?) -> OverlayLayer? { id.flatMap { i in layers.first { $0.id == i } } }
    var current: OverlayLayer? { layer(selected) }

    // MARK: adding

    /// A library figure as a new top layer; white made transparent.
    func add(_ g: GalleryFigure) {
        guard g.fig.located else { status = LZ("這張圖還沒有框出位置，沒辦法疊圖"); return }
        let r = ReaderAnnotations.rect(g.fig.rect)
        let src = OverlaySource.figure(folder: g.folder, page: g.fig.page, rect: g.fig.rect, label: g.fig.label, cite: g.cite)
        // Already a layer (the board sent twice): select it instead.
        if let old = layers.first(where: { $0.source == src }) { selected = old.id; return }
        insert(OverlayLayer(source: src, name: "\(g.cite) · \(g.fig.label)", width: Double(r.width), height: Double(r.height)))
    }

    /// A file the user dropped (PNG, JPEG, TIFF, PDF…): copied in, so the
    /// layer still opens after the original moves.
    @discardableResult
    func addFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let name = "\(UUID().uuidString).\(ext.isEmpty ? "png" : ext)"
        let dest = filesDir.appendingPathComponent(name)
        do { try FileManager.default.copyItem(at: url, to: dest) } catch { status = LZ("讀不到這個檔案"); return false }
        guard let (_, size) = OverlayRender.base(.file(name), crop: CGRect(x: 0, y: 0, width: 1, height: 1), ppp: 0.05, maxSide: 64,
                                                 store: store, filesDir: filesDir) else {
            try? FileManager.default.removeItem(at: dest)
            status = LZ("讀不到這個檔案"); return false
        }
        var l = OverlayLayer(source: .file(name), name: url.deletingPathExtension().lastPathComponent,
                             width: Double(size.width), height: Double(size.height))
        // A photo or an image of the sky: no white to remove by default.
        if ext != "pdf" { l.matte.mode = .none }
        insert(l)
        return true
    }

    private func insert(_ new: OverlayLayer) {
        var l = new
        // Start at the bottom layer's width, at its top left.
        if let ref = layers.first {
            let b = ref.bounds
            let k = Double(b.width) / max(l.width, 1)
            l.transform = OverlayTransform(tx: Double(b.minX), ty: Double(b.minY), sx: k, sy: k)
        }
        layers.append(l)
        selected = l.id
        refresh(l.id)
        fitRequest += 1
        status = ""
    }

    // MARK: editing

    func update(_ id: UUID, _ change: (inout OverlayLayer) -> Void) {
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return }
        var l = layers[i]
        change(&l)
        guard l != layers[i] else { return }
        layers[i] = l
        if let r = rendered[id], r.crop == l.crop, r.matte == l.matte, r.source == l.source { return }
        refresh(id)
    }

    func remove(_ id: UUID) {
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return }
        let l = layers.remove(at: i)
        previews[id] = nil; bases[id] = nil; rendered[id] = nil; tokens[id] = nil
        if case let .file(name) = l.source, !layers.contains(where: { $0.source == l.source }) {
            try? FileManager.default.removeItem(at: filesDir.appendingPathComponent(name))
        }
        if selected == id { selected = layers.indices.contains(i) ? layers[i].id : layers.last?.id }
    }

    func removeAll() { layers.map(\.id).forEach(remove) }

    /// Up = towards the top of the stack.
    func move(_ id: UUID, up: Bool) {
        guard let i = layers.firstIndex(where: { $0.id == id }) else { return }
        let j = up ? i + 1 : i - 1
        guard layers.indices.contains(j) else { return }
        layers.swapAt(i, j)
    }

    func duplicate(_ id: UUID) {
        guard var l = layer(id) else { return }
        l.id = UUID()
        l.transform.tx += 12; l.transform.ty += 12
        layers.append(l)
        selected = l.id
        refresh(l.id)
    }

    /// Same width as `ref`, at its top left.
    func matchWidth(_ id: UUID, to ref: UUID) {
        guard let r = layer(ref), let l = layer(id) else { return }
        let b = r.bounds
        let k = Double(b.width) / max(l.width, 1)
        update(id) { $0.transform = OverlayTransform(tx: Double(b.minX), ty: Double(b.minY), sx: k, sy: k, rotation: 0) }
    }

    /// Keep only `local` (layer points) of the layer, where it is now.
    func crop(_ id: UUID, to local: CGRect) {
        guard let l = layer(id) else { return }
        let r = local.intersection(CGRect(origin: .zero, size: l.size))
        guard r.width > 2, r.height > 2 else { return }
        let c = l.cropRect
        let W = CGFloat(l.width), H = CGFloat(l.height)
        let n = CGRect(x: c.minX + r.minX / W * c.width, y: c.minY + r.minY / H * c.height,
                       width: r.width / W * c.width, height: r.height / H * c.height)
        let origin = l.transform.apply(r.origin)
        update(id) { x in
            x.crop = [n.minX, n.minY, n.width, n.height].map(Double.init)
            x.width = Double(r.width); x.height = Double(r.height)
            x.transform.tx = Double(origin.x); x.transform.ty = Double(origin.y)
            // Picked points move with the crop; those cut away are dropped.
            x.matte.seeds = x.matte.seeds.compactMap { s in
                guard s.count == 2 else { return nil }
                let p = CGPoint(x: s[0] * l.width, y: s[1] * l.height)
                guard r.contains(p) else { return nil }
                return [Double((p.x - r.minX) / r.width), Double((p.y - r.minY) / r.height)]
            }
        }
    }

    /// Back to the whole figure, where it is now.
    func uncrop(_ id: UUID) {
        guard let l = layer(id), l.crop != [0, 0, 1, 1] else { return }
        let c = l.cropRect
        let fullW = l.width / Double(c.width), fullH = l.height / Double(c.height)
        let origin = l.transform.apply(CGPoint(x: -Double(c.minX) * fullW, y: -Double(c.minY) * fullH))
        update(id) { x in
            x.crop = [0, 0, 1, 1]
            x.width = fullW; x.height = fullH
            x.transform.tx = Double(origin.x); x.transform.ty = Double(origin.y)
            x.matte.seeds = x.matte.seeds.map { s in
                [Double(c.minX) + s[0] * Double(c.width), Double(c.minY) + s[1] * Double(c.height)]
            }
        }
    }

    /// The eyedropper: the colour at `p` (0…1 in the layer) becomes the one
    /// made transparent. `add` keeps earlier points (shift-click).
    func pick(_ id: UUID, at p: CGPoint, add: Bool) {
        guard let base = bases[id] else { return }
        let rgb = FigureMatte.color(at: p, in: base)
        update(id) { l in
            if add && l.matte.mode == .color {
                l.matte.seeds.append([Double(p.x), Double(p.y)])
            } else {
                // The first pick floods from the click (black inside a
                // source stays); a later pick keeps the user's choice.
                if l.matte.mode != .color || l.matte.seeds.isEmpty { l.matte.contiguous = true }
                l.matte.mode = .color
                l.matte.key = rgb
                l.matte.seeds = [[Double(p.x), Double(p.y)]]
            }
        }
    }

    // MARK: rendering

    func refresh(_ id: UUID) {
        guard let l = layer(id) else { return }
        let token = UUID()
        tokens[id] = token
        busy.insert(id)
        let store = store, dir = filesDir, side = Self.previewSide
        let ppp = side / max(CGFloat(max(l.width, l.height)), 1)
        Task.detached(priority: .userInitiated) {
            // A slider sends many changes: render only the last.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard await MainActor.run(body: { self.tokens[id] == token }) else { return }
            let out = OverlayRender.layerImage(l, ppp: ppp, maxSide: side, store: store, filesDir: dir)
            await MainActor.run {
                guard self.tokens[id] == token else { return }
                self.busy.remove(id)
                self.rendered[id] = (l.crop, l.matte, l.source)
                if let out {
                    self.previews[id] = out.matted
                    self.bases[id] = out.base
                    if l.matte.mode == .subject && !out.lifted { self.noSubject.insert(id) } else { self.noSubject.remove(id) }
                } else {
                    self.status = LZ("這一層畫不出來（論文 PDF 不見了？）")
                }
            }
        }
    }

    /// What the canvas draws.
    var drawable: [(OverlayLayer, CGImage)] { layers.compactMap { l in previews[l.id].map { (l, $0) } } }

    // MARK: export

    var exportName: String {
        let parts = layers.filter(\.visible).map { l -> String in
            if case let .figure(_, _, _, label, cite) = l.source {
                return "\(cite.split(separator: " ").first ?? "")\(label.replacingOccurrences(of: " ", with: ""))"
            }
            return l.name
        }
        return (["overlay"] + parts.prefix(3)).joined(separator: "-")
    }

    private func background() -> CGColor? { backdrop == .checker ? nil : backdrop.color?.cgColor }

    func compositeImage(withBackdrop: Bool = false) -> CGImage? {
        OverlayRender.composite(layers, longSide: CGFloat(exportLongSide), background: withBackdrop ? background() : nil,
                                store: store, filesDir: filesDir)
    }

    /// Exports re-render every layer at full size: off the main thread.
    private func exporting(_ work: @escaping @Sendable () -> String) {
        status = LZ("匯出中…")
        Task.detached(priority: .userInitiated) {
            let done = work()
            await MainActor.run { self.status = done }
        }
    }

    func copyComposite() {
        let layers = layers, side = CGFloat(exportLongSide), store = store, dir = filesDir, name = exportName
        exporting {
            guard let img = OverlayRender.composite(layers, longSide: side, store: store, filesDir: dir),
                  let data = FigureMatte.png(img) else { return LZ("沒有可以匯出的圖層") }
            return DispatchQueue.main.sync { OverlayClipboard.copyPNG(data: data, name: name) }
                ? LZ("已複製透明 PNG，可直接貼進 Keynote") : LZ("沒有可以匯出的圖層")
        }
    }

    /// A temp PNG of the composite, for dragging out.
    func compositeFile() -> URL? {
        guard let img = compositeImage(), let data = FigureMatte.png(img) else { return nil }
        return OverlayClipboard.tempFile(data, name: exportName, ext: "png")
    }

    func saveComposite(pdf: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = exportName + (pdf ? ".pdf" : ".png")
        panel.allowedContentTypes = [pdf ? .pdf : .png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let layers = layers, side = CGFloat(exportLongSide), store = store, dir = filesDir
        exporting {
            let data = pdf ? OverlayRender.compositePDF(layers, store: store, filesDir: dir)
                           : OverlayRender.composite(layers, longSide: side, store: store, filesDir: dir).flatMap(FigureMatte.png)
            guard let data, (try? data.write(to: url)) != nil else { return LZ("存不了這個檔案") }
            return LZ("已存檔") + ": " + url.lastPathComponent
        }
    }

    /// Line up `moving` with `reference`: p are two points on the moving
    /// layer, q the matching two on the reference, both 0…1 of the layer.
    @discardableResult
    func align(_ moving: UUID, to reference: UUID, p: [CGPoint], q: [CGPoint], mode: OverlayAlign.Mode) -> Bool {
        guard let m = layer(moving), let r = layer(reference), p.count == 2, q.count == 2 else { return false }
        let lp = p.map { CGPoint(x: $0.x * m.width, y: $0.y * m.height) }
        let cq = q.map { r.transform.apply(CGPoint(x: $0.x * r.width, y: $0.y * r.height)) }
        guard let t = OverlayAlign.transform(mode, p1: lp[0], p2: lp[1], q1: cq[0], q2: cq[1]) else {
            status = LZ("兩個點太近，沒辦法對齊"); return false
        }
        update(moving) { $0.transform = t }
        status = LZ("已對齊")
        fitRequest += 1
        return true
    }

    /// One layer alone, background removed, at export size.
    func layerExport(_ id: UUID) -> CGImage? {
        guard let l = layer(id) else { return nil }
        let ppp = CGFloat(exportLongSide) / max(CGFloat(max(l.width, l.height)), 1)
        return OverlayRender.layerImage(l, ppp: ppp, maxSide: 8000, store: store, filesDir: filesDir)?.matted
    }

    func copyLayer(_ id: UUID) {
        guard let l = layer(id) else { return }
        let ppp = CGFloat(exportLongSide) / max(CGFloat(max(l.width, l.height)), 1), store = store, dir = filesDir
        exporting {
            guard let img = OverlayRender.layerImage(l, ppp: ppp, maxSide: 8000, store: store, filesDir: dir)?.matted,
                  let data = FigureMatte.png(img) else { return LZ("沒有可以匯出的圖層") }
            return DispatchQueue.main.sync { OverlayClipboard.copyPNG(data: data, name: l.name) }
                ? LZ("已複製這一層（透明 PNG）") : LZ("沒有可以匯出的圖層")
        }
    }

    /// The gallery's one-step "copy without background": white removed from
    /// the edges in, at export size. Run off the main thread.
    nonisolated static func cutout(_ g: GalleryFigure, store: PaperLibraryStore) -> CGImage? {
        guard g.fig.located else { return nil }
        let r = ReaderAnnotations.rect(g.fig.rect)
        let l = OverlayLayer(source: .figure(folder: g.folder, page: g.fig.page, rect: g.fig.rect, label: g.fig.label, cite: g.cite),
                             name: g.cite, width: Double(r.width), height: Double(r.height))
        let ppp = CGFloat(savedLongSide) / max(r.width, r.height, 1)
        return OverlayRender.layerImage(l, ppp: ppp, maxSide: 8000, store: store,
                                        filesDir: FileManager.default.temporaryDirectory)?.matted
    }
}
