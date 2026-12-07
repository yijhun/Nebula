import AppKit
import PDFKit
import Vision
import CoreImage

// Background removal for figures (PAPER-LIBRARY.md §7.5): white or a picked
// colour made transparent, or the subject lifted out with Vision; plus
// rendering a figure (or part of it) from its PDF with a clear background.
// Pure CGImage → CGImage functions, run off the main thread.

/// How a layer's background is removed.
struct MatteSettings: Codable, Equatable, Hashable {
    enum Mode: String, Codable, CaseIterable, Hashable {
        case none, white, color, subject
    }
    var mode: Mode = .white
    /// The colour made transparent in `.color` mode, sRGB 0…1.
    var key: [Double] = [1, 1, 1]
    /// How far from the key colour still counts as background, 0…0.6.
    var tolerance: Double = 0.1
    /// Only background connected to the edges (white) or to the picked
    /// points (colour). Off: every matching pixel, inside the data too.
    /// White starts off (a plot's frame closes off the white inside it);
    /// the eyedropper turns it on (black sky inside a source stays).
    var contiguous: Bool = false
    /// Picked points, x and y in 0…1 from the top left of the (cropped)
    /// image. Colour mode floods from these when contiguous.
    var seeds: [[Double]] = []
    /// Not contiguous: still keep small islands of the key colour inside
    /// the picture (a saturated peak in a map, white lettering), smaller
    /// than 0.2 % of it. Large ones (the inside of a plot's frame) go.
    var keepSmall: Bool = true

    init() {}

    // Settings saved by an older version may lack newer fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .white
        key = try c.decodeIfPresent([Double].self, forKey: .key) ?? [1, 1, 1]
        tolerance = try c.decodeIfPresent(Double.self, forKey: .tolerance) ?? 0.1
        contiguous = try c.decodeIfPresent(Bool.self, forKey: .contiguous) ?? false
        seeds = try c.decodeIfPresent([[Double]].self, forKey: .seeds) ?? []
        keepSmall = try c.decodeIfPresent(Bool.self, forKey: .keepSmall) ?? true
    }

    var keyColor: (Double, Double, Double) {
        mode == .white || key.count < 3 ? (1, 1, 1) : (key[0], key[1], key[2])
    }
}

/// RGBA, 8 bits a channel, premultiplied, sRGB; row 0 is the top row.
struct MatteBitmap {
    let width: Int
    let height: Int
    var px: [UInt8]

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    init(width: Int, height: Int, px: [UInt8]) { self.width = width; self.height = height; self.px = px }

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: Self.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        self.init(width: w, height: h, px: buf)
    }

    var image: CGImage? {
        guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: Self.space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Un-premultiplied colour and alpha at (x, y), 0…1.
    func rgba(_ x: Int, _ y: Int) -> (Double, Double, Double, Double) {
        let i = (y * width + x) * 4
        let a = Double(px[i + 3]) / 255
        guard a > 0 else { return (0, 0, 0, 0) }
        return (min(1, Double(px[i]) / 255 / a), min(1, Double(px[i + 1]) / 255 / a), min(1, Double(px[i + 2]) / 255 / a), a)
    }
}

enum FigureMatte {

    /// Remove the background as `s` says. Subject mode may find nothing; it
    /// then returns nil.
    static func apply(_ s: MatteSettings, to image: CGImage) -> CGImage? {
        switch s.mode {
        case .none: return image
        case .subject: return subject(image)
        case .white, .color:
            guard var b = MatteBitmap(image) else { return nil }
            keyOut(&b, s)
            return b.image
        }
    }

    /// How much a colour differs from the key: the alpha that colour-to-alpha
    /// would give it (0 = the key itself, 1 = fully opaque), as in GIMP.
    @inline(__always)
    static func distance(_ r: Double, _ g: Double, _ b: Double, key k: (Double, Double, Double)) -> Double {
        func ch(_ c: Double, _ k: Double) -> Double {
            if c > k { return k >= 1 ? 0 : (c - k) / (1 - k) }
            if c < k { return k <= 0 ? 0 : (k - c) / k }
            return 0
        }
        return max(ch(r, k.0), ch(g, k.1), ch(b, k.2))
    }

    /// Colour to alpha on the background pixels and a thin ring around them.
    /// The ring is where anti-aliased edges blend into the background: their
    /// alpha comes from the distance to the key and the key is un-mixed out
    /// of their colour, so dark lines keep no light halo on a dark slide.
    /// Pixels away from the background are left alone, so pale colours
    /// inside a map stay opaque.
    static func keyOut(_ b: inout MatteBitmap, _ s: MatteSettings) {
        let w = b.width, h = b.height, n = w * h
        let key = s.keyColor
        let tol = max(0, min(0.9, s.tolerance))
        var dist = [Float](repeating: 0, count: n)
        for y in 0..<h {
            for x in 0..<w {
                let (r, g, bl, a) = b.rgba(x, y)
                dist[y * w + x] = a == 0 ? 0 : Float(distance(r, g, bl, key: key))
            }
        }
        // 0 = keep, 1 = background, 2 = edge ring.
        var mark = [UInt8](repeating: 0, count: n)
        let isBg = { (i: Int) -> Bool in Double(dist[i]) <= tol }
        let seeds: [Int] = {
            if s.mode == .white {
                var e: [Int] = []
                for x in 0..<w { e.append(x); e.append((h - 1) * w + x) }
                for y in 0..<h { e.append(y * w); e.append(y * w + w - 1) }
                return e
            }
            return s.seeds.compactMap { p in
                guard p.count == 2 else { return nil }
                let x = min(w - 1, max(0, Int(p[0] * Double(w)))), y = min(h - 1, max(0, Int(p[1] * Double(h))))
                return y * w + x
            }
        }()
        if s.contiguous && !seeds.isEmpty {
            var stack: [Int32] = []
            stack.reserveCapacity(1 << 16)
            for i in seeds where mark[i] == 0 && isBg(i) { mark[i] = 1; stack.append(Int32(i)) }
            while let top = stack.popLast() {
                let i = Int(top), x = i % w, y = i / w
                @inline(__always) func visit(_ j: Int) { if mark[j] == 0 && isBg(j) { mark[j] = 1; stack.append(Int32(j)) } }
                if x > 0 { visit(i - 1) }
                if x < w - 1 { visit(i + 1) }
                if y > 0 { visit(i - w) }
                if y < h - 1 { visit(i + w) }
            }
        } else if s.keepSmall {
            // Each region of key colour: removed if it touches the edge or
            // is large, kept if it is a small island inside the picture.
            let minArea = max(64, n / 500)
            var stack: [Int32] = [], region: [Int] = []
            var seen = [Bool](repeating: false, count: n)
            for start in 0..<n where !seen[start] && isBg(start) {
                seen[start] = true; stack.append(Int32(start)); region.removeAll(keepingCapacity: true)
                var edge = false
                while let top = stack.popLast() {
                    let i = Int(top), x = i % w, y = i / w
                    region.append(i)
                    if x == 0 || y == 0 || x == w - 1 || y == h - 1 { edge = true }
                    @inline(__always) func visit(_ j: Int) { if !seen[j] && isBg(j) { seen[j] = true; stack.append(Int32(j)) } }
                    if x > 0 { visit(i - 1) }
                    if x < w - 1 { visit(i + 1) }
                    if y > 0 { visit(i - w) }
                    if y < h - 1 { visit(i + w) }
                }
                if edge || region.count >= minArea { for i in region { mark[i] = 1 } }
            }
        } else {
            for i in 0..<n where isBg(i) { mark[i] = 1 }
        }
        // The ring: two or more pixels out from the background, diagonals
        // included, so every partly covered pixel of a thin line is in it.
        let ring = max(2, min(4, (w + h) / 1500 + 2))
        var frontier = (0..<n).filter { mark[$0] == 1 }
        for _ in 0..<ring {
            var next: [Int] = []
            for i in frontier {
                let x = i % w, y = i / w
                for dy in -1...1 {
                    let yy = y + dy
                    guard yy >= 0, yy < h else { continue }
                    for dx in -1...1 {
                        let xx = x + dx
                        guard xx >= 0, xx < w else { continue }
                        let j = yy * w + xx
                        if mark[j] == 0 { mark[j] = 2; next.append(j) }
                    }
                }
            }
            frontier = next
        }
        for i in 0..<n where mark[i] != 0 {
            let x = i % w, y = i / w
            let (r, g, bl, a0) = b.rgba(x, y)
            let d = Double(dist[i])
            let alpha = mark[i] == 1 ? 0 : max(0, min(1, (d - tol) / max(1e-6, 1 - tol)))
            let o = i * 4
            if alpha <= 0.002 {
                b.px[o] = 0; b.px[o + 1] = 0; b.px[o + 2] = 0; b.px[o + 3] = 0
                continue
            }
            func unmix(_ c: Double, _ k: Double) -> Double { max(0, min(1, (c - (1 - alpha) * k) / alpha)) }
            let A = alpha * a0
            b.px[o] = UInt8((unmix(r, key.0) * A * 255).rounded())
            b.px[o + 1] = UInt8((unmix(g, key.1) * A * 255).rounded())
            b.px[o + 2] = UInt8((unmix(bl, key.2) * A * 255).rounded())
            b.px[o + 3] = UInt8((A * 255).rounded())
        }
    }

    /// The colour at a point (x, y in 0…1 from the top left), sRGB 0…1.
    /// Transparent there: white.
    static func color(at p: CGPoint, in image: CGImage) -> [Double] {
        guard let b = MatteBitmap(image) else { return [1, 1, 1] }
        let x = min(b.width - 1, max(0, Int(p.x * CGFloat(b.width))))
        let y = min(b.height - 1, max(0, Int(p.y * CGFloat(b.height))))
        let (r, g, bl, a) = b.rgba(x, y)
        // Over white, as the figure is shown.
        return [r * a + (1 - a), g * a + (1 - a), bl * a + (1 - a)]
    }

    /// The subject lifted out with Vision (photos, drawings, telescope
    /// pictures). Plots and maps usually have no "subject"; nil then.
    static func subject(_ image: CGImage) -> CGImage? {
        // Vision sees through transparency badly: put the figure on white.
        guard let flat = flattened(image) else { return nil }
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: flat, options: [:])
        do {
            try handler.perform([req])
            guard let obs = req.results?.first, !obs.allInstances.isEmpty else { return nil }
            let buf = try obs.generateMaskedImage(ofInstances: obs.allInstances, from: handler, croppedToInstancesExtent: false)
            let ci = CIImage(cvPixelBuffer: buf)
            return CIContext(options: [.workingColorSpace: MatteBitmap.space]).createCGImage(ci, from: ci.extent)
        } catch {
            return nil
        }
    }

    static func flattened(_ image: CGImage, on color: CGColor = .white) -> CGImage? {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(color); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: rendering sources

    /// A PDF page region drawn into a clear bitmap: what the PDF leaves
    /// unpainted stays transparent, so many vector figures need no matte.
    /// `rect` is in page space; `scale` pixels per point, capped at `maxSide`.
    static func render(page: PDFPage, rect: CGRect, scale: CGFloat, maxSide: CGFloat = 8000) -> CGImage? {
        guard let data = FigureClipboard.croppedPDF(page: page, rect: rect),
              let doc = PDFDocument(data: data), let clip = doc.page(at: 0) else { return nil }
        // The page needs its document alive while it is drawn.
        return withExtendedLifetime(doc) { render(clip, scale: scale, maxSide: maxSide) }
    }

    /// The whole of `page` (its crop box, turned as the page is turned).
    static func render(_ page: PDFPage, scale: CGFloat, maxSide: CGFloat = 8000) -> CGImage? {
        let box = page.bounds(for: .cropBox)
        let turned = page.rotation % 180 != 0
        let size = turned ? CGSize(width: box.height, height: box.width) : box.size
        let k = min(scale, maxSide / max(size.width, size.height, 1))
        let w = max(1, Int((size.width * k).rounded())), h = max(1, Int((size.height * k).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(w) / size.width, y: CGFloat(h) / size.height)
        page.draw(with: .cropBox, to: ctx)
        return ctx.makeImage()
    }

    /// Crop a bitmap; `r` is 0…1 from the top left.
    static func crop(_ image: CGImage, _ r: CGRect) -> CGImage? {
        if r == CGRect(x: 0, y: 0, width: 1, height: 1) { return image }
        let W = CGFloat(image.width), H = CGFloat(image.height)
        let px = CGRect(x: r.minX * W, y: r.minY * H, width: r.width * W, height: r.height * H).integral
            .intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard px.width >= 1, px.height >= 1 else { return nil }
        return image.cropping(to: px)
    }

    /// PNG bytes of an image, alpha kept.
    static func png(_ image: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }
}
