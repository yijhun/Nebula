import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Crop / rotate / flip a vault image in place. The original is first copied to
/// `<vault>/.notepro/image-backups/<time>-<name>` (hidden, so the preview's
/// vault-wide filename lookup never serves a backup), and the new bytes are
/// written atomically in the SAME format as before. Pure functions here; the
/// sheet below is just UI. Covered by `SaveSelfTest`.
enum ImageEdit {
    enum Op: Equatable { case rotateLeft, rotateRight, flipH, flipV }

    /// Formats we can re-encode as the same type without losing anything the
    /// user would miss (GIF animation, WebP, SVG/PDF vectors are refused).
    static let editable: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff"]

    enum Failure: LocalizedError, Equatable {
        case unsupported(String), unreadable, multiPage, encodeFailed, backupFailed
        var errorDescription: String? {
            switch self {
            case .unsupported(let ext): return LZ("這種格式不能裁切或旋轉：") + (ext.isEmpty ? "?" : ext)
            case .unreadable: return LZ("讀不到這張圖片")
            case .multiPage: return LZ("多頁圖片不能裁切或旋轉（只會留下第一頁）")
            case .encodeFailed: return LZ("圖片編碼失敗，原檔沒有變動")
            case .backupFailed: return LZ("備份原圖失敗，原檔沒有變動")
            }
        }
    }

    struct Loaded {
        let image: CGImage      // EXIF orientation already applied
        let type: CFString      // container type of the file on disk
        let dpi: (Double, Double)?
    }

    static func isEditable(_ url: URL) -> Bool { editable.contains(url.pathExtension.lowercased()) }

    static func load(_ url: URL) throws -> Loaded {
        let ext = url.pathExtension.lowercased()
        guard editable.contains(ext) else { throw Failure.unsupported(ext) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(type as String)
        else { throw Failure.unreadable }
        // A multi-page TIFF would be saved back as its first page alone.
        guard CGImageSourceGetCount(src) == 1 else { throw Failure.multiPage }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let img: CGImage?
        if orientation == 1 {
            img = CGImageSourceCreateImageAtIndex(src, 0, nil)
        } else {
            let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            img = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(w, h, 1),
            ] as CFDictionary)
        }
        guard let img else { throw Failure.unreadable }
        var dpi: (Double, Double)?
        if let x = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue,
           let y = (props[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue { dpi = (x, y) }
        return Loaded(image: img, type: type, dpi: dpi)
    }

    /// One rotate/flip step, pixel-exact (no resampling: quarter turns only).
    static func transform(_ img: CGImage, _ op: Op) -> CGImage? {
        let w = img.width, h = img.height
        let swap = op == .rotateLeft || op == .rotateRight
        let W = swap ? h : w, H = swap ? w : h
        var cs = img.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        if cs.model != .rgb { cs = CGColorSpace(name: CGColorSpace.sRGB)! }
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .none
        switch op {   // CG's origin is bottom-left
        case .rotateRight: ctx.translateBy(x: 0, y: CGFloat(H)); ctx.rotate(by: -.pi / 2)
        case .rotateLeft:  ctx.translateBy(x: CGFloat(W), y: 0); ctx.rotate(by: .pi / 2)
        case .flipH:       ctx.translateBy(x: CGFloat(W), y: 0); ctx.scaleBy(x: -1, y: 1)
        case .flipV:       ctx.translateBy(x: 0, y: CGFloat(H)); ctx.scaleBy(x: 1, y: -1)
        }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// The same step applied to a normalized (0…1, top-left origin) crop rect,
    /// so a crop already drawn stays on the same part of the picture.
    static func transform(_ r: CGRect, _ op: Op) -> CGRect {
        switch op {
        case .rotateRight: return CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width)
        case .rotateLeft:  return CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width)
        case .flipH:       return CGRect(x: 1 - r.maxX, y: r.minY, width: r.width, height: r.height)
        case .flipV:       return CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
        }
    }

    /// Pixel rect for a normalized crop (top-left origin), at least 1×1.
    static func pixelRect(_ crop: CGRect, width: Int, height: Int) -> CGRect {
        let x0 = max(0, min(width - 1, Int((crop.minX * CGFloat(width)).rounded())))
        let y0 = max(0, min(height - 1, Int((crop.minY * CGFloat(height)).rounded())))
        let x1 = max(x0 + 1, min(width, Int((crop.maxX * CGFloat(width)).rounded())))
        let y1 = max(y0 + 1, min(height, Int((crop.maxY * CGFloat(height)).rounded())))
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    static func apply(_ ops: [Op], crop: CGRect, to image: CGImage) -> CGImage? {
        var img = image
        for op in ops { guard let next = transform(img, op) else { return nil }; img = next }
        let r = pixelRect(crop, width: img.width, height: img.height)
        if r.width == CGFloat(img.width) && r.height == CGFloat(img.height) { return img }
        return img.cropping(to: r)
    }

    static func encode(_ img: CGImage, type: CFString, dpi: (Double, Double)?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let dpi { props[kCGImagePropertyDPIWidth] = dpi.0; props[kCGImagePropertyDPIHeight] = dpi.1 }
        if (type as String) == UTType.jpeg.identifier { props[kCGImageDestinationLossyCompressionQuality] = 0.95 }
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func backupDir(for url: URL, vaultRoot: URL?) -> URL {
        let file = url.standardizedFileURL.path
        let base: URL
        if let root = vaultRoot?.standardizedFileURL, file.hasPrefix(root.path + "/") { base = root }
        else { base = url.deletingLastPathComponent() }
        return base.appendingPathComponent(".notepro/image-backups", isDirectory: true)
    }

    /// Copy the original aside (never overwriting an earlier backup) and check
    /// the copy is byte-identical before anything touches the original.
    static func backupOriginal(_ url: URL, vaultRoot: URL?, now: Date = Date()) throws -> URL {
        guard let orig = try? Data(contentsOf: url) else { throw Failure.unreadable }
        let dir = backupDir(for: url, vaultRoot: vaultRoot)
        let fm = FileManager.default
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { throw Failure.backupFailed }
        let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: now)
        let stem = (url.lastPathComponent as NSString).deletingPathExtension
        let ext = url.pathExtension
        var dest = dir.appendingPathComponent("\(stamp)-\(url.lastPathComponent)")
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(stamp)-\(stem)-\(n).\(ext)"); n += 1
        }
        do { try orig.write(to: dest, options: .withoutOverwriting) } catch { throw Failure.backupFailed }
        guard (try? Data(contentsOf: dest)) == orig else { throw Failure.backupFailed }
        return dest
    }

    /// Encode → verify it decodes at the expected size → back up the original
    /// → atomically replace. Any failure before the last step leaves the
    /// original untouched. Returns the backup's URL.
    @discardableResult
    static func save(_ img: CGImage, over url: URL, like original: Loaded, vaultRoot: URL?,
                     now: Date = Date()) throws -> URL {
        guard let data = encode(img, type: original.type, dpi: original.dpi),
              let s = CGImageSourceCreateWithData(data as CFData, nil),
              let back = CGImageSourceCreateImageAtIndex(s, 0, nil),
              back.width == img.width, back.height == img.height
        else { throw Failure.encodeFailed }
        // The file may have changed since it was loaded: never flatten pages.
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 1 {
            throw Failure.multiPage
        }
        let backup = try backupOriginal(url, vaultRoot: vaultRoot, now: now)
        try data.write(to: url, options: .atomic)
        return backup
    }
}

// MARK: - Sheet

struct ImageEditorView: View {
    let url: URL
    let vaultRoot: URL?
    var onSaved: (URL) -> Void      // backup URL
    var onClose: () -> Void

    @State private var original: ImageEdit.Loaded?
    @State private var working: CGImage?
    @State private var ops: [ImageEdit.Op] = []
    @State private var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var dragStart: CGRect?
    @State private var error: String?

    private var changed: Bool { !ops.isEmpty || crop != CGRect(x: 0, y: 0, width: 1, height: 1) }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { step(.rotateLeft) } label: { Image(systemName: "rotate.left") }
                    .help(LZ("向左旋轉 90°"))
                Button { step(.rotateRight) } label: { Image(systemName: "rotate.right") }
                    .help(LZ("向右旋轉 90°"))
                Button { step(.flipH) } label: { Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right") }
                    .help(LZ("水平翻轉"))
                Button { step(.flipV) } label: { Image(systemName: "arrow.up.and.down.righttriangle.up.righttriangle.down") }
                    .help(LZ("垂直翻轉"))
                Button(LZ("重設")) { reset() }.disabled(!changed)
            }
            .disabled(working == nil)

            ZStack {
                Color.black.opacity(0.85)
                if let working { canvas(working) }
                else if let error { Text(error).foregroundStyle(.white).padding() }
                else { ProgressView() }
            }
            .frame(minWidth: 560, minHeight: 380)
            .clipShape(RoundedRectangle(cornerRadius: 6))

            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    if let working {
                        let r = ImageEdit.pixelRect(crop, width: working.width, height: working.height)
                        Text(LZ("拖角落裁切，拖中間移動") + "  ·  \(Int(r.width)) × \(Int(r.height)) px")
                    }
                    Text(LZ("會覆蓋原檔；原圖先備份到 .notepro/image-backups"))
                        .foregroundStyle(.secondary)
                    if let error, working != nil { Text(error).foregroundStyle(.red) }
                }
                .font(.caption)
                Spacer()
                Button(LZ("取消")) { onClose() }.keyboardShortcut(.cancelAction)
                Button(LZ("儲存")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working == nil || !changed)
            }
        }
        .padding(14)
        .frame(minWidth: 620, idealWidth: 760, minHeight: 500, idealHeight: 620)
        .onAppear(perform: load)
    }

    private func canvas(_ img: CGImage) -> some View {
        GeometryReader { geo in
            let fit = fitted(CGSize(width: img.width, height: img.height), in: geo.size)
            let sel = CGRect(x: fit.minX + crop.minX * fit.width, y: fit.minY + crop.minY * fit.height,
                             width: crop.width * fit.width, height: crop.height * fit.height)
            ZStack(alignment: .topLeading) {
                Image(decorative: img, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fit.width, height: fit.height)
                    .offset(x: fit.minX, y: fit.minY)
                // Dim everything outside the crop.
                Path { p in p.addRect(fit); p.addRect(sel) }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 1.5)
                    .frame(width: sel.width, height: sel.height)
                    .contentShape(Rectangle())
                    .offset(x: sel.minX, y: sel.minY)
                    .gesture(drag(fit) { start, dx, dy in
                        var r = start
                        r.origin.x = min(max(0, start.minX + dx), 1 - start.width)
                        r.origin.y = min(max(0, start.minY + dy), 1 - start.height)
                        return r
                    })
                ForEach(0..<4, id: \.self) { corner in
                    let left = corner % 2 == 0, top = corner < 2
                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(Color.accentColor, lineWidth: 2))
                        .frame(width: 14, height: 14)
                        .offset(x: (left ? sel.minX : sel.maxX) - 7, y: (top ? sel.minY : sel.maxY) - 7)
                        .gesture(drag(fit) { start, dx, dy in
                            let minSide: CGFloat = 0.02
                            var x0 = start.minX, x1 = start.maxX, y0 = start.minY, y1 = start.maxY
                            if left { x0 = min(max(0, x0 + dx), x1 - minSide) } else { x1 = max(min(1, x1 + dx), x0 + minSide) }
                            if top { y0 = min(max(0, y0 + dy), y1 - minSide) } else { y1 = max(min(1, y1 + dy), y0 + minSide) }
                            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                        })
                }
            }
        }
    }

    /// A drag that reports its translation in normalized image units.
    private func drag(_ fit: CGRect, _ update: @escaping (CGRect, CGFloat, CGFloat) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = crop }
                crop = update(start, v.translation.width / fit.width, v.translation.height / fit.height)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func fitted(_ size: CGSize, in box: CGSize) -> CGRect {
        let pad: CGFloat = 16
        let bw = max(1, box.width - 2 * pad), bh = max(1, box.height - 2 * pad)
        let s = min(bw / size.width, bh / size.height)
        let w = size.width * s, h = size.height * s
        return CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
    }

    private func load() {
        do {
            let l = try ImageEdit.load(url)
            original = l; working = l.image
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func step(_ op: ImageEdit.Op) {
        guard let w = working, let next = ImageEdit.transform(w, op) else { return }
        working = next
        ops.append(op)
        crop = ImageEdit.transform(crop, op)
    }

    private func reset() {
        working = original?.image; ops = []; crop = CGRect(x: 0, y: 0, width: 1, height: 1); error = nil
    }

    private func save() {
        guard let original, let base = working else { return }
        let r = ImageEdit.pixelRect(crop, width: base.width, height: base.height)
        let full = r.width == CGFloat(base.width) && r.height == CGFloat(base.height)
        guard let out = full ? base : base.cropping(to: r) else { error = ImageEdit.Failure.encodeFailed.localizedDescription; return }
        do {
            let backup = try ImageEdit.save(out, over: url, like: original, vaultRoot: vaultRoot)
            onSaved(backup)
            onClose()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
