import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The overlay window (PAPER-LIBRARY.md §7.5): a canvas in the middle, layers
// and their settings on the right, tools and export along the top.

struct FigureOverlayView: View {
    @ObservedObject var model: OverlayModel
    @State private var aligning: UUID?
    @State private var dropping = false

    init(model: OverlayModel = .shared) { self.model = model }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                toolbar
                Divider()
                ZStack {
                    OverlayCanvas(model: model)
                    if model.layers.isEmpty { emptyHint }
                    if dropping { RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3).padding(4) }
                }
                .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
                    for p in providers {
                        _ = p.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            DispatchQueue.main.async { model.addFile(url) }
                        }
                    }
                    return true
                }
                Divider()
                HStack {
                    Text(model.status.isEmpty ? hint : model.status)
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
            .frame(minWidth: 520)
            sidebar.sidePane("overlaySidebar", min: 300, ideal: 340, max: 600)
        }
        .frame(minWidth: 940, minHeight: 620)
        .sheet(item: Binding(get: { aligning.map(AlignID.init) }, set: { aligning = $0?.id })) { a in
            OverlayAlignSheet(model: model, moving: a.id) { aligning = nil }
        }
    }

    private struct AlignID: Identifiable { let id: UUID }

    private var hint: String {
        switch model.tool {
        case .move: return LZ("拖動移動圖層；拖角落縮放（按住 Shift 可只拉長寬其中一邊）；捏合或 ⌘ 加捲動縮放畫面")
        case .pick: return LZ("點圖上要變透明的顏色；Shift 點可多選幾個地方")
        case .crop: return LZ("在目前圖層上框出要留下的區塊（例如 Fig. 3 的 b 小圖）")
        }
    }

    private var emptyHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "square.3.layers.3d").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(LZ("從圖庫右鍵「疊圖／去背」或比較板的「疊圖」加入圖，也可以把自己的 PNG、PDF 拖進來"))
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 360)
        }
    }

    // MARK: top

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $model.tool) {
                Label(LZ("移動"), systemImage: "arrow.up.and.down.and.arrow.left.and.right").tag(OverlayModel.Tool.move)
                Label(LZ("滴管去背"), systemImage: "eyedropper").tag(OverlayModel.Tool.pick)
                Label(LZ("框選區塊"), systemImage: "crop").tag(OverlayModel.Tool.crop)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Button { model.fitRequest += 1 } label: { Label(LZ("符合視窗"), systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
                .help(LZ("符合視窗"))
            Picker(LZ("背景"), selection: $model.backdrop) {
                ForEach(OverlayModel.Backdrop.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .fixedSize()
            Spacer()
            Menu {
                Button(LZ("複製合成圖（透明 PNG）")) { model.copyComposite() }
                Button(LZ("存成 PNG…")) { model.saveComposite(pdf: false) }
                Button(LZ("存成 PDF…")) { model.saveComposite(pdf: true) }
                Divider()
                Picker(LZ("匯出長邊"), selection: $model.exportLongSide) {
                    ForEach([1600, 2400, 3000, 4000, 6000], id: \.self) { Text("\($0) px").tag($0) }
                }
            } label: {
                Label(LZ("匯出"), systemImage: "square.and.arrow.up")
            } primaryAction: {
                model.copyComposite()
            }
            .fixedSize()
            .disabled(model.layers.isEmpty)
            // Drag this into Keynote: the composite as a transparent PNG.
            Image(systemName: "hand.draw")
                .padding(6)
                .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .help(LZ("把合成圖拖進 Keynote"))
                .onDrag {
                    guard let url = model.compositeFile() else { return NSItemProvider() }
                    return NSItemProvider(contentsOf: url) ?? NSItemProvider()
                }
                .opacity(model.layers.isEmpty ? 0.4 : 1)
        }
        .controlSize(.large)
        .padding(8)
    }

    // MARK: right

    private var sidebar: some View {
        VSplitView {
            layerList.frame(minHeight: 160, idealHeight: 220)
            ScrollView { inspector.padding(12) }.frame(minHeight: 260)
        }
    }

    private var layerList: some View {
        VStack(spacing: 0) {
            HStack {
                Text(LZ("圖層")).font(.headline)
                Spacer()
                Button(role: .destructive) { model.removeAll() } label: { Text(LZ("全部清除")) }
                    .disabled(model.layers.isEmpty)
            }
            .padding(8)
            List(selection: $model.selected) {
                // Top of the stack first, as in Keynote.
                ForEach(model.layers.reversed()) { l in
                    HStack(spacing: 8) {
                        Button { model.update(l.id) { $0.visible.toggle() } } label: {
                            Image(systemName: l.visible ? "eye" : "eye.slash")
                        }
                        .buttonStyle(.borderless)
                        ZStack {
                            Checkerboard()
                            if let p = model.previews[l.id] {
                                Image(decorative: p, scale: 1).resizable().scaledToFit()
                            } else if model.busy.contains(l.id) {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .frame(width: 44, height: 32).clipShape(RoundedRectangle(cornerRadius: 3))
                        Text(l.name).lineLimit(1)
                        Spacer()
                        if model.busy.contains(l.id) { ProgressView().controlSize(.small) }
                    }
                    .tag(l.id)
                    .contextMenu {
                        Button(LZ("上移一層")) { model.move(l.id, up: true) }
                        Button(LZ("下移一層")) { model.move(l.id, up: false) }
                        Button(LZ("複製圖層")) { model.duplicate(l.id) }
                        Button(LZ("複製這一層（透明 PNG）")) { model.copyLayer(l.id) }
                        Divider()
                        Button(LZ("刪除圖層"), role: .destructive) { model.remove(l.id) }
                    }
                }
            }
            HStack {
                Button { if let s = model.selected { model.move(s, up: true) } } label: { Image(systemName: "arrow.up") }
                    .help(LZ("上移一層"))
                Button { if let s = model.selected { model.move(s, up: false) } } label: { Image(systemName: "arrow.down") }
                    .help(LZ("下移一層"))
                Button { if let s = model.selected { model.duplicate(s) } } label: { Image(systemName: "plus.square.on.square") }
                    .help(LZ("複製圖層"))
                Button { if let s = model.selected { model.remove(s) } } label: { Image(systemName: "trash") }
                    .help(LZ("刪除圖層"))
                Spacer()
            }
            .buttonStyle(.borderless)
            .disabled(model.selected == nil)
            .padding(8)
        }
    }

    @ViewBuilder private var inspector: some View {
        if let l = model.current {
            VStack(alignment: .leading, spacing: 12) {
                Text(l.name).font(.title3).bold().lineLimit(2)

                group(LZ("去背")) {
                    Picker("", selection: binding(l.id, \.matte.mode)) {
                        Text(LZ("不去背")).tag(MatteSettings.Mode.none)
                        Text(LZ("白底")).tag(MatteSettings.Mode.white)
                        Text(LZ("指定顏色")).tag(MatteSettings.Mode.color)
                        Text(LZ("主體")).tag(MatteSettings.Mode.subject)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    switch l.matte.mode {
                    case .white, .color:
                        if l.matte.mode == .color {
                            HStack {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(.sRGB, red: l.matte.key[safe: 0] ?? 1, green: l.matte.key[safe: 1] ?? 1, blue: l.matte.key[safe: 2] ?? 1))
                                    .frame(width: 28, height: 20)
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary))
                                Button { model.tool = .pick } label: { Label(LZ("用滴管點圖"), systemImage: "eyedropper") }
                                if !l.matte.seeds.isEmpty {
                                    Text(String(format: LZ("%d 個點"), l.matte.seeds.count)).foregroundStyle(.secondary)
                                }
                            }
                        }
                        HStack {
                            Text(LZ("容許度"))
                            Slider(value: binding(l.id, \.matte.tolerance), in: 0...0.6)
                            Text(String(format: "%.0f%%", l.matte.tolerance * 100)).monospacedDigit().frame(width: 40)
                        }
                        Toggle(l.matte.mode == .white ? LZ("只去掉跟邊緣相連的白色（圖裡的白色留著）")
                                                      : LZ("只去掉跟點選處相連的顏色"),
                               isOn: binding(l.id, \.matte.contiguous))
                        if !l.matte.contiguous {
                            Toggle(LZ("保留圖內的小塊（亮點、白字）"), isOn: binding(l.id, \.matte.keepSmall))
                        }
                    case .subject:
                        Text(model.noSubject.contains(l.id)
                             ? LZ("找不到主體（座標圖通常沒有），請改用白底或指定顏色")
                             : LZ("用 macOS 的主體辨識把物體摳出來，適合照片、示意圖"))
                            .font(.callout).foregroundStyle(.secondary)
                    case .none:
                        EmptyView()
                    }
                }

                group(LZ("外觀")) {
                    HStack {
                        Text(LZ("不透明度"))
                        Slider(value: binding(l.id, \.opacity), in: 0...1)
                        Text(String(format: "%.0f%%", l.opacity * 100)).monospacedDigit().frame(width: 40)
                    }
                    Picker(LZ("混合模式"), selection: binding(l.id, \.blend)) {
                        ForEach(OverlayBlend.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }

                group(LZ("區塊")) {
                    HStack {
                        Button { model.tool = .crop } label: { Label(LZ("框選區塊"), systemImage: "crop") }
                        Button(LZ("還原整張")) { model.uncrop(l.id) }.disabled(l.crop == [0, 0, 1, 1])
                    }
                }

                group(LZ("位置與大小")) {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("X"); number(l.id, \.transform.tx)
                            Text("Y"); number(l.id, \.transform.ty)
                        }
                        GridRow {
                            Text(LZ("寬倍率")); number(l.id, \.transform.sx, digits: 4)
                            Text(LZ("高倍率")); number(l.id, \.transform.sy, digits: 4)
                        }
                        GridRow {
                            Text(LZ("旋轉°"))
                            TextField("", value: Binding(get: { (model.layer(l.id)?.transform.rotation ?? 0) * 180 / .pi },
                                                         set: { v in model.update(l.id) { $0.transform.rotation = v * .pi / 180 } }),
                                      format: .number.precision(.fractionLength(0...2)))
                                .textFieldStyle(.roundedBorder).frame(width: 80)
                        }
                    }
                    HStack {
                        Button { aligning = l.id } label: { Label(LZ("兩點對齊…"), systemImage: "scope") }
                            .disabled(model.layers.count < 2)
                        Menu(LZ("與某層同寬")) {
                            ForEach(model.layers.filter { $0.id != l.id }) { r in
                                Button(r.name) { model.matchWidth(l.id, to: r.id) }
                            }
                        }
                        .fixedSize()
                        .disabled(model.layers.count < 2)
                    }
                }

                Button { model.copyLayer(l.id) } label: { Label(LZ("複製這一層（透明 PNG）"), systemImage: "doc.on.doc") }
            }
            .controlSize(.large)
        } else {
            Text(LZ("選一個圖層來調整")).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }

    private func group<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }

    private func binding<T: Equatable>(_ id: UUID, _ key: WritableKeyPath<OverlayLayer, T>) -> Binding<T> {
        Binding(get: { model.layer(id)?[keyPath: key] ?? OverlayLayerDefaults.value(key) },
                set: { v in model.update(id) { $0[keyPath: key] = v } })
    }

    private func number(_ id: UUID, _ key: WritableKeyPath<OverlayLayer, Double>, digits: Int = 1) -> some View {
        TextField("", value: binding(id, key), format: .number.precision(.fractionLength(0...digits)))
            .textFieldStyle(.roundedBorder).frame(width: 80)
    }
}

/// Fallbacks for a binding whose layer was just removed.
private enum OverlayLayerDefaults {
    static let layer = OverlayLayer(source: .file(""), name: "", width: 1, height: 1)
    static func value<T>(_ key: WritableKeyPath<OverlayLayer, T>) -> T { layer[keyPath: key] }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// The transparent-area pattern.
struct Checkerboard: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            let s: CGFloat = 8
            for y in stride(from: 0, to: size.height, by: s) {
                for x in stride(from: 0, to: size.width, by: s) where (Int(x / s) + Int(y / s)) % 2 == 0 {
                    ctx.fill(Path(CGRect(x: x, y: y, width: s, height: s)), with: .color(Color(white: 0.86)))
                }
            }
        }
    }
}

// MARK: - Canvas

struct OverlayCanvas: NSViewRepresentable {
    @ObservedObject var model: OverlayModel

    func makeNSView(context: Context) -> OverlayCanvasView {
        let v = OverlayCanvasView()
        v.model = model
        return v
    }

    func updateNSView(_ v: OverlayCanvasView, context: Context) {
        v.model = model
        if v.fitSeen != model.fitRequest { v.fitSeen = model.fitRequest; v.fitPending = true; v.needsLayout = true }
        v.needsDisplay = true
    }
}

/// Draws the layers through `OverlayRender.draw`, so what is on screen is
/// what gets exported. View points = (canvas − origin) × zoom.
final class OverlayCanvasView: NSView {
    weak var model: OverlayModel?
    var zoom: CGFloat = 1
    var origin = CGPoint.zero
    var fitSeen = -1
    var fitPending = true

    private enum Drag {
        case move(id: UUID, start: CGPoint, t0: OverlayTransform)
        case scale(id: UUID, anchor: CGPoint, corner0: CGPoint, t0: OverlayTransform, free: Bool, anchorLocal: CGPoint)
        case crop(id: UUID, start: CGPoint, now: CGPoint)
        case pan(start: CGPoint, origin0: CGPoint)
    }
    private var drag: Drag?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func toCanvas(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / zoom + origin.x, y: p.y / zoom + origin.y) }
    func toView(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - origin.x) * zoom, y: (p.y - origin.y) * zoom) }

    override func layout() {
        super.layout()
        if fitPending, bounds.width > 10 { fit() }
    }

    func fit() {
        guard let model, let box = OverlayRender.bounds(model.layers), box.width > 0, box.height > 0 else { return }
        fitPending = false
        let m: CGFloat = 24
        zoom = max(0.02, min((bounds.width - 2 * m) / box.width, (bounds.height - 2 * m) / box.height))
        origin = CGPoint(x: box.midX - bounds.width / 2 / zoom, y: box.midY - bounds.height / 2 / zoom)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let model else { return }
        if let c = model.backdrop.color {
            c.setFill(); bounds.fill()
        } else {
            NSColor.white.setFill(); bounds.fill()
            NSColor(white: 0.86, alpha: 1).setFill()
            let s: CGFloat = 10
            var y: CGFloat = 0
            while y < bounds.height {
                var x: CGFloat = (Int(y / s) % 2 == 0) ? 0 : s
                while x < bounds.width { NSRect(x: x, y: y, width: s, height: s).fill(); x += 2 * s }
                y += s
            }
        }
        ctx.saveGState()
        ctx.scaleBy(x: zoom, y: zoom)
        ctx.translateBy(x: -origin.x, y: -origin.y)
        OverlayRender.draw(model.drawable, in: ctx)
        ctx.restoreGState()

        // The selected layer's outline and corner handles, in view space.
        if let l = model.current, l.visible {
            let c = l.corners.map(toView)
            let path = NSBezierPath()
            path.move(to: c[0]); c.dropFirst().forEach { path.line(to: $0) }; path.close()
            NSColor.controlAccentColor.setStroke()
            path.lineWidth = 1.5
            path.setLineDash([5, 3], count: 2, phase: 0)
            path.stroke()
            if model.tool == .move {
                for p in c {
                    let r = NSRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
                    NSColor.white.setFill(); r.fill()
                    NSColor.controlAccentColor.setStroke(); NSBezierPath(rect: r).stroke()
                }
            }
            // Picked points.
            if l.matte.mode == .color {
                for s in l.matte.seeds where s.count == 2 {
                    let p = toView(l.transform.apply(CGPoint(x: s[0] * l.width, y: s[1] * l.height)))
                    let r = NSRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
                    NSColor.systemPink.setStroke()
                    let o = NSBezierPath(ovalIn: r); o.lineWidth = 2; o.stroke()
                }
            }
        }
        if case let .crop(_, a, b)? = drag {
            let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill(); r.fill()
            NSColor.controlAccentColor.setStroke(); NSBezierPath(rect: r).stroke()
        }
    }

    // MARK: mouse

    private func hit(_ canvas: CGPoint) -> OverlayLayer? {
        model?.layers.reversed().first { $0.visible && $0.contains(canvas) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let model else { return }
        let v = convert(event.locationInWindow, from: nil)
        let p = toCanvas(v)
        switch model.tool {
        case .move:
            if let l = model.current, l.visible {
                let c = l.corners
                for (i, corner) in c.enumerated() where hypot(toView(corner).x - v.x, toView(corner).y - v.y) < 9 {
                    let a = (i + 2) % 4
                    let localCorners = [CGPoint.zero, CGPoint(x: l.width, y: 0), CGPoint(x: l.width, y: l.height), CGPoint(x: 0, y: l.height)]
                    drag = .scale(id: l.id, anchor: c[a], corner0: corner, t0: l.transform,
                                  free: event.modifierFlags.contains(.shift), anchorLocal: localCorners[a])
                    return
                }
            }
            let target = (model.current.flatMap { $0.visible && $0.contains(p) ? $0 : nil }) ?? hit(p)
            if let t = target {
                model.selected = t.id
                drag = .move(id: t.id, start: p, t0: t.transform)
            } else {
                drag = .pan(start: v, origin0: origin)
            }
        case .pick:
            guard let t = (model.current.flatMap { $0.contains(p) ? $0 : nil }) ?? hit(p) else { return }
            model.selected = t.id
            let local = t.transform.invert(p)
            model.pick(t.id, at: CGPoint(x: local.x / t.width, y: local.y / t.height), add: event.modifierFlags.contains(.shift))
        case .crop:
            guard let t = model.current ?? hit(p) else { return }
            model.selected = t.id
            drag = .crop(id: t.id, start: v, now: v)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let model, let d = drag else { return }
        let v = convert(event.locationInWindow, from: nil)
        let p = toCanvas(v)
        switch d {
        case let .move(id, start, t0):
            model.update(id) { $0.transform.tx = t0.tx + Double(p.x - start.x); $0.transform.ty = t0.ty + Double(p.y - start.y) }
        case let .scale(id, anchor, corner0, t0, free, anchorLocal):
            var t = t0
            if free && t0.rotation == 0 {
                let fx = abs(corner0.x - anchor.x) > 1e-6 ? (p.x - anchor.x) / (corner0.x - anchor.x) : 1
                let fy = abs(corner0.y - anchor.y) > 1e-6 ? (p.y - anchor.y) / (corner0.y - anchor.y) : 1
                t.sx = t0.sx * Double(max(0.01, fx)); t.sy = t0.sy * Double(max(0.01, fy))
            } else {
                let f = hypot(p.x - anchor.x, p.y - anchor.y) / max(1e-6, hypot(corner0.x - anchor.x, corner0.y - anchor.y))
                t.sx = t0.sx * Double(max(0.01, f)); t.sy = t0.sy * Double(max(0.01, f))
            }
            // Keep the opposite corner where it was.
            t.tx = 0; t.ty = 0
            let m = t.apply(anchorLocal)
            t.tx = Double(anchor.x - m.x); t.ty = Double(anchor.y - m.y)
            model.update(id) { $0.transform = t }
        case let .crop(id, start, _):
            drag = .crop(id: id, start: start, now: v)
        case let .pan(start, o0):
            origin = CGPoint(x: o0.x - (v.x - start.x) / zoom, y: o0.y - (v.y - start.y) / zoom)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { drag = nil; needsDisplay = true }
        guard let model, case let .crop(id, a, b)? = drag, let l = model.layer(id) else { return }
        guard abs(a.x - b.x) > 4, abs(a.y - b.y) > 4 else { return }
        let corners = [a, b, CGPoint(x: a.x, y: b.y), CGPoint(x: b.x, y: a.y)].map { l.transform.invert(toCanvas($0)) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        model.crop(id, to: CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!))
        model.tool = .move
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            zoomBy(1 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1), at: convert(event.locationInWindow, from: nil))
        } else {
            origin.x -= event.scrollingDeltaX / zoom
            origin.y -= event.scrollingDeltaY / zoom
            needsDisplay = true
        }
    }

    override func magnify(with event: NSEvent) {
        zoomBy(1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }

    private func zoomBy(_ f: CGFloat, at v: CGPoint) {
        let before = toCanvas(v)
        zoom = max(0.02, min(40, zoom * f))
        origin = CGPoint(x: before.x - v.x / zoom, y: before.y - v.y / zoom)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        guard let model, let id = model.selected else { return super.keyDown(with: event) }
        let step = Double((event.modifierFlags.contains(.shift) ? 10 : 1) / zoom)
        switch event.keyCode {
        case 123: model.update(id) { $0.transform.tx -= step }
        case 124: model.update(id) { $0.transform.tx += step }
        case 125: model.update(id) { $0.transform.ty += step }
        case 126: model.update(id) { $0.transform.ty -= step }
        default: super.keyDown(with: event)
        }
        needsDisplay = true
    }
}

// MARK: - Two-point alignment sheet

/// The layer to move on the left, the one to line it up with on the right.
/// Click two points on each (say two tick marks, or two stars), in the same
/// order; drag a point to adjust it.
struct OverlayAlignSheet: View {
    @ObservedObject var model: OverlayModel
    let moving: UUID
    let done: () -> Void
    @State private var reference: UUID?
    @State private var mode: OverlayAlign.Mode = .axes
    @State private var p: [CGPoint] = []      // 0…1 in the moving layer
    @State private var q: [CGPoint] = []      // 0…1 in the reference layer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(LZ("兩點對齊")).font(.title2).bold()
            Text(LZ("在兩邊依同樣順序各點兩個對應的點（例如兩個座標刻度，或兩顆星）。點錯了可以拖動。"))
                .foregroundStyle(.secondary)
            HStack {
                Picker(LZ("方式"), selection: $mode) {
                    Text(LZ("座標軸（x、y 分開縮放，不旋轉）")).tag(OverlayAlign.Mode.axes)
                    Text(LZ("等比縮放＋旋轉")).tag(OverlayAlign.Mode.similarity)
                }
                .fixedSize()
                Spacer()
                Picker(LZ("對齊到"), selection: $reference) {
                    ForEach(model.layers.filter { $0.id != moving }) { Text($0.name).tag(Optional($0.id)) }
                }
                .frame(maxWidth: 320)
            }
            HStack(spacing: 12) {
                pane(title: LZ("要移動的圖"), id: moving, points: $p)
                pane(title: LZ("對齊到"), id: reference, points: $q)
            }
            HStack {
                Button(LZ("重來")) { p = []; q = [] }
                Spacer()
                Button(LZ("取消"), role: .cancel) { done() }.keyboardShortcut(.cancelAction)
                Button(LZ("套用")) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(p.count < 2 || q.count < 2)
            }
        }
        .controlSize(.large)
        .padding(18)
        .frame(minWidth: 960, minHeight: 640)
        .onAppear {
            reference = model.layers.first { $0.id != moving }?.id
        }
        .onChange(of: reference) { q = [] }
    }

    private func pane(title: String, id: UUID?, points: Binding<[CGPoint]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if let id, let img = model.bases[id] ?? model.previews[id] {
                PointPicker(image: img, points: points)
            } else {
                Rectangle().fill(.quaternary)
            }
            Text(String(format: LZ("已點 %d / 2"), points.wrappedValue.count)).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func apply() {
        guard let rid = reference, model.align(moving, to: rid, p: p, q: q, mode: mode) else { return }
        done()
    }
}

/// An image with up to two numbered points on it, and a loupe that shows the
/// area under the pointer four times larger.
struct PointPicker: View {
    let image: CGImage
    @Binding var points: [CGPoint]
    @State private var hover: CGPoint?
    @State private var dragging: Int?

    var body: some View {
        GeometryReader { geo in
            let fit = fitRect(in: geo.size)
            ZStack(alignment: .topLeading) {
                Checkerboard()
                Image(decorative: image, scale: 1).resizable()
                    .frame(width: fit.width, height: fit.height)
                    .offset(x: fit.minX, y: fit.minY)
                ForEach(Array(points.enumerated()), id: \.offset) { i, p in
                    marker(i + 1).position(x: fit.minX + p.x * fit.width, y: fit.minY + p.y * fit.height)
                }
                if let h = hover { loupe(at: h, fit: fit, size: geo.size) }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let n = norm(g.location, fit)
                    if dragging == nil {
                        if let i = points.firstIndex(where: { hypot(($0.x - n.x) * fit.width, ($0.y - n.y) * fit.height) < 12 }) {
                            dragging = i
                        } else if points.count < 2 {
                            points.append(n); dragging = points.count - 1
                        } else {
                            dragging = -1
                        }
                    }
                    if let i = dragging, i >= 0 { points[i] = n }
                    hover = g.location
                }
                .onEnded { _ in dragging = nil })
            .onContinuousHover { phase in
                if case let .active(p) = phase { hover = p } else { hover = nil }
            }
            .clipped()
        }
    }

    private func fitRect(in size: CGSize) -> CGRect {
        let iw = CGFloat(image.width), ih = CGFloat(image.height)
        let k = min(size.width / iw, size.height / ih)
        let w = iw * k, h = ih * k
        return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
    }

    private func norm(_ p: CGPoint, _ fit: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (p.x - fit.minX) / fit.width)), y: min(1, max(0, (p.y - fit.minY) / fit.height)))
    }

    private func marker(_ n: Int) -> some View {
        ZStack {
            Circle().stroke(Color.pink, lineWidth: 2).frame(width: 16, height: 16)
            Path { p in p.move(to: CGPoint(x: 0, y: 8)); p.addLine(to: CGPoint(x: 16, y: 8))
                       p.move(to: CGPoint(x: 8, y: 0)); p.addLine(to: CGPoint(x: 8, y: 16)) }
                .stroke(Color.pink, lineWidth: 1).frame(width: 16, height: 16)
            Text("\(n)").font(.caption.bold()).foregroundStyle(.white)
                .padding(2).background(Color.pink, in: Circle()).offset(x: 12, y: -12)
        }
    }

    /// Four times larger around the pointer, in the corner away from it.
    private func loupe(at h: CGPoint, fit: CGRect, size: CGSize) -> some View {
        let side: CGFloat = 150, z: CGFloat = 4
        let right = h.x < size.width / 2
        let corner = CGPoint(x: right ? size.width - side - 8 : 8, y: 8)
        return ZStack(alignment: .topLeading) {
            Color.white
            Image(decorative: image, scale: 1).resizable()
                .frame(width: fit.width * z, height: fit.height * z)
                .offset(x: side / 2 - (h.x - fit.minX) * z, y: side / 2 - (h.y - fit.minY) * z)
            Path { p in p.move(to: CGPoint(x: side / 2, y: 0)); p.addLine(to: CGPoint(x: side / 2, y: side))
                       p.move(to: CGPoint(x: 0, y: side / 2)); p.addLine(to: CGPoint(x: side, y: side / 2)) }
                .stroke(Color.pink.opacity(0.8), lineWidth: 1)
        }
        .frame(width: side, height: side, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary))
        .offset(x: corner.x, y: corner.y)
        .allowsHitTesting(false)
    }
}
