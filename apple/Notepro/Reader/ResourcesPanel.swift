import AppKit

/// Help ▸ Resources…: what Nebula is holding right now (PAPER-LIBRARY.md §10)
/// — paper tabs open vs suspended, AI CLI processes, memory. Reads the same
/// counters as `--perf-selftest`.
@MainActor
enum ResourcesPanel {
    static func show() {
        let session = ReaderSession.shared
        let lines = [
            String(format: LZ("論文分頁：%d 個，%d 個開著（最多 %d 個），其餘已暫停"),
                   session.tabs.count, session.liveCount, ReaderSession.liveDocuments),
            String(format: LZ("AI 程序：%d 個執行中（閒置 %d 分鐘後關閉，下次發訊息時接續）"),
                   AgentSession.liveProcesses, Int(AgentSession.idleTimeout / 60)),
            String(format: LZ("記憶體：%.0f MB"),
                   PerfSelfTest.footprintMB()),
        ]
        let alert = NSAlert()
        alert.messageText = LZ("資源用量")
        alert.informativeText = lines.joined(separator: "\n")
        alert.runModal()
    }
}
