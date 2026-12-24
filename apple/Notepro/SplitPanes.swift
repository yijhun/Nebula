import SwiftUI
import AppKit

// Side panes that are easy to resize: a wider area to grab a divider by, and
// panes that open at the width they were last dragged to.

/// AppKit lets go of a thin divider about 2 pt either side of the line. This
/// takes a press a few points further out as one on the divider, in every
/// split view of the app (NSSplitView then does the dragging, so the panes'
/// minimum and maximum widths still hold), and shows the resize cursor there.
@MainActor
enum DividerGrab {
    /// How far outside AppKit's own area a press still counts, in points.
    static let extra: CGFloat = 5

    private static var monitor: Any?
    private static var keyObserver: Any?
    private static var showingCursor = false

    static func install() {
        guard monitor == nil else { return }
        // The cursor needs mouse moves, which windows do not report by default.
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { n in
            MainActor.assumeIsolated { (n.object as? NSWindow)?.acceptsMouseMovedEvents = true }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { e in
            MainActor.assumeIsolated { e.type == .leftMouseDown ? press(e) : move(e) }
        }
    }

    /// The press, moved onto the divider when it is just beside one.
    static func press(_ e: NSEvent) -> NSEvent {
        guard let w = e.window, let hit = divider(near: e.locationInWindow, in: w) else { return e }
        return NSEvent.mouseEvent(with: .leftMouseDown, location: hit.point, modifierFlags: e.modifierFlags,
                                  timestamp: e.timestamp, windowNumber: e.windowNumber, context: nil,
                                  eventNumber: e.eventNumber, clickCount: e.clickCount, pressure: e.pressure) ?? e
    }

    private static func move(_ e: NSEvent) -> NSEvent {
        // A tracking area's event may carry no window; ask the key window.
        guard let w = e.window ?? NSApp.keyWindow else { return e }
        if let hit = divider(near: w.mouseLocationOutsideOfEventStream, in: w) {
            showingCursor = true
            // After the view under the mouse has set its own cursor.
            DispatchQueue.main.async {
                guard showingCursor else { return }
                (hit.split.isVertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
            }
        } else if showingCursor {
            showingCursor = false
            NSCursor.arrow.set()       // the view under the mouse may change it next
        }
        return e
    }

    /// The divider a point (in window coordinates) is just beside, and the
    /// nearest point where AppKit itself takes the press. nil when the point
    /// is on a divider already, away from any, or on a scroll bar or button.
    static func divider(near p: NSPoint, in window: NSWindow) -> (split: NSSplitView, point: NSPoint)? {
        guard let content = window.contentView else { return nil }
        let top = content.superview ?? content
        guard let under = top.hitTest(p), !(under is NSSplitView),
              !(under is NSScroller), !(under is NSButton) else { return nil }
        var v: NSView? = under.superview
        while let view = v {
            if let s = view as? NSSplitView, isNearEdge(s, s.convert(p, from: nil)) {
                for d in stride(from: CGFloat(1), through: extra, by: 1) {
                    for q in s.isVertical ? [NSPoint(x: p.x - d, y: p.y), NSPoint(x: p.x + d, y: p.y)]
                                          : [NSPoint(x: p.x, y: p.y - d), NSPoint(x: p.x, y: p.y + d)]
                    where top.hitTest(q) === s { return (s, q) }
                }
            }
            v = view.superview
        }
        return nil
    }

    /// Cheap check before hit-testing: is the point close to where two panes meet?
    private static func isNearEdge(_ s: NSSplitView, _ p: NSPoint) -> Bool {
        let at = s.isVertical ? p.x : p.y
        return s.arrangedSubviews.contains { sub in
            let f = sub.frame
            let edges = s.isVertical ? [f.minX, f.maxX] : [f.minY, f.maxY]
            return edges.contains { abs($0 - at) <= extra + 4 }
        }
    }
}

extension View {
    /// The first or last pane of an HSplitView: resizable between `min` and
    /// `max`, opening at the width it was last dragged to (`ideal` at first).
    /// HSplitView ignores idealWidth and would open it at its maximum.
    func sidePane(_ key: String, min: CGFloat, ideal: CGFloat, max: CGFloat) -> some View {
        frame(minWidth: min, idealWidth: ideal, maxWidth: max)
            .background(PaneWidthKeeper(key: key, range: min...max, ideal: ideal))
    }
}

struct PaneWidthKeeper: NSViewRepresentable {
    let key: String
    let range: ClosedRange<CGFloat>
    let ideal: CGFloat
    /// Tests keep their widths out of the user's settings.
    static var defaults = UserDefaults.standard

    func makeNSView(context: Context) -> Keeper { Keeper(self) }
    func updateNSView(_ v: Keeper, context: Context) {}

    final class Keeper: NSView {
        private let pane: PaneWidthKeeper
        private var name: String { "paneWidth.\(pane.key)" }
        private var observer: Any?
        private var placed = false

        init(_ pane: PaneWidthKeeper) { self.pane = pane; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        deinit { if let o = observer { NotificationCenter.default.removeObserver(o) } }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.place() } }
        }
        override func layout() {
            super.layout()
            if !placed, window != nil { DispatchQueue.main.async { [weak self] in self?.place() } }
        }

        /// The split view this pane is directly in, and the pane's view there.
        private func slot() -> (split: NSSplitView, pane: NSView)? {
            var v: NSView = self
            while let up = v.superview {
                if let s = up as? NSSplitView { return s.arrangedSubviews.contains(v) ? (s, v) : nil }
                // NSSplitView may wrap a pane; then the wrapper's child is the arranged one.
                if let s = up.superview as? NSSplitView, s.arrangedSubviews.contains(v) { return (s, v) }
                v = up
            }
            return nil
        }

        private func place() {
            guard !placed, let (s, view) = slot(), s.isVertical, s.bounds.width > 0,
                  s.arrangedSubviews.count > 1 else { return }
            placed = true
            let saved = PaneWidthKeeper.defaults.object(forKey: name) as? Double
            let w = Swift.min(Swift.max(saved.map { CGFloat($0) } ?? pane.ideal, pane.range.lowerBound), pane.range.upperBound)
            if s.arrangedSubviews.first === view {
                s.setPosition(w, ofDividerAt: 0)
            } else if s.arrangedSubviews.last === view {
                s.setPosition(s.bounds.width - w - s.dividerThickness, ofDividerAt: s.arrangedSubviews.count - 2)
            }
            observer = NotificationCenter.default.addObserver(
                forName: NSSplitView.didResizeSubviewsNotification, object: s, queue: nil) { [weak self, weak view] n in
                // Only a divider being dragged: not a window resize, nor
                // another pane opening.
                guard let self, let view, n.userInfo?["NSSplitViewDividerIndex"] != nil,
                      NSApp.currentEvent?.type == .leftMouseDragged,
                      self.pane.range.contains(view.frame.width.rounded()) else { return }
                PaneWidthKeeper.defaults.set(Double(view.frame.width), forKey: self.name)
            }
        }
    }
}
