import Foundation
import AppKit
import PDFKit
import CoreText

/// `Nebula --perf-selftest`: the performance budget (PAPER-LIBRARY.md §10)
/// as a test.
///
/// - Reader: opens 30 papers in tabs and shows each in a PDF view, twice
///   round. At most `ReaderSession.liveDocuments` documents stay open; the
///   suspended tabs' documents are really freed (weak references go nil);
///   memory with 30 tabs stays under a ceiling above memory with 5 (not
///   checked on virtual machines) and levels off over further rounds; and
///   the process uses no CPU afterwards.
/// - Claude: a conversation starts no process until a message is sent, shuts
///   its process down after `AgentSession.idleTimeout` without a reply, and
///   resumes the same conversation on the next message. Uses a stand-in CLI.
///
/// Uses PDFs it draws itself in a temporary folder; touches no user data or
/// settings. `--library <copy> [--tabs N]` measures real papers instead (never
/// the library in use: point it at a copy).
@MainActor
enum PerfSelfTest {

    /// Budget. Memory is phys_footprint, as Activity Monitor shows it.
    static let maxGrowthMB = 80.0     // 30 tabs vs 5 tabs, synthetic papers (a ceiling only)
    static let levelRounds = 6        // further rounds over the same tabs
    static let maxLateGrowthMB = 60.0 // what the last 3 of them may add
    static let maxIdleCPU = 0.05      // fraction of one core, after the tabs settle

    static func run() -> Never {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print("  \(ok ? "PASS" : "FAIL")  \(what)")
            if !ok { failures += 1 }
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("nebula-perf-selftest-\(UUID().uuidString)")

        // MARK: reader tabs
        let real = value("--library").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardizedFileURL }
        let tabCount = value("--tabs").flatMap(Int.init) ?? 30
        let store: PaperLibraryStore
        var urls: [URL] = []
        do {
            if let real {
                let inUse = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Nebula Library").standardizedFileURL
                guard real.resolvingSymlinksInPath() != inUse.resolvingSymlinksInPath() else {
                    print("--library must be a copy, not the library in use"); exit(2)
                }
                store = PaperLibraryStore(root: real)
                let papers = store.allPapers().filter { $0.meta.pdf != nil }.prefix(tabCount)
                urls = papers.map { store.folder($0.folder).appendingPathComponent("paper.pdf") }
                print("Reader: \(urls.count) papers from \(real.path)")
            } else {
                store = PaperLibraryStore(root: tmp.appendingPathComponent("library"))
                let pdf = tmp.appendingPathComponent("perf.pdf")
                try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
                try makePDF(pdf)
                for i in 0..<tabCount {
                    let folder = String(format: "perfPaper%02d", i)
                    let dir = store.folder(folder)
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    try fm.copyItem(at: pdf, to: dir.appendingPathComponent("paper.pdf"))
                    try store.write(PaperMeta(citekey: folder, ids: PlanIDs(), title: "Paper \(i)", year: "2020",
                                              bibliographic: Bibliographic(itemType: "journalArticle", fields: [:], creators: []),
                                              pdf: "paper.pdf", added: ""),
                                    to: dir.appendingPathComponent("meta.json"))
                    urls.append(dir.appendingPathComponent("paper.pdf"))
                }
                print("Reader: \(tabCount) synthetic papers")
            }
        } catch {
            print("setup failed: \(error)"); exit(1)
        }

        let session = ReaderSession(store: store, persists: false)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 1100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.setFrameOrigin(CGPoint(x: -5000, y: -5000))   // off screen
        let pv = PDFView(frame: window.contentLayoutRect)
        pv.autoScales = true
        window.contentView = pv
        window.orderBack(nil)

        final class Weak { weak var doc: PDFDocument?; init(_ d: PDFDocument?) { doc = d } }
        var seen: [UUID: Weak] = [:]
        var footprintAt5 = 0.0

        func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
        /// What the reader does on a tab switch: attach the document and draw
        /// the page on screen (rendered here, as an off-screen view draws nothing).
        func show(_ id: UUID) {
            autoreleasepool {
                session.select(id)
                guard let doc = session.document(for: id) else { return }
                if seen[id] == nil { seen[id] = Weak(doc) }
                pv.document = doc
                if let page = doc.page(at: 0) {
                    pv.go(to: page)
                    _ = page.thumbnail(of: CGSize(width: 900, height: 1100), for: .cropBox)
                }
                pv.layoutDocumentView()
                window.displayIfNeeded()
            }
            pump(0.02)
        }

        let base = footprintMB()
        for (n, url) in urls.enumerated() {
            autoreleasepool { session.open(url) }
            if let id = session.activeID { show(id) }
            if n == 4 { pump(0.3); footprintAt5 = footprintMB() }
        }
        for t in session.tabs { show(t.id) }       // round again: every tab reopens
        let last = session.activeID
        pv.document = session.activeID.flatMap { session.document(for: $0) }
        pump(0.5)
        // What the allocator keeps after frees is returned under memory
        // pressure; measure what is really in use.
        malloc_zone_pressure_relief(nil, 0)
        let footprint30 = footprintMB()
        let parts = memoryParts()
        check(session.tabs.count == urls.count, "\(urls.count) tabs open")
        check(session.liveCount <= ReaderSession.liveDocuments,
              "at most \(ReaderSession.liveDocuments) documents open (got \(session.liveCount))")
        let suspended = session.tabs.filter { !session.isLive($0.id) && $0.id != last }
        let leaked = suspended.filter { seen[$0.id]?.doc != nil }
        check(!suspended.isEmpty && leaked.isEmpty,
              "suspended tabs' documents are freed (\(leaked.count) of \(suspended.count) still in memory)")
        let growth = footprint30 - footprintAt5
        print(String(format: "  memory: start %.0f MB, 5 tabs %.0f MB, %d tabs %.0f MB",
                     base, footprintAt5, urls.count, footprint30))
        print(String(format: "  of which: malloc %.0f MB, other anonymous ≈%.0f MB, graphics %.0f MB",
                     parts.malloc, parts.internal - parts.malloc, parts.graphics))
        // Most of what drawing costs is PDFKit's and CoreGraphics' shared
        // render cache, not the documents, so this is only a ceiling against
        // something gross; the freed-documents check above is the real guard
        // (with every document kept open, growth here was +26 MB, not +10).
        // With real papers that cache grows by ~4 MB a paper and levels off
        // near 0.9 GB (measured 2026-12-10 at 60, 200 and 300 papers; §10).
        // A virtual machine without a GPU (GitHub's runners) keeps those caches
        // in ordinary memory and holds on to more of them (+194 MB there, about
        // -20 to +10 MB on a Mac), so the ceiling is only checked on real hardware.
        if real == nil {
            if isVirtualMachine {
                print(String(format: "  virtual machine: ceiling not checked (30 tabs %+.0f MB over 5)", growth))
            } else {
                check(growth < maxGrowthMB, String(format: "%d tabs cost at most %.0f MB more than 5 (got %+.0f MB)", urls.count, maxGrowthMB, growth))
            }
            // Checked everywhere: go round the same tabs again and again, each
            // time reopening every document (90 in the last three rounds). It
            // catches anything kept at about 0.7 MB or more per opening. A
            // leaked document alone is smaller (about 20 MB a round when tried)
            // and does not trip it: the freed-documents check above finds that.
            var rounds = [footprintMB()]
            for _ in 0..<levelRounds {
                for t in session.tabs { show(t.id) }
                rounds.append(footprintMB())
            }
            let late = rounds[levelRounds] - rounds[levelRounds - 3]
            print("  memory after each further round: " + rounds.map { String(format: "%.0f", $0) }.joined(separator: ", ") + " MB")
            check(late < maxLateGrowthMB, String(format: "memory levels off (last 3 rounds added %+.0f MB, at most %.0f)", late, maxLateGrowthMB))
        }

        // Opening many papers leaves PDFKit some work to finish; then the
        // process must go quiet and stay quiet (no polling, §10).
        var windows: [Double] = []
        for _ in 0..<8 {
            windows.append(idleCPU(seconds: 2))
            if windows.count >= 2, windows.suffix(2).allSatisfy({ $0 < maxIdleCPU }) { break }
        }
        print("  idle CPU, 2 s windows: " + windows.map { String(format: "%.1f%%", $0 * 100) }.joined(separator: ", "))
        check(windows.count >= 2 && windows.suffix(2).allSatisfy { $0 < maxIdleCPU },
              String(format: "goes idle (two 2 s windows under %.0f%% of a core)", maxIdleCPU * 100))

        // MARK: Claude processes
        print("Claude: started on the first message, shut down when idle")
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            let argLog = tmp.appendingPathComponent("args.log")
            let cli = tmp.appendingPathComponent("fake-claude")
            // Like `claude -p --input-format stream-json`: answers every
            // message with a session id and a result, and logs the id it was
            // asked to resume. "perf-gone" is a conversation the CLI no longer
            // has: it fails the way the real one does (exit 1, stderr).
            try """
            #!/bin/sh
            r=""; prev=""
            for a in "$@"; do [ "$prev" = "--resume" ] && r="$a"; prev="$a"; done
            echo "resume=$r" >> '\(argLog.path)'
            if [ "$r" = "perf-gone" ]; then echo "No conversation found with session ID: $r" >&2; exit 1; fi
            sid="${r:-perf-session-1}"
            while IFS= read -r line; do
              echo "{\\"type\\":\\"system\\",\\"subtype\\":\\"init\\",\\"session_id\\":\\"$sid\\"}"
              echo "{\\"type\\":\\"result\\",\\"subtype\\":\\"success\\",\\"session_id\\":\\"$sid\\"}"
            done
            """.write(to: cli, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
            AgentSession.executableOverride = cli.path
            AgentSession.idleTimeout = 1
            defer { AgentSession.executableOverride = nil; AgentSession.idleTimeout = 600 }
            func resumes() -> [String] {
                ((try? String(contentsOf: argLog, encoding: .utf8)) ?? "").split(separator: "\n").map { String($0.dropFirst("resume=".count)) }
            }
            func wait(_ s: Double, until: () -> Bool) {
                let end = Date().addingTimeInterval(s)
                while !until(), Date() < end { pump(0.05) }
            }
            func make(_ resume: String?) -> (AgentSession, () -> Int, () -> Int) {
                let s = AgentSession(account: AIAccount(provider: .claude, label: "perf"), cwd: tmp,
                                     mode: .readOnly, model: nil, resumeID: resume)
                var results = 0, exits = 0
                s.onLine = { if $0.contains("\"type\":\"result\"") { results += 1 } }
                s.onExit = { _, _ in exits += 1 }
                return (s, { results }, { exits })
            }

            let before = AgentSession.liveProcesses
            let (s, results, exits) = make(nil)
            check(s.start() == nil && AgentSession.liveProcesses == before, "opening a conversation starts no process")
            s.send("one")
            check(AgentSession.liveProcesses == before + 1, "the first message starts one")
            wait(5) { results() == 1 }
            check(results() == 1 && s.isRunning, "it answers and stays up for the next message")
            wait(6) { !s.isRunning }
            pump(0.2)
            check(!s.isRunning && AgentSession.liveProcesses == before, "shut down after \(Int(AgentSession.idleTimeout)) s idle")
            check(exits() == 0, "an idle shutdown is not reported to the chat as an exit")
            s.send("two")
            wait(5) { results() == 2 }
            check(resumes() == ["", "perf-session-1"], "the next message resumes the same conversation (\(resumes()))")
            check(results() == 2, "and is answered")
            s.stop()
            wait(5) { !s.isRunning }

            print("Claude: restored and lost conversations")
            let (r, rResults, _) = make("perf-old")
            r.send("three")
            wait(5) { rResults() == 1 }
            check(resumes().last == "perf-old" && rResults() == 1, "a restored conversation resumes on its first message")
            r.stop()
            wait(5) { !r.isRunning }
            let (g, gResults, gExits) = make("perf-gone")
            g.send("four")
            wait(5) { gExits() == 1 }
            check(gExits() == 1 && resumes().last == "perf-gone", "a conversation the CLI no longer has fails once")
            g.send("five")
            wait(5) { gResults() == 1 }
            check(resumes().last == "" && gResults() == 1, "the next message starts a new conversation instead of failing again")
            g.stop()
            wait(5) { !g.isRunning }
            check(AgentSession.liveProcesses == before, "no processes left running")
        } catch {
            check(false, "stand-in CLI: \(error)")
        }

        print(failures == 0 ? "perf self-test: all passed" : "perf self-test: \(failures) failed")
        try? fm.removeItem(at: tmp)          // exit() skips defer
        exit(failures == 0 ? 0 : 1)
    }

    /// GitHub's macOS runners are virtual machines.
    static var isVirtualMachine: Bool {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &v, &size, nil, 0) == 0 && v == 1
    }

    /// Memory the process is charged for (Activity Monitor's "Memory"), in MB.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Where the memory is: malloc'd (ours and the frameworks'), other
    /// anonymous memory (framework caches: PDF content, decoded images,
    /// fonts), and graphics (IOSurfaces). In MB.
    static func memoryParts() -> (malloc: Double, internal: Double, graphics: Double) {
        var st = malloc_statistics_t()
        malloc_zone_statistics(nil, &st)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let mb = 1_048_576.0
        return (Double(st.size_in_use) / mb, Double(info.internal) / mb, Double(info.ledger_tag_graphics_footprint) / mb)
    }

    /// CPU time used while the run loop idles, as a fraction of one core.
    static func idleCPU(seconds: Double) -> Double {
        func cpuTime() -> Double {
            var u = rusage(); getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        }
        let c0 = cpuTime(), t0 = Date()
        RunLoop.main.run(until: t0.addingTimeInterval(seconds))
        return (cpuTime() - c0) / Date().timeIntervalSince(t0)
    }

    /// Four pages, each with text and a 1000×1000 picture: drawing one costs
    /// a few MB, like a page of a real paper.
    static func makePDF(_ url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw ZoteroImportError.missing("PDF context") }
        let side = 1000
        var px = [UInt8](repeating: 0, count: side * side * 4)
        for y in 0..<side { for x in 0..<side {
            let i = (y * side + x) * 4
            px[i] = UInt8(x % 256); px[i + 1] = UInt8(y % 256); px[i + 2] = UInt8((x + y) % 256); px[i + 3] = 255
        } }
        let space = CGColorSpaceCreateDeviceRGB()
        guard let bctx = CGContext(data: &px, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let img = bctx.makeImage() else { throw ZoteroImportError.missing("image") }
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for p in 0..<4 {
            ctx.beginPDFPage(nil)
            ctx.draw(img, in: CGRect(x: 72, y: 300, width: 468, height: 420))
            for l in 0..<12 {
                let line = CTLineCreateWithAttributedString(NSAttributedString(
                    string: "Page \(p + 1), line \(l + 1): the quick brown fox jumps over the lazy dog.",
                    attributes: [.font: font]))
                ctx.textPosition = CGPoint(x: 72, y: 270 - Double(l) * 16)
                CTLineDraw(line, ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }
}
