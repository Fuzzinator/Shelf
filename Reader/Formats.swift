import Foundation
import UIKit
import UniformTypeIdentifiers

// Opens the kinds of document Talehold can read. Everything except PDF becomes pages like an EPUB's,
// so the reader and the read-along treat them all the same way.
enum BookOpener {
    static let textFormats = ["txt", "text", "md", "markdown", "html", "htm", "xhtml", "rtf", "docx", "fb2"]
    static let formats = ["epub", "pdf", "taleholdtranscript"] + textFormats
    static func canOpen(_ ext: String) -> Bool { formats.contains(ext.lowercased()) }
    static var contentTypes: [UTType] {
        formats.filter { $0 != "taleholdtranscript" }.compactMap { UTType(filenameExtension: $0) } + [.pdf, .plainText, .rtf, .html]
    }
    // Which of a server's offered formats to take, best first.
    static let preference = ["epub", "pdf", "fb2", "docx", "rtf", "html", "txt"]
    static func format(forMIME type: String, path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        if canOpen(ext) { return ext }
        switch type.lowercased().components(separatedBy: ";").first ?? "" {
        case "application/epub+zip": return "epub"
        case "application/pdf": return "pdf"
        case "text/plain": return "txt"
        case "application/rtf", "text/rtf": return "rtf"
        case "text/html", "application/xhtml+xml": return "html"
        case "application/x-fictionbook+xml", "application/x-fictionbook": return "fb2"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return "docx"
        default: return nil
        }
    }

    // A PDF becomes pages of its text. Its original pages are shown by the PDF view.
    static func open(_ url: URL) -> Epub? {
        let ext = url.pathExtension.lowercased()
        let name = url.deletingPathExtension().lastPathComponent
        switch ext {
        case "epub": return Epub(url: url)
        case "pdf": return build(title: name, author: "", chapters: PDFText.chapters(url))
        case "txt", "text", "md", "markdown":
            guard let text = text(url) else { return nil }
            return fromText(text, title: name, join: true, markdown: ext.hasPrefix("m"))
        case "rtf":
            guard let data = try? Data(contentsOf: url),
                  let text = (try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil))?.string
            else { return nil }
            return fromText(text, title: name, join: false, markdown: false)
        case "html", "htm", "xhtml":
            guard let data = try? Data(contentsOf: url) else { return nil }
            let files = VirtualFiles()
            files.files["page-0.html"] = data
            let html = String(decoding: data, as: UTF8.self)
            let title = html.range(of: "<title>([^<]*)</title>", options: [.regularExpression, .caseInsensitive])
                .map { String(html[$0]).replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines) }
            return Epub(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? name, author: "", files: files, spine: ["page-0.html"], toc: [])
        case "taleholdtranscript": return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TranscriptFile.self, from: $0) }.flatMap { $0.epub() }
        case "docx": return fromDOCX(url, fallback: name)
        case "fb2": return (try? Data(contentsOf: url)).flatMap { fromFB2($0, fallback: name) }
        default: return nil
        }
    }

    // MARK: Building pages

    struct Chapter { var title: String?; var html: String }
    static func build(title: String, author: String, chapters: [Chapter]) -> Epub? {
        let chapters = chapters.filter { !$0.html.isEmpty }
        guard !chapters.isEmpty else { return nil }
        let files = VirtualFiles()
        var spine: [String] = [], toc: [TocEntry] = []
        for (i, chapter) in chapters.enumerated() {
            let path = "page-\(i).html"
            let page = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>\(escape(title))</title></head><body>\(chapter.html)</body></html>"
            files.files[path] = Data(page.utf8)
            spine.append(path)
            if let t = chapter.title, !t.isEmpty { toc.append(TocEntry(title: t, path: path, fragment: nil, level: 0)) }
        }
        return Epub(title: title, author: author, files: files, spine: spine, toc: toc)
    }
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func text(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    // Plain text. Books in plain text wrap their lines, so lines are joined back into paragraphs.
    private static func fromText(_ text: String, title: String, join: Bool, markdown: Bool) -> Epub? {
        var paragraphs: [String] = []
        var current: [String] = []
        func flush() { if !current.isEmpty { paragraphs.append(current.joined(separator: " ")); current = [] } }
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { flush() }
            else if join && !(markdown && line.hasPrefix("#")) { current.append(line) }
            else { flush(); paragraphs.append(line) }
        }
        flush()
        var chapters: [Chapter] = []
        var open = Chapter(title: nil, html: "")
        var size = 0
        for p in paragraphs {
            let level = markdown ? p.prefix(while: { $0 == "#" }).count : 0
            let heading = level > 0 ? String(p.dropFirst(level)).trimmingCharacters(in: .whitespaces) : (looksLikeHeading(p) ? p : nil)
            if let heading, level <= 2 {
                if !open.html.isEmpty { chapters.append(open) }
                open = Chapter(title: heading, html: "<h2>\(escape(heading))</h2>"); size = 0
            } else {
                open.html += "<p>\(escape(p))</p>"; size += p.count
                // Without chapter headings, keep pages a manageable size.
                if size > 16_000 { chapters.append(open); open = Chapter(title: nil, html: ""); size = 0 }
            }
        }
        if !open.html.isEmpty { chapters.append(open) }
        return build(title: title, author: "", chapters: chapters)
    }
    private static func looksLikeHeading(_ line: String) -> Bool {
        guard line.count <= 60 else { return false }
        if line.range(of: "^(chapter|part|book|prologue|epilogue|act|section)\\b", options: [.regularExpression, .caseInsensitive]) != nil { return true }
        return line.range(of: "^[IVXLC]+\\.?$", options: .regularExpression) != nil
    }

    // Word documents: the text, with headings kept.
    private static func fromDOCX(_ url: URL, fallback: String) -> Epub? {
        guard let zip = EpubArchive(url: url), let body = zip.read("word/document.xml").flatMap(XParser.parse) else { return nil }
        func plain(_ n: XNode) -> String {
            switch n.name {
            case "t": return n.text
            case "tab", "br": return " "
            default: return n.children.map(plain).joined()
            }
        }
        var chapters: [Chapter] = []
        var open = Chapter(title: nil, html: "")
        for p in body.all("p") {
            let text = plain(p).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            let style = p.find("pStyle")?.attrs["w:val"] ?? p.find("pStyle")?.attrs["val"] ?? ""
            if style.hasPrefix("Heading") || style == "Title", Int(style.dropFirst(7)) ?? 1 <= 2 {
                if !open.html.isEmpty { chapters.append(open) }
                open = Chapter(title: text, html: "<h2>\(escape(text))</h2>")
            } else { open.html += "<p>\(escape(text))</p>" }
        }
        if !open.html.isEmpty { chapters.append(open) }
        let core = zip.read("docProps/core.xml").flatMap(XParser.parse)
        let title = core?.find("title")?.allText.trimmingCharacters(in: .whitespacesAndNewlines)
        return build(title: (title?.isEmpty == false ? title : nil) ?? fallback, author: core?.find("creator")?.allText ?? "", chapters: chapters)
    }

    // FictionBook, which e-book stores and Calibre often use.
    private static func fromFB2(_ data: Data, fallback: String) -> Epub? {
        guard let root = XParser.parse(data), let book = root.name == "FictionBook" ? root : root.find("FictionBook") else { return nil }
        func clean(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        func html(_ n: XNode, depth: Int) -> String {
            switch n.name {
            case "title": return "<h\(min(depth + 1, 4))>\(escape(clean(n.children.isEmpty ? n.allText : n.children.map(\.allText).joined(separator: " "))))</h\(min(depth + 1, 4))>"
            case "subtitle": return "<h4>\(escape(clean(n.allText)))</h4>"
            case "p", "v", "text-author": let t = clean(n.allText); return t.isEmpty ? "" : "<p>\(escape(t))</p>"
            case "section": return n.children.map { html($0, depth: depth + 1) }.joined()
            case "poem", "stanza", "epigraph", "cite": return n.children.map { html($0, depth: depth) }.joined()
            default: return ""
            }
        }
        guard let main = book.kids("body").first else { return nil }
        var chapters: [Chapter] = []
        let sections = main.kids("section")
        if sections.isEmpty { chapters = [Chapter(title: nil, html: main.children.map { html($0, depth: 1) }.joined())] }
        for s in sections {
            let title = s.kids("title").first.map { clean($0.allText) }
            chapters.append(Chapter(title: title, html: html(s, depth: 1)))
        }
        let info = book.find("title-info")
        let name = info?.find("book-title")?.allText.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = [info?.find("author")?.find("first-name")?.allText, info?.find("author")?.find("last-name")?.allText]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
        return build(title: (name?.isEmpty == false ? name : nil) ?? fallback, author: author, chapters: chapters)
    }
}
