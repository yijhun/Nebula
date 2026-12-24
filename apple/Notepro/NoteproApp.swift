import SwiftUI

/// Notepro — macOS shell (Spike B+).
/// SwiftUI + WKWebView. The web core owns editing + live preview +
/// Markdown→LaTeX; the native side owns the vault (file explorer), windows,
/// file I/O, and PDF export (Tectonic). The vault is shared across windows.
/// Holds quitting until every open editor's last edits are on disk — the
/// autosave runs ~2s after typing, and ⌘Q inside that window used to drop them.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        EditorModel.isTerminating = true
        let dirty = EditorModel.liveEditors.filter(\.isDirty)
        guard !dirty.isEmpty else { return .terminateNow }
        var remaining = dirty.count
        var failed: [String] = []
        var answered = false
        func finish() {
            guard !answered else { return }
            answered = true
            guard !failed.isEmpty else { sender.reply(toApplicationShouldTerminate: true); return }
            EditorModel.isTerminating = false
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = LZ("有檔案無法儲存")
            alert.informativeText = failed.joined(separator: "\n")
            alert.addButton(withTitle: LZ("不要結束"))
            alert.addButton(withTitle: LZ("仍要結束"))
            sender.reply(toApplicationShouldTerminate: alert.runModal() == .alertSecondButtonReturn)
        }
        for e in dirty {
            e.flushToDisk { ok in
                if !ok { failed.append(e.displayName) }
                remaining -= 1
                if remaining == 0 { finish() }
            }
        }
        // A wedged web view must not block quitting forever — but don't quit
        // silently over it either.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            guard !answered else { return }
            failed = dirty.filter(\.isDirty).map(\.displayName)
            finish()
        }
        return .terminateLater
    }

    /// The Nebula Dock icon (or Nebula.app opened again) means notes; the
    /// reader has its own icon (AppRoutes.swift).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { AppWindows.showNotes() }
        return false
    }

    /// `nebula://` links (the Nebula Papers icon, paper links from other
    /// apps) come here rather than to SwiftUI, which would open an extra
    /// window for each one, or, launching the app, none at all.
    func applicationWillFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { DividerGrab.install() }
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURLEvent(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: s), let route = AppRoute(url: url) else { return }
        MainActor.assumeIsolated { AppWindows.go(route) }
    }
}

/// `Nebula --mcp` runs the library/ADS tool server for the chat panel's AI
/// (see NebulaMCP) instead of the app; anything else launches the app.
@main
enum NebulaMain {
    static func main() {
        if CommandLine.arguments.contains("--mcp") { NebulaMCP.run() }
        if CommandLine.arguments.contains("--save-selftest") { SaveSelfTest.run() }
        if CommandLine.arguments.contains("--library-selftest") { LibrarySelfTest.run() }
        if CommandLine.arguments.contains("--reader-selftest") { ReaderSelfTest.run() }
        if CommandLine.arguments.contains("--perf-selftest") { MainActor.assumeIsolated { PerfSelfTest.run() } }
        if CommandLine.arguments.contains("--reader-snapshot") { MainActor.assumeIsolated { ReaderSnapshot.run() } }
        if CommandLine.arguments.contains("--zotero-import-report") { ZoteroImportReport.runCLI() }
        if CommandLine.arguments.contains("--library-import") { LibraryImporter.runCLI() }
        if CommandLine.arguments.contains("--library-ads") { LibraryADS.runCLI() }
        if CommandLine.arguments.contains("--library-merge") { LibraryMerge.runCLI() }
        if CommandLine.arguments.contains("--library-bib-check") { LibraryBibCheck.runCLI() }
        if CommandLine.arguments.contains("--library-bib") { LibraryBibCheck.exportCLI() }
        if CommandLine.arguments.contains("--library-add") { LibraryAdd.runCLI() }
        if CommandLine.arguments.contains("--library-drop-check") { LibraryAdd.dropCheckCLI() }
        if CommandLine.arguments.contains("--reader-image-check") { PageImageRegions.checkCLI() }
        if CommandLine.arguments.contains("--library-figures") { LibraryFigures.runCLI() }
        if CommandLine.arguments.contains("--reader-cite-check") { CiteCheck.runCLI() }
        if CommandLine.arguments.contains("--overlay-snapshot") { MainActor.assumeIsolated { FigureOverlaySelfTest.snapshotCLI() } }
        if CommandLine.arguments.contains("--open-library") { MainActor.assumeIsolated { AppWindows.pendingRoute = .library } }
        NoteproApp.main()
    }
}

struct NoteproApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var vault = VaultModel()
    @StateObject private var index = IndexService()
    @StateObject private var semIndex = SemanticIndex()
    @StateObject private var projects = ProjectsModel()
    @FocusedValue(\.editorModel) private var focusedEditor
    @FocusedValue(\.tabsModel) private var focusedTabs
    @Environment(\.openWindow) private var openWindow

    /// Open a file the menus just created in the window you're using, via its
    /// tabs (so it lands in the focused pane and is never open twice).
    private func openNote(_ url: URL) {
        if let t = focusedTabs { t.open(url) } else { focusedEditor?.open(url) }
    }

    private var readerWindow: some Scene {
        Window(LZ("論文 Papers"), id: "reader") {
            ReaderWindowView()
                .environmentObject(vault)
        }
    }

    var body: some Scene {
        // A value per window: on current macOS a value-less WindowGroup's
        // openWindow(id:) only re-focuses the existing window; a fresh seed
        // (unique id) makes openWindow spawn a real new one, and may carry a
        // file to show in it. The launch window binds a nil value.
        WindowGroup(id: "main", for: MainWindowSeed.self) { $seed in
            RootView(seed: seed)
                .environmentObject(vault)
                .environmentObject(index)
                .environmentObject(semIndex)
                .environmentObject(projects)
                .frame(minWidth: 760, minHeight: 480)
                .onAppear { vault.restoreLastVault() }   // re-open your Obsidian vault
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(LZ("新文件 New Note")) {
                    if let u = vault.newNote(in: vault.rootURL) { openNote(u) }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(vault.rootURL == nil)

                Button(LZ("打開論文… Open Paper")) {
                    AppWindows.openWindow = AppWindows.openWindow ?? openWindow
                    AppWindows.showLibrary()
                }
                .keyboardShortcut("p", modifiers: [.command, .option])

                Button(LZ("新資料夾 New Folder")) { vault.createFolder(in: vault.rootURL) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(vault.rootURL == nil)

                Button(LZ("今天的筆記 Daily Note")) {
                    if let u = vault.todayNote() { openNote(u) }
                }
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(vault.rootURL == nil || focusedEditor == nil)

                Button(LZ("會議筆記 Meeting Note")) {
                    if let u = vault.newMeetingNote() { openNote(u) }
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                .disabled(vault.rootURL == nil || focusedEditor == nil)

                Button(LZ("文獻筆記 Literature Note")) {
                    if let u = vault.newLiteratureNote() { openNote(u) }
                }
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(vault.rootURL == nil || focusedEditor == nil)

                Button(LZ("新專案 New Project")) {
                    NotificationCenter.default.post(name: .noteproNewProject, object: nil)
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(vault.rootURL == nil)

                Menu(LZ("從範本新增 New from Template")) {
                    ForEach(EditorPane.templates, id: \.id) { t in
                        Button(t.label) { focusedEditor?.newFromTemplate(t.id, vault: vault) }
                    }
                }
                .disabled(focusedEditor == nil)

                Divider()

                Button(LZ("開啟資料夾… Open Vault")) { vault.openVault() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])

                Menu(LZ("開啟 Obsidian Vault")) {
                    let vaults = VaultModel.obsidianVaults()
                    if vaults.isEmpty {
                        Button(LZ("未偵測到 Obsidian vault")) {}.disabled(true)
                    } else {
                        ForEach(vaults, id: \.self) { v in
                            Button(v.lastPathComponent) { vault.setVault(v) }
                        }
                    }
                }
            }
            CommandGroup(after: .saveItem) {
                Button(LZ("儲存 Save")) { focusedEditor?.save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(focusedEditor == nil)
                Divider()
                Button(LZ("轉 / 切換 LaTeX ⇄ Markdown")) { if let e = focusedEditor { e.toggleMdLatex(vault: vault) } }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    .disabled(focusedEditor == nil)
                Button(LZ("匯出 PDF… Export PDF")) { focusedEditor?.exportPDF() }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(focusedEditor == nil)
                Button(LZ("匯出 LaTeX… Export .tex")) { focusedEditor?.exportLaTeX() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(focusedEditor == nil)
                Divider()
                Button(LZ("版本歷史 History")) {
                    NotificationCenter.default.post(name: .noteproOpenHistory, object: nil)
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(focusedEditor == nil)
                Button(LZ("還原最近的乾淨 Markdown 版本")) { focusedEditor?.restoreLatestCleanMarkdown() }
                    .disabled(focusedEditor == nil)
            }
            CommandGroup(after: .pasteboard) {
                Button(LZ("貼上為圖片 Paste as Image")) { focusedEditor?.pasteClipboardImage() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(focusedEditor == nil)
            }
            CommandGroup(after: .textEditing) {
                Button(LZ("AI 協助… AI Assist")) { focusedEditor?.triggerAI() }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(focusedEditor == nil)
                Button(LZ("AI 修復 LaTeX")) { focusedEditor?.aiFixLatex() }
                    .keyboardShortcut("k", modifiers: [.command, .option])
                    .disabled(focusedEditor == nil)
            }
            CommandMenu(Text(LZ("插入 Insert"))) {
                Button(LZ("插入引用")) { focusedEditor?.triggerCite() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(focusedEditor == nil)
                Button(LZ("在論文庫打開此引用")) { focusedEditor?.openCiteAtCursor() }
                    .keyboardShortcut("k", modifiers: [.command, .option, .shift])
                    .disabled(focusedEditor == nil)
                Button(LZ("開此引用的 PDF")) { focusedEditor?.openCitePDFAtCursor() }
                    .keyboardShortcut("k", modifiers: [.command, .control])
                    .disabled(focusedEditor == nil)
                Divider()
                Menu(LZ("圖表 Chart")) {
                    Button(LZ("互動圖表編輯器")) { focusedEditor?.chartStudio() }
                    Button(LZ("圖解編輯器（幾何示意圖）")) { focusedEditor?.diagramStudio() }
                    Button(LZ("3D 圖編輯器")) { focusedEditor?.diagram3dStudio() }
                    Button(LZ("轉成 TikZ（插在下方）")) { focusedEditor?.chartToTikz() }
                }
                .disabled(focusedEditor == nil)
                Menu(LZ("表格 Table")) {
                    Button(LZ("格式化表格")) { focusedEditor?.tableOp("format") }
                    Divider()
                    Button(LZ("下方插入列")) { focusedEditor?.tableOp("insertRowBelow") }
                    Button(LZ("右方插入欄")) { focusedEditor?.tableOp("insertColRight") }
                    Divider()
                    Button(LZ("刪除目前列")) { focusedEditor?.tableOp("deleteRow") }
                    Button(LZ("刪除目前欄")) { focusedEditor?.tableOp("deleteCol") }
                    Divider()
                    Button(LZ("切換欄對齊")) { focusedEditor?.tableOp("cycleAlign") }
                }
                .disabled(focusedEditor == nil)
            }
            CommandGroup(replacing: .help) {
                Button(LZ("快捷鍵 Shortcuts")) {
                    NotificationCenter.default.post(name: .noteproOpenShortcuts, object: nil)
                }
                .keyboardShortcut("/", modifiers: .command)
                Button(LZ("資源用量…")) { ResourcesPanel.show() }
            }
            CommandGroup(after: .textEditing) {
                Button(LZ("在文件內尋找 Find")) { focusedEditor?.find() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(focusedEditor == nil)
                Button(LZ("語意搜尋 / 問你的筆記…")) { focusedEditor?.triggerSemantic() }
                    .keyboardShortcut("f", modifiers: [.command, .option])
                    .disabled(focusedEditor == nil)
            }
            // In the SYSTEM View menu (not the custom one below, which shares
            // its English title), so it's reachable unambiguously.
            CommandGroup(after: .sidebar) {
                Button(LZ("AI 對話面板")) {
                    NotificationCenter.default.post(name: .noteproOpenClaudeCode, object: nil)
                }
                // ⌥⌘I, not ⌥⌘L: that one is the LaTeX ⇄ Markdown switch, and
                // two menu items on one key meant only one of them ever fired.
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
            CommandMenu(Text(LZ("檢視 View"))) {
                Button(LZ("編輯模式")) { focusedEditor?.viewMode = .edit }
                    .keyboardShortcut("1", modifiers: .command).disabled(focusedEditor == nil)
                Button(LZ("並排模式")) { focusedEditor?.viewMode = .split }
                    .keyboardShortcut("2", modifiers: .command).disabled(focusedEditor == nil)
                Button(LZ("預覽模式")) { focusedEditor?.viewMode = .preview }
                    .keyboardShortcut("3", modifiers: .command).disabled(focusedEditor == nil)
                Divider()
                Button(LZ("分割視窗 Split")) { focusedTabs?.splitOn.toggle() }
                    .keyboardShortcut("\\", modifiers: .command).disabled(focusedTabs == nil)
                Button(LZ("移到另一側 Move to Other Side")) {
                    if let t = focusedTabs { t.moveToOtherSide(from: t.focused) }
                }
                .keyboardShortcut("\\", modifiers: [.command, .option])
                .disabled(focusedEditor?.currentURL == nil)
                Button(LZ("新分頁 New Tab")) { focusedTabs?.newTab() }
                    .keyboardShortcut("t", modifiers: .command).disabled(focusedTabs == nil)
                Button(LZ("下一個分頁 Next Tab")) { focusedTabs?.nextTab() }
                    .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(focusedTabs == nil)
                Button(LZ("上一個分頁 Prev Tab")) { focusedTabs?.prevTab() }
                    .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(focusedTabs == nil)
                // ⌃1 .. ⌃9 — jump to the N-th tab. Command-1/2/3 are already
                // claimed by edit/split/preview view modes, so we use Control.
                // ForEach inside CommandMenu doesn't register keyboard shortcuts
                // on macOS — each Button has to be declared explicitly.
                Button(LZ("分頁 1")) { focusedTabs?.activate(at: 1) }
                    .keyboardShortcut("1", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 2")) { focusedTabs?.activate(at: 2) }
                    .keyboardShortcut("2", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 3")) { focusedTabs?.activate(at: 3) }
                    .keyboardShortcut("3", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 4")) { focusedTabs?.activate(at: 4) }
                    .keyboardShortcut("4", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 5")) { focusedTabs?.activate(at: 5) }
                    .keyboardShortcut("5", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 6")) { focusedTabs?.activate(at: 6) }
                    .keyboardShortcut("6", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 7")) { focusedTabs?.activate(at: 7) }
                    .keyboardShortcut("7", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 8")) { focusedTabs?.activate(at: 8) }
                    .keyboardShortcut("8", modifiers: .control).disabled(focusedTabs == nil)
                Button(LZ("分頁 9")) { focusedTabs?.activate(at: 9) }
                    .keyboardShortcut("9", modifiers: .control).disabled(focusedTabs == nil)
                Divider()
                Button(LZ("資料庫檢視 Database")) {
                    NotificationCenter.default.post(
                        name: .noteproOpenDatabase, object: nil,
                        userInfo: vault.rootURL.map { ["folder": $0, "title": $0.lastPathComponent] }
                            ?? ["title": "資料庫"])
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(vault.rootURL == nil)
                Button(LZ("圖庫 Figures")) {
                    FigureGallery.shared.paperFilter = nil
                    openWindow(id: "figures")
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                Button(LZ("疊圖 Overlay")) { openWindow(id: "overlay") }
                Button(LZ("關係圖譜 Graph")) {
                    NotificationCenter.default.post(name: .noteproOpenGraph, object: nil)
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(vault.rootURL == nil)
            }
        }

        // The paper reader: one window with its own tab bar (PAPER-LIBRARY.md §6).
        // A principal window, so it can go full screen: SwiftUI makes a
        // `Window` scene an auxiliary window otherwise.
        readerWindow.windowManagerRole(.principal)

        // The figure gallery (PAPER-LIBRARY.md §7.4): one window, ⇧⌘F.
        Window(LZ("圖庫 Figures"), id: "figures") {
            FigureGalleryView()
                .environmentObject(vault)
        }
        .windowManagerRole(.principal)

        // Figures stacked, backgrounds removed, lined up (PAPER-LIBRARY.md §7.5).
        Window(LZ("疊圖 Overlay"), id: "overlay") {
            FigureOverlayView()
        }
        .windowManagerRole(.principal)

        // Live compiled-preview pop-out (read + highlight a PDF → literature note).
        WindowGroup("論文 Paper", id: "pdf", for: URL.self) { $url in
            if let url {
                PDFReaderView(url: url)
                    .environmentObject(vault)
                    .frame(minWidth: 560, minHeight: 520)
            }
        }

        // Standalone single-note windows (right-click ▸ 在新視窗開啟).
        // Kept only so windows restored from an older version still open; they
        // now come up as full windows, inside the one-file-one-editor rule
        // (the old lightweight editor sat outside it).
        WindowGroup("筆記 Note", id: "note", for: URL.self) { $url in
            RootView(seed: MainWindowSeed(url: url))
                .environmentObject(vault)
                .environmentObject(index)
                .environmentObject(semIndex)
                .environmentObject(projects)
                .frame(minWidth: 760, minHeight: 480)
        }

        // Detached live HTML-preview windows (pop-out from split/preview).
        WindowGroup("預覽 Preview", id: "preview", for: URL.self) { $url in
            if let url {
                PreviewWindowView(url: url)
                    .environmentObject(vault)
                    .frame(minWidth: 420, minHeight: 320)
            }
        }

        Settings {
            SettingsView()
        }
    }
}
