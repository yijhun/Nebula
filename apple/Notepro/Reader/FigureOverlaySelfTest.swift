import AppKit
import PDFKit
import SwiftUI

/// Checks for background removal and the overlay (PAPER-LIBRARY.md §7.5),
/// run inside `--library-selftest`. Every picture is drawn here; no user data.
enum FigureOverlaySelfTest {

    static func run(_ check: (Bool, String) -> Void) {
        print("\n  Overlay and background removal")

        // A bitmap whose row 0 is the top row.
        func bitmap(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.translateBy(x: 0, y: CGFloat(h)); ctx.scaleBy(x: 1, y: -1)      // y down, like the canvas
            draw(ctx)
            return ctx.makeImage()!
        }
        func alpha(_ b: MatteBitmap, _ x: Int, _ y: Int) -> Int { Int(b.px[(y * b.width + x) * 4 + 3]) }

        // Row order: a red top row reads back at y = 0.
        let topRed = bitmap(4, 4) { c in c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 4, height: 1)) }
        let tb = MatteBitmap(topRed)!
        check(tb.rgba(1, 0).0 > 0.99 && tb.rgba(1, 3).3 == 0, "bitmap row 0 is the top row")

        // White removal, no halo: an anti-aliased dark line on white, put
        // over black afterwards, has no pixel brighter than the line.
        let line = bitmap(120, 80) { c in
            c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
            c.setStrokeColor(CGColor(red: 0.1, green: 0.1, blue: 0.3, alpha: 1)); c.setLineWidth(1.5)
            c.setShouldAntialias(true)
            c.move(to: CGPoint(x: 5, y: 7)); c.addLine(to: CGPoint(x: 115, y: 71)); c.strokePath()
        }
        var ws = MatteSettings(); ws.mode = .white
        check(!ws.contiguous, "white removal starts on the whole picture (inside a plot's frame too)")
        let cut = MatteBitmap(FigureMatte.apply(ws, to: line)!)!
        check(alpha(cut, 0, 0) == 0 && alpha(cut, 119, 79) == 0 && alpha(cut, 100, 10) == 0, "white background becomes transparent")
        let overBlack = MatteBitmap(FigureMatte.flattened(cut.image!, on: .black)!)!
        var brightest = 0.0
        for i in 0..<(overBlack.width * overBlack.height) {
            let o = i * 4
            brightest = max(brightest, Double(overBlack.px[o]) / 255, Double(overBlack.px[o + 1]) / 255, Double(overBlack.px[o + 2]) / 255)
        }
        check(brightest <= 0.32, "no light halo on black: brightest pixel \(String(format: "%.2f", brightest)) ≤ the line's 0.3")
        var opaqueOnLine = 0
        for x in 10..<110 { let y = Int((Double(x) - 5) * 64 / 110 + 7); opaqueOnLine = max(opaqueOnLine, alpha(cut, x, y)) }
        check(opaqueOnLine > 180, "the line itself stays (alpha \(opaqueOnLine))")

        // Contiguous: white inside a closed black ring stays; global removes it.
        let ring = bitmap(60, 60) { c in
            c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
            c.setFillColor(.black); c.fill(CGRect(x: 15, y: 15, width: 30, height: 30))
            c.setFillColor(.white); c.fill(CGRect(x: 22, y: 22, width: 16, height: 16))
        }
        var edgeOnly = ws; edgeOnly.contiguous = true
        let inside = MatteBitmap(FigureMatte.apply(edgeOnly, to: ring)!)!
        check(alpha(inside, 30, 30) == 255 && alpha(inside, 3, 3) == 0, "contiguous white: white inside the data is kept")
        let global = ws
        let all = MatteBitmap(FigureMatte.apply(global, to: ring)!)!
        check(alpha(all, 30, 30) == 0 && alpha(all, 18, 18) == 255, "not contiguous: a large white region inside a frame goes, black stays")
        // A map: saturated white peak (small) inside a coloured source.
        let peak = bitmap(200, 200) { c in
            c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            c.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1)); c.fill(CGRect(x: 40, y: 40, width: 120, height: 120))
            c.setFillColor(.white); c.fill(CGRect(x: 95, y: 95, width: 6, height: 6))
        }
        let pk = MatteBitmap(FigureMatte.apply(ws, to: peak)!)!
        check(alpha(pk, 97, 97) == 255 && alpha(pk, 5, 5) == 0, "a small white peak inside a map is kept")
        var noKeep = ws; noKeep.keepSmall = false
        check(alpha(MatteBitmap(FigureMatte.apply(noKeep, to: peak)!)!, 97, 97) == 0, "…and removed when asked")
        let old = try? JSONDecoder().decode(MatteSettings.self, from: Data(#"{"mode":"color","key":[0,0,0],"tolerance":0.2,"contiguous":true,"seeds":[]}"#.utf8))
        check(old?.mode == .color && old?.keepSmall == true, "settings saved without newer fields still load")

        // A picked colour flooded from the click: the black sky around a
        // source goes, black inside a separate ring stays.
        let sky = bitmap(60, 60) { c in
            c.setFillColor(.black); c.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
            c.setFillColor(CGColor(red: 1, green: 0.8, blue: 0.2, alpha: 1)); c.fill(CGRect(x: 15, y: 15, width: 30, height: 30))
            c.setFillColor(.black); c.fill(CGRect(x: 25, y: 25, width: 10, height: 10))
        }
        var cs = MatteSettings(); cs.mode = .color; cs.contiguous = true
        cs.key = FigureMatte.color(at: CGPoint(x: 0.05, y: 0.05), in: sky)
        cs.seeds = [[0.05, 0.05]]
        check(cs.key[0] < 0.01 && cs.key[1] < 0.01, "eyedropper reads the black sky")
        let lifted = MatteBitmap(FigureMatte.apply(cs, to: sky)!)!
        check(alpha(lifted, 2, 2) == 0 && alpha(lifted, 20, 20) == 255 && alpha(lifted, 30, 30) == 255,
              "picked colour removed from the click outwards; same colour inside the source kept")

        // Crop: 0…1 from the top left.
        let half = FigureMatte.crop(topRed, CGRect(x: 0, y: 0, width: 1, height: 0.5))!
        check(half.width == 4 && half.height == 2 && MatteBitmap(half)!.rgba(0, 0).0 > 0.99, "crop keeps the top half")

        // A vector figure drawn into a clear bitmap: unpainted page is clear.
        let pdfData = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let pdf = CGContext(consumer: CGDataConsumer(data: pdfData as CFMutableData)!, mediaBox: &box, nil)!
        pdf.beginPDFPage(nil)
        pdf.setStrokeColor(.black); pdf.setLineWidth(2)
        pdf.move(to: CGPoint(x: 100, y: 0)); pdf.addLine(to: CGPoint(x: 100, y: 100)); pdf.strokePath()
        pdf.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); pdf.fill(CGRect(x: 150, y: 60, width: 20, height: 20))
        pdf.endPDFPage(); pdf.closePDF()
        let doc = PDFDocument(data: pdfData as Data)!
        let page = doc.page(at: 0)!
        // The right half, at 2 pixels a point.
        let right = FigureMatte.render(page: page, rect: CGRect(x: 100, y: 0, width: 100, height: 100), scale: 2)!
        let rb = MatteBitmap(right)!
        check(right.width == 200 && right.height == 200, "PDF region rendered at the asked scale (\(right.width)×\(right.height))")
        check(alpha(rb, 150, 180) == 0, "unpainted PDF page stays transparent")
        // The square: x 150–170, y 60–80 (up) → pixels x 100–140, y 40–80 (down).
        let blue = rb.rgba(120, 60), below = rb.rgba(120, 140)
        check(blue.2 > 0.95 && blue.0 < 0.05 && blue.3 > 0.99 && below.3 == 0, "PDF content lands right side up")

        // Transform and its inverse.
        let t = OverlayTransform(tx: 10, ty: -4, sx: 2, sy: 0.5, rotation: 0.3)
        let p0 = CGPoint(x: 7, y: 3)
        let back = t.invert(t.apply(p0))
        check(abs(back.x - p0.x) < 1e-9 && abs(back.y - p0.y) < 1e-9, "transform round trip")

        // Two-point alignment, axes: x and y scaled apart.
        let truth = OverlayTransform(tx: 10, ty: 20, sx: 2, sy: 0.5)
        let a1 = CGPoint(x: 3, y: 40), a2 = CGPoint(x: 50, y: 5)
        let ax = OverlayAlign.transform(.axes, p1: a1, p2: a2, q1: truth.apply(a1), q2: truth.apply(a2))!
        check(abs(ax.sx - 2) < 1e-9 && abs(ax.sy - 0.5) < 1e-9 && abs(ax.tx - 10) < 1e-9 && abs(ax.ty - 20) < 1e-9 && ax.rotation == 0,
              "axes alignment finds x and y scale apart")
        // Both points on one vertical line: x takes y's scale.
        let v1 = CGPoint(x: 5, y: 0), v2 = CGPoint(x: 5, y: 10)
        let iso = OverlayTransform(tx: 1, ty: 2, sx: 3, sy: 3)
        let vt = OverlayAlign.transform(.axes, p1: v1, p2: v2, q1: iso.apply(v1), q2: iso.apply(v2))!
        check(abs(vt.sx - 3) < 1e-9 && abs(vt.sy - 3) < 1e-9 && abs(vt.apply(v1).x - iso.apply(v1).x) < 1e-9,
              "axes alignment with points on one vertical line falls back to one scale")
        check(OverlayAlign.transform(.axes, p1: v1, p2: v1, q1: .zero, q2: CGPoint(x: 1, y: 1)) == nil, "the same point twice is refused")
        // Similarity with a turn.
        let rot = OverlayTransform(tx: -7, ty: 12, sx: 1.7, sy: 1.7, rotation: 0.6)
        let st = OverlayAlign.transform(.similarity, p1: a1, p2: a2, q1: rot.apply(a1), q2: rot.apply(a2))!
        let probe = CGPoint(x: 21, y: 9)
        check(hypot(st.apply(probe).x - rot.apply(probe).x, st.apply(probe).y - rot.apply(probe).y) < 1e-6,
              "similarity alignment recovers scale and turn")

        // Overlay model with two dropped files, crop, export.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebula-overlay-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pdfFile = dir.appendingPathComponent("plot.pdf")
        try? (pdfData as Data).write(to: pdfFile)
        let pngFile = dir.appendingPathComponent("sky.png")
        try? FigureMatte.png(sky)?.write(to: pngFile)
        MainActor.assumeIsolated {
            let m = OverlayModel(store: PaperLibraryStore(root: dir), filesDir: dir.appendingPathComponent("files"), defaultsKey: "")
            check(m.addFile(pngFile) && m.addFile(pdfFile), "dropped PNG and PDF become layers")
            guard m.layers.count == 2 else { return }
            let bottom = m.layers[0], top = m.layers[1]
            check(bottom.matte.mode == .none && top.matte.mode == .white, "images start without matte, PDFs with white removed")
            check(abs(top.bounds.width - bottom.bounds.width) < 1e-6, "a new layer starts at the bottom layer's width")
            // Crop the top layer to its right half: it stays where it was.
            let before = top.transform.apply(CGPoint(x: top.width / 2, y: 0))
            m.crop(top.id, to: CGRect(x: top.width / 2, y: 0, width: top.width / 2, height: top.height))
            let after = m.layer(top.id)!
            check(abs(after.crop[0] - 0.5) < 1e-9 && abs(after.width - top.width / 2) < 1e-9
                  && hypot(after.transform.apply(.zero).x - before.x, after.transform.apply(.zero).y - before.y) < 1e-6,
                  "crop keeps the kept part in place")
            m.uncrop(top.id)
            check(m.layer(top.id)!.crop == [0, 0, 1, 1] && abs(m.layer(top.id)!.width - top.width) < 1e-9
                  && abs(m.layer(top.id)!.transform.tx - top.transform.tx) < 1e-6, "uncrop restores the layer")
            // The eyedropper's first pick floods from the click, even when
            // the user chose "Colour" first (contiguous then still off).
            m.update(bottom.id) { $0.matte.mode = .color }
            let waitBase = Date().addingTimeInterval(5)
            while m.bases[bottom.id] == nil, Date() < waitBase { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            m.pick(bottom.id, at: CGPoint(x: 0.02, y: 0.02), add: false)
            let picked = m.layer(bottom.id)!.matte
            check(picked.contiguous && picked.seeds.count == 1 && picked.key[0] < 0.01, "first eyedropper pick floods from the click")
            m.update(bottom.id) { $0.matte.mode = .none; $0.matte.seeds = [] }
            // Align through the model, as the sheet does: the top layer's
            // points land on the bottom layer's.
            let ok = m.align(top.id, to: bottom.id, p: [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.9, y: 0.7)],
                             q: [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.6, y: 0.9)], mode: .axes)
            let tl = m.layer(top.id)!, bl = m.layer(bottom.id)!
            let landed = tl.transform.apply(CGPoint(x: 0.9 * tl.width, y: 0.7 * tl.height))
            let target = bl.transform.apply(CGPoint(x: 0.6 * bl.width, y: 0.9 * bl.height))
            check(ok && hypot(landed.x - target.x, landed.y - target.y) < 1e-6, "align puts the second point on its match")
            m.update(top.id) { $0.transform = top.transform }
            // A board sent twice adds nothing new.
            let n0 = m.layers.count
            m.addFile(pngFile)
            check(m.layers.count == n0 + 1, "a file dropped again is a new layer")
            if let extra = m.layers.last?.id { m.remove(extra) }
            // Export, read back: transparent where nothing is drawn.
            m.update(top.id) { $0.transform.tx += 200 }       // side by side, a gap between
            m.exportLongSide = 1000
            guard let img = m.compositeImage(), let png = FigureMatte.png(img),
                  let rep = NSBitmapImageRep(data: png), let back = rep.cgImage, let bb = MatteBitmap(back) else {
                check(false, "composite exported"); return
            }
            check(rep.hasAlpha && max(back.width, back.height) == 1000, "composite PNG has alpha, long side 1000 (\(back.width)×\(back.height))")
            // Bottom-left of the right-hand (PDF) layer is unpainted page.
            check(alpha(bb, back.width - 5, back.height - 5) == 0, "export is transparent where no layer paints")
            check(alpha(bb, 5, 5) == 255, "the opaque image layer is opaque in the export")
            let pdfOut = OverlayRender.compositePDF(m.layers, k: 2, store: m.store, filesDir: m.filesDir)
            check(pdfOut.flatMap { PDFDocument(data: $0) }?.pageCount == 1, "composite PDF has one page")
        }
    }

    /// `Nebula --overlay-snapshot <out-dir>`: the overlay window with two
    /// drawn layers, side by side and aligned, saved as PNGs, so its layout
    /// can be looked at without the user's library.
    @MainActor
    static func snapshotCLI() -> Never {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--overlay-snapshot"), i + 1 < args.count else {
            print("usage: Nebula --overlay-snapshot <out-dir>"); exit(2)
        }
        let out = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nebula-overlay-shot-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A "map": dark sky with a source; a "contour plot": rings on white.
        func png(_ name: String, _ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> URL {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: MatteBitmap.space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            draw(ctx)
            let url = dir.appendingPathComponent(name)
            try? FigureMatte.png(ctx.makeImage()!)?.write(to: url)
            return url
        }
        let map = png("map.png", 600, 500) { c in
            c.setFillColor(CGColor(red: 0.02, green: 0.02, blue: 0.08, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 600, height: 500))
            for (r, a) in [(120.0, 0.25), (80.0, 0.5), (40.0, 0.9)] {
                c.setFillColor(CGColor(red: 1, green: 0.6, blue: 0.2, alpha: a))
                c.fillEllipse(in: CGRect(x: 300 - r, y: 250 - r, width: 2 * r, height: 2 * r))
            }
        }
        let contours = png("contours.png", 500, 500) { c in
            c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 500, height: 500))
            c.setStrokeColor(CGColor(red: 0.1, green: 0.3, blue: 1, alpha: 1)); c.setLineWidth(3)
            for r in stride(from: 40.0, through: 200, by: 40) { c.strokeEllipse(in: CGRect(x: 250 - r, y: 250 - r, width: 2 * r, height: 2 * r)) }
        }
        // `--figures <paper folder>`: two of that paper's figures from the
        // library NEBULA_LIBRARY points to (a copy), instead of drawn ones.
        let paper = args.firstIndex(of: "--figures").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        let store = PaperLibraryStore(root: paper == nil ? dir : PaperLibraryStore.defaultRoot)
        let m = OverlayModel(store: store, filesDir: dir.appendingPathComponent("files"), defaultsKey: "")
        if let paper {
            let figs = FigureGallery.load(store).filter { $0.folder == paper && $0.fig.located && !$0.fig.isTable }
            let maps = figs.filter { $0.fig.coarse == "sky map" }
            for g in (maps.count >= 2 ? maps : figs).prefix(2) { m.add(g); print("  layer: \(g.cite) \(g.fig.label)") }
            if m.layers.count == 2 { m.update(m.layers[1].id) { $0.opacity = 0.6 } }
        } else {
            m.addFile(map); m.addFile(contours)
            if m.layers.count == 2 { m.update(m.layers[1].id) { $0.matte.mode = .white; $0.opacity = 0.9 } }
        }
        // Wait for the previews.
        let until = Date().addingTimeInterval(10)
        while !m.busy.isEmpty || m.previews.count < m.layers.count, Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(rootView: FigureOverlayView(model: m))
        window.orderFrontRegardless()
        func shot(_ name: String) {
            for _ in 0..<20 { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
            guard let v = window.contentView else { return }
            v.layoutSubtreeIfNeeded()
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            let flat = NSImage(size: v.bounds.size, flipped: false) { r in
                NSColor.windowBackgroundColor.setFill(); r.fill(); rep.draw(in: r); return true
            }
            if let t = flat.tiffRepresentation, let r = NSBitmapImageRep(data: t) {
                try? r.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("\(name).png"))
            }
            print("  wrote \(name).png")
        }
        shot("overlay-1-two-layers")
        var failures = 0
        func probe(_ ok: Bool, _ what: String) { print("  \(ok ? "PASS" : "FAIL")  \(what)"); if !ok { failures += 1 } }

        // The canvas: drag a crop box with real mouse events, through the
        // view → canvas → layer conversion.
        if let top = m.layers.last {
            let cw = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
            let canvas = OverlayCanvasView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            canvas.model = m
            cw.contentView = canvas
            canvas.fit()
            m.selected = top.id
            m.tool = .crop
            // The layer's centre quarter, in window coordinates (y up).
            let c0 = canvas.toView(top.transform.apply(CGPoint(x: top.width * 0.25, y: top.height * 0.25)))
            let c1 = canvas.toView(top.transform.apply(CGPoint(x: top.width * 0.75, y: top.height * 0.75)))
            func ev(_ type: NSEvent.EventType, _ v: CGPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: CGPoint(x: v.x, y: 600 - v.y), modifierFlags: [], timestamp: 0,
                                   windowNumber: cw.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            canvas.mouseDown(with: ev(.leftMouseDown, c0))
            canvas.mouseDragged(with: ev(.leftMouseDragged, c1))
            canvas.mouseUp(with: ev(.leftMouseUp, c1))
            let after = m.layer(top.id)!
            probe(abs(after.crop[0] - 0.25) < 0.01 && abs(after.crop[2] - 0.5) < 0.01 && abs(after.crop[3] - 0.5) < 0.01,
                  "crop box dragged on the canvas keeps the middle (crop \(after.crop.map { String(format: "%.3f", $0) }))")
            let kept = after.transform.apply(.zero), was = top.transform.apply(CGPoint(x: top.width * 0.25, y: top.height * 0.25))
            probe(hypot(kept.x - was.x, kept.y - was.y) < 1, "the cropped part stays where it was on the canvas")
            // Move by dragging.
            m.tool = .move
            let mid = canvas.toView(after.transform.apply(CGPoint(x: after.width / 2, y: after.height / 2)))
            canvas.mouseDown(with: ev(.leftMouseDown, mid))
            canvas.mouseDragged(with: ev(.leftMouseDragged, CGPoint(x: mid.x + 40, y: mid.y + 10)))
            canvas.mouseUp(with: ev(.leftMouseUp, CGPoint(x: mid.x + 40, y: mid.y + 10)))
            let moved = m.layer(top.id)!.transform
            probe(abs((moved.tx - after.transform.tx) * Double(canvas.zoom) - 40) < 0.5 && abs((moved.ty - after.transform.ty) * Double(canvas.zoom) - 10) < 0.5,
                  "dragging moves the layer by the mouse distance")
            m.uncrop(top.id)
            m.update(top.id) { $0.transform = top.transform }
            m.tool = .move
        }

        // How long a full-size export takes.
        let t0 = Date()
        let timed = m.compositeImage()
        print(String(format: "  composite export %d px: %.2f s", m.exportLongSide, Date().timeIntervalSince(t0)))
        probe(timed != nil, "composite renders")

        // Subject mode on each layer: what Vision finds.
        for l in m.layers {
            var s = l; s.matte.mode = .subject
            let t1 = Date()
            let r = OverlayRender.layerImage(s, ppp: 1200 / max(CGFloat(max(l.width, l.height)), 1), maxSide: 1200, store: m.store, filesDir: m.filesDir)
            var clear = 0.0
            if let r, r.lifted, let b = MatteBitmap(r.matted) {
                clear = Double((0..<(b.width * b.height)).filter { b.px[$0 * 4 + 3] == 0 }.count) / Double(b.width * b.height)
                probe(r.matted.width == r.base.width && r.matted.height == r.base.height, "subject mask keeps the size (\(l.name))")
            }
            print(String(format: "  subject on %@: %@, %.0f%% clear, %.2f s", l.name, (r?.lifted ?? false) ? "found" : "none found",
                         clear * 100, Date().timeIntervalSince(t1)))
        }
        m.backdrop = .slate
        shot("overlay-2-dark-backdrop")
        for l in m.layers {
            if let img = m.layerExport(l.id), let data = FigureMatte.png(img) {
                try? data.write(to: out.appendingPathComponent("overlay-layer-\(m.layers.firstIndex(of: l)!).png"))
            }
        }
        if let img = m.compositeImage(), let data = FigureMatte.png(img) {
            try? data.write(to: out.appendingPathComponent("overlay-3-export.png"))
            print("  wrote overlay-3-export.png (\(img.width)×\(img.height))")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
