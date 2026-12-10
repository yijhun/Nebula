import SwiftUI

/// Every open paper in one list, for when the tab bar is too crowded to
/// read: authors and year, the title under it, filter as you type. Opens as
/// a popover from the tab bar; the pin docks it on the left of the window,
/// where it stays (remembered) until unpinned.
struct OpenPapersList: View {
    @ObservedObject var session: ReaderSession
    @ObservedObject var ctrl: ReaderController
    /// Docked on the left (true) or in the tab bar's popover (false).
    var docked: Bool
    /// Close the popover (after a pick or a pin).
    var dismiss: () -> Void = {}

    @AppStorage("readerOpenListPinned") private var pinned = false
    @State private var query = ""
    @State private var hovered: UUID?

    private var shown: [ReaderTab] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return session.tabs }
        return session.tabs.filter { t in
            let hay = "\(session.label(t)) \(session.paperTitle(t) ?? "") \(t.folder ?? t.url.lastPathComponent)".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(LZ("開啟的論文")).font(.headline)
                Text("\(session.tabs.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button {
                    pinned.toggle()
                    dismiss()
                } label: { Image(systemName: pinned ? "pin.slash" : "pin") }
                    .buttonStyle(.borderless)
                    .help(pinned ? LZ("取消釘住側欄") : LZ("釘在視窗左邊"))
            }
            .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 6)
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                TextField(LZ("篩選：作者、年份、標題"), text: $query)
                    .textFieldStyle(.plain)
                    .onSubmit { if let t = shown.first { pick(t) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 8).padding(.bottom, 6)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(shown) { t in row(t).id(t.id) }
                        if shown.isEmpty {
                            Text(session.tabs.isEmpty ? LZ("還沒有開啟的論文") : LZ("沒有符合的論文"))
                                .font(.callout).foregroundStyle(.secondary).padding(.top, 20)
                        }
                    }
                    .padding(6)
                }
                .onAppear { if let id = session.activeID { proxy.scrollTo(id, anchor: .center) } }
            }
        }
        .frame(width: docked ? nil : 340, height: docked ? nil : 460)
        .background(docked ? Color(nsColor: .underPageBackgroundColor).opacity(0.35) : Color.clear)
    }

    private func row(_ t: ReaderTab) -> some View {
        let active = t.id == session.activeID && !session.showLibrary
        return HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.label(t)).font(.callout.weight(active ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(session.isLive(t.id) || active ? .primary : .secondary)
                if let title = session.paperTitle(t) {
                    Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Button { ctrl.detachCurrentIf(t.id); session.close(t.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.borderless)
            .opacity(hovered == t.id || active ? 1 : 0)
            .help(LZ("關閉分頁"))
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(active ? Color.accentColor.opacity(0.18) : (hovered == t.id ? Color.primary.opacity(0.06) : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { hovered = $0 ? t.id : (hovered == t.id ? nil : hovered) }
        .onTapGesture { pick(t) }
        .help(session.isLive(t.id) ? "" : LZ("休眠中：點了才載入"))
    }

    private func pick(_ t: ReaderTab) {
        session.select(t.id)
        if !docked { dismiss() }
    }
}
