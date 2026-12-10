import AppKit

/// A paper figure dragged out of the reader (card, pinned window, gallery):
/// Keynote and Finder get its one-page PDF file; the notes editor also reads
/// which paper and figure it is, so the note gets the image with its source
/// under it, as a reader capture does ("*Figure 3 from [@key], p. 5*").
enum FigureDrag {
    static let type = NSPasteboard.PasteboardType("com.notepro.figure")

    struct Info: Codable, Equatable {
        var citekey: String
        var label: String
        var page: Int          // 0-based
    }

    static func provider(file: URL, _ info: Info) -> NSItemProvider {
        let p = NSItemProvider(contentsOf: file) ?? NSItemProvider()
        if let json = try? JSONEncoder().encode(info) {
            p.registerDataRepresentation(forTypeIdentifier: type.rawValue, visibility: .ownProcess) { done in
                done(json, nil); return nil
            }
        }
        return p
    }

    static func info(_ pb: NSPasteboard) -> Info? {
        pb.data(forType: type).flatMap { try? JSONDecoder().decode(Info.self, from: $0) }
    }

    /// For a note: the figure as a PNG (sharp at 3×), a file name and the
    /// source line.
    static func forNote(_ pb: NSPasteboard) -> (png: Data, name: String, caption: String)? {
        guard let info = info(pb),
              let url = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first,
              let pdf = try? Data(contentsOf: url),
              let png = ImageDropWebView.rasterizePNG(pdf, scale: 3) else { return nil }
        return (png, fileName(info), caption(info))
    }

    static func fileName(_ i: Info) -> String {
        let label = i.label.replacingOccurrences(of: " ", with: "")
        return i.citekey.isEmpty ? "\(label).png" : "\(i.citekey)-\(label).png"
    }

    static func caption(_ i: Info) -> String {
        let src = i.citekey.isEmpty ? "" : " from [@\(i.citekey)]"
        return "*\(i.label)\(src), p. \(i.page + 1)*"
    }
}
