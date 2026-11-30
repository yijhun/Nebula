import Foundation
import PDFKit
import CoreGraphics

/// Where a page's raster images are, so dark mode can keep them in their
/// true colours without anyone marking figures (PAPER-LIBRARY.md §6.1).
/// Astronomical images, maps and spectra-as-images are embedded rasters;
/// vector plots invert acceptably and are left to the inversion.
///
/// The page's content stream is scanned for image drawing (`Do` of an image
/// XObject, inline images) and each image's unit square is mapped through
/// the current transformation matrix. Form XObjects are followed. Results
/// are cached per page.
enum PageImageRegions {

    /// `Nebula --reader-image-check [--library <dir>]`: how many raster
    /// figures dark mode finds in each library PDF, and how long it takes.
    /// Reads only.
    static func checkCLI() -> Never {
        let args = CommandLine.arguments
        let lib = args.firstIndex(of: "--library").map { args[$0 + 1] }
        let store = PaperLibraryStore(root: lib.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
                                      ?? PaperLibraryStore.defaultRoot)
        var papers = 0, pages = 0, withImages = 0, images = 0, scans = 0
        var slowest = 0.0
        let start = Date()
        for p in store.allPapers() {
            guard let name = p.meta.pdf, let doc = PDFDocument(url: store.folder(p.folder).appendingPathComponent(name)) else { continue }
            papers += 1
            var found = 0
            for i in 0..<doc.pageCount {
                guard let page = doc.page(at: i), let ref = page.pageRef else { continue }
                pages += 1
                let t = Date()
                let r = scan(ref, pageBounds: page.bounds(for: .mediaBox))
                slowest = max(slowest, Date().timeIntervalSince(t))
                found += r.count
                if r.isEmpty, !rawImages(ref).isEmpty { scans += 1 }
            }
            if found > 0 { withImages += 1 }
            images += found
        }
        print(String(format: "%d papers, %d pages: %d papers with kept images (%d images); %d pages only full-page or tiny images; %.1f s in all, slowest page %.0f ms",
                     papers, pages, withImages, images, scans, Date().timeIntervalSince(start), slowest * 1000))
        exit(0)
    }

    /// Every image on a page before the size filters (for the check above).
    static func rawImages(_ page: CGPDFPage) -> [CGRect] {
        let state = State()
        if let res = dictionary(page.dictionary, "Resources") { state.resources.append(res) }
        let stream = CGPDFContentStreamCreateWithPage(page)
        run(stream, state)
        CGPDFContentStreamRelease(stream)
        return state.found
    }

    /// Smallest image kept (points per side); logos and bullets are smaller.
    static let minSide: CGFloat = 40
    /// An image covering this much of the page is a scanned page, not a
    /// figure: keeping it would leave the whole page white.
    static let scanShare: CGFloat = 0.8

    private static let lock = NSLock()
    private static var cache: [ObjectIdentifier: [Int: [CGRect]]] = [:]

    static func rects(for page: PDFPage) -> [CGRect] {
        guard let doc = page.document else { return [] }
        let d = ObjectIdentifier(doc), i = doc.index(for: page)
        lock.lock()
        if let hit = cache[d]?[i] { lock.unlock(); return hit }
        lock.unlock()
        let found = page.pageRef.map { scan($0, pageBounds: page.bounds(for: .mediaBox)) } ?? []
        lock.lock(); cache[d, default: [:]][i] = found; lock.unlock()
        return found
    }

    static func forget(_ doc: PDFDocument) {
        lock.lock(); cache[ObjectIdentifier(doc)] = nil; lock.unlock()
    }

    // MARK: scanning

    private final class State {
        var ctm = CGAffineTransform.identity
        var stack: [CGAffineTransform] = []
        var found: [CGRect] = []
        var resources: [CGPDFDictionaryRef] = []     // innermost last
        var streams: [CGPDFContentStreamRef] = []    // the one being scanned last
        var depth = 0
        /// Images inside each form, in the form's own space: a form drawn
        /// many times (a plot symbol, a glyph) is scanned once.
        var forms: [Int: [CGRect]] = [:]
        /// Past this, forms are no longer opened (a page must never stall
        /// drawing); the page's own images are still collected.
        var deadline = Date().addingTimeInterval(PageImageRegions.budget)
    }

    /// Time allowed for one page.
    static let budget: TimeInterval = 0.15

    static func scan(_ page: CGPDFPage, pageBounds: CGRect) -> [CGRect] {
        let state = State()
        if let res = dictionary(page.dictionary, "Resources") { state.resources.append(res) }
        let stream = CGPDFContentStreamCreateWithPage(page)
        run(stream, state)
        CGPDFContentStreamRelease(stream)
        let area = pageBounds.width * pageBounds.height
        return merged(state.found.map { $0.intersection(pageBounds) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 })
            .filter { $0.width >= minSide && $0.height >= minSide && $0.width * $0.height < scanShare * area }
    }

    /// Images drawn as touching tiles are one picture.
    static func merged(_ rects: [CGRect]) -> [CGRect] {
        var out: [CGRect] = []
        for r in rects.prefix(2000) {
            var cur = r
            var changed = true
            while changed {
                changed = false
                if let i = out.firstIndex(where: { $0.insetBy(dx: -1, dy: -1).intersects(cur) }) {
                    cur = cur.union(out.remove(at: i)); changed = true
                }
            }
            out.append(cur)
        }
        return out
    }

    private static func run(_ stream: CGPDFContentStreamRef, _ state: State) {
        guard let table = CGPDFOperatorTableCreate() else { return }
        state.streams.append(stream)
        defer { state.streams.removeLast() }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            s.stack.append(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            if let t = s.stack.popLast() { s.ctm = t }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var v = [CGPDFReal](repeating: 0, count: 6)
            for k in (0..<6).reversed() { guard CGPDFScannerPopNumber(scanner, &v[k]) else { return } }
            s.ctm = CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]).concatenating(s.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "EI") { _, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            s.found.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.ctm))
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            let s = Unmanaged<State>.fromOpaque(info!).takeUnretainedValue()
            var namePtr: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &namePtr), let namePtr else { return }
            let name = String(cString: namePtr)
            var xobject: CGPDFStreamRef?
            for res in s.resources.reversed() {
                if let xd = PageImageRegions.dictionary(res, "XObject"), CGPDFDictionaryGetStream(xd, name, &xobject) { break }
            }
            guard let xobject, let dict = CGPDFStreamGetDictionary(xobject) else { return }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { return }
            switch String(cString: subtype) {
            case "Image":
                s.found.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.ctm))
            case "Form" where s.depth < 6:
                let toPage = (PageImageRegions.matrix(dict) ?? .identity).concatenating(s.ctm)
                if let known = s.forms[unsafeBitCast(xobject, to: Int.self)] {
                    s.found += known.map { $0.applying(toPage) }
                    return
                }
                guard Date() < s.deadline, let parent = s.streams.last,
                      let res = PageImageRegions.dictionary(dict, "Resources") ?? s.resources.last else { return }
                // Scan it once, in its own space, then place it.
                let outer = (s.ctm, s.stack, s.found)
                s.ctm = .identity; s.stack = []; s.found = []
                s.resources.append(res)
                s.depth += 1
                let inner = CGPDFContentStreamCreateWithStream(xobject, res, parent)
                PageImageRegions.run(inner, s)
                CGPDFContentStreamRelease(inner)
                s.depth -= 1
                s.resources.removeLast()
                let own = s.found
                s.forms[unsafeBitCast(xobject, to: Int.self)] = own
                (s.ctm, s.stack, s.found) = outer
                s.found += own.map { $0.applying(toPage) }
            default:
                break
            }
        }
        let info = Unmanaged.passUnretained(state).toOpaque()
        let scanner = CGPDFScannerCreate(stream, table, info)
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFOperatorTableRelease(table)
    }

    static func dictionary(_ d: CGPDFDictionaryRef?, _ key: String) -> CGPDFDictionaryRef? {
        guard let d else { return nil }
        var out: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(d, key, &out) ? out : nil
    }

    static func matrix(_ d: CGPDFDictionaryRef) -> CGAffineTransform? {
        var arr: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(d, "Matrix", &arr), let arr, CGPDFArrayGetCount(arr) == 6 else { return nil }
        var v = [CGPDFReal](repeating: 0, count: 6)
        for k in 0..<6 { guard CGPDFArrayGetNumber(arr, k, &v[k]) else { return nil } }
        return CGAffineTransform(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
    }
}

/// The reader's own choices about dark mode for one paper (`dark.json` in
/// the paper folder): regions the user wants kept in colour, and regions to
/// invert after all (a detected image that is really a dark-on-white chart).
struct DarkOverrides: Codable, Equatable {
    struct Region: Codable, Equatable { var page: Int; var rect: [Double] }
    var keep: [Region] = []
    var invert: [Region] = []

    func keep(onPage p: Int) -> [CGRect] { keep.filter { $0.page == p }.map { ReaderAnnotations.rect($0.rect) } }
    func invert(onPage p: Int) -> [CGRect] { invert.filter { $0.page == p }.map { ReaderAnnotations.rect($0.rect) } }
}
