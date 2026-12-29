import Foundation
import Compression

// Where a book's files come from: a zip on disk, or pages made from another kind of document.
protocol EbookFiles: AnyObject { func read(_ path: String) -> Data? }
final class VirtualFiles: EbookFiles {
    var files: [String: Data] = [:]
    func read(_ path: String) -> Data? { files[path] }
}

// Reads an EPUB (a zip of web pages) without unpacking it to disk.
final class EpubArchive: EbookFiles {
    private struct Entry { let method: UInt16; let compressed, size, offset: Int; let flags: UInt16; let crc: UInt32 }
    private let data: Data
    private var entries: [String: Entry] = [:]

    init?(url: URL) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 22 else { return nil }
        self.data = data
        // The index sits at the end, after the last "end of central directory" mark.
        var end = -1
        var i = data.count - 22
        while i >= max(0, data.count - 70_000) {
            if u32(i) == 0x06054b50 { end = i; break }
            i -= 1
        }
        guard end >= 0 else { return nil }
        let count = Int(u16(end + 10)), start = Int(u32(end + 16))
        var p = start
        for _ in 0..<count {
            guard p + 46 <= data.count, u32(p) == 0x02014b50 else { break }
            let flags = u16(p + 8), method = u16(p + 10), crc = u32(p + 16), compressed = Int(u32(p + 20)), size = Int(u32(p + 24))
            let nameLength = Int(u16(p + 28)), extra = Int(u16(p + 30)), comment = Int(u16(p + 32)), offset = Int(u32(p + 42))
            guard p + 46 + nameLength <= data.count else { break }
            let name = String(decoding: data[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)
            entries[name] = Entry(method: method, compressed: compressed, size: size, offset: offset, flags: flags, crc: crc)
            p += 46 + nameLength + extra + comment
        }
        if entries.isEmpty { return nil }
    }
    private func u16(_ i: Int) -> UInt16 { UInt16(data[i]) | UInt16(data[i + 1]) << 8 }
    private func u32(_ i: Int) -> UInt32 { UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16 | UInt32(data[i + 3]) << 24 }

    func has(_ path: String) -> Bool { entries[path] != nil }

    // Narrated books carry their audio inside. It can be hundreds of megabytes, and Talehold plays your own copy.
    static func isAudio(_ path: String) -> Bool {
        ["mp3", "m4a", "m4b", "aac", "ogg", "opus", "wav", "flac", "mp4"].contains((path as NSString).pathExtension.lowercased())
    }
    var audioBytes: Int { entries.filter { Self.isAudio($0.key) }.reduce(0) { $0 + $1.value.compressed } }
    // Writes the same zip without some of its files, copying the rest as they are, without unpacking them.
    func writeCopy(to url: URL, dropping drop: (String) -> Bool) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        var central = Data(), offset = 0, count = 0
        for (name, e) in entries.sorted(by: { $0.value.offset < $1.value.offset }) where !drop(name) && !name.hasSuffix("/") {
            guard e.offset + 30 <= data.count, u32(e.offset) == 0x04034b50 else { continue }
            let start = e.offset + 30 + Int(u16(e.offset + 26)) + Int(u16(e.offset + 28))
            guard start + e.compressed <= data.count else { continue }
            let nameBytes = Data(name.utf8)
            let flags = e.flags & ~0x0008   // sizes are written up front, so there's no trailing descriptor
            var header = Data()
            header.le32(0x04034b50); header.le16(20); header.le16(flags); header.le16(e.method); header.le16(0); header.le16(0x21)
            header.le32(e.crc); header.le32(UInt32(e.compressed)); header.le32(UInt32(e.size))
            header.le16(UInt16(nameBytes.count)); header.le16(0); header.append(nameBytes)
            try out.write(contentsOf: header)
            try out.write(contentsOf: data.subdata(in: start..<(start + e.compressed)))
            central.le32(0x02014b50); central.le16(20); central.le16(20); central.le16(flags); central.le16(e.method); central.le16(0); central.le16(0x21)
            central.le32(e.crc); central.le32(UInt32(e.compressed)); central.le32(UInt32(e.size))
            central.le16(UInt16(nameBytes.count)); central.le16(0); central.le16(0); central.le16(0); central.le16(0); central.le32(0)
            central.le32(UInt32(offset)); central.append(nameBytes)
            offset += header.count + e.compressed; count += 1
        }
        var end = Data()
        end.le32(0x06054b50); end.le16(0); end.le16(0); end.le16(UInt16(count)); end.le16(UInt16(count))
        end.le32(UInt32(central.count)); end.le32(UInt32(offset)); end.le16(0)
        try out.write(contentsOf: central)
        try out.write(contentsOf: end)
    }
    func read(_ path: String) -> Data? {
        guard let e = entries[path], e.offset + 30 <= data.count, u32(e.offset) == 0x04034b50 else { return nil }
        let start = e.offset + 30 + Int(u16(e.offset + 26)) + Int(u16(e.offset + 28))
        guard start + e.compressed <= data.count else { return nil }
        let raw = data.subdata(in: start..<(start + e.compressed))
        if e.method == 0 { return raw }
        guard e.method == 8, e.size > 0 else { return nil }
        // A zip's compression is raw "deflate", which is what Apple's zlib option decodes.
        var out = Data(count: e.size)
        let written = out.withUnsafeMutableBytes { dst in
            raw.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, e.size,
                                          src.bindMemory(to: UInt8.self).baseAddress!, e.compressed, nil, COMPRESSION_ZLIB)
            }
        }
        return written == e.size ? out : nil
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func le32(_ v: UInt32) { for shift in [0, 8, 16, 24] { append(UInt8((v >> UInt32(shift)) & 0xFF)) } }
}

// A small tree of an XML file, for reading the EPUB's package and contents lists.
final class XNode {
    let name: String   // without a namespace prefix: "dc:title" is "title"
    var attrs: [String: String]
    var children: [XNode] = []
    var text = ""
    init(name: String, attrs: [String: String]) { self.name = name; self.attrs = attrs }
    func find(_ name: String) -> XNode? {
        for c in children { if c.name == name { return c }; if let f = c.find(name) { return f } }
        return nil
    }
    func all(_ name: String) -> [XNode] { children.flatMap { ($0.name == name ? [$0] : []) + $0.all(name) } }
    func kids(_ name: String) -> [XNode] { children.filter { $0.name == name } }
    var allText: String { text + children.map(\.allText).joined() }
}
final class XParser: NSObject, XMLParserDelegate {
    private var stack: [XNode] = []
    private var root: XNode?
    static func parse(_ data: Data) -> XNode? {
        let parser = XMLParser(data: data), delegate = XParser()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()   // a page with a stray entity still gives what was read
        return delegate.root
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        let node = XNode(name: String(name.split(separator: ":").last ?? ""), attrs: attributes)
        stack.last?.children.append(node)
        if root == nil { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
}

struct TocEntry: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let path: String        // the page's place in the zip
    let fragment: String?
    let level: Int
}

final class Epub {
    let archive: any EbookFiles
    let title, author: String
    let language: String?
    let spine: [String]       // each reading page, as a path in the zip
    private(set) var toc: [TocEntry] = []
    private(set) var smilPaths: [String] = []   // the timing files of a narrated book, in reading order
    private(set) var syntheticClips: [OverlayClip]?   // timings for a book made from a transcript
    var hasOverlay: Bool { !smilPaths.isEmpty || syntheticClips != nil }
    private let indexOfPath: [String: Int]

    init?(url: URL) {
        guard let archive = EpubArchive(url: url),
              let container = archive.read("META-INF/container.xml").flatMap(XParser.parse),
              let opfPath = container.find("rootfile")?.attrs["full-path"],
              let opf = archive.read(opfPath).flatMap(XParser.parse) else { return nil }
        self.archive = archive
        title = opf.find("title")?.allText.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Untitled"
        author = opf.find("creator")?.allText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        language = opf.find("language")?.allText.trimmingCharacters(in: .whitespacesAndNewlines)

        var manifest: [String: XNode] = [:]
        for item in opf.find("manifest")?.kids("item") ?? [] { if let id = item.attrs["id"] { manifest[id] = item } }
        let pages = ["application/xhtml+xml", "text/html"]
        let found = (opf.find("spine")?.kids("itemref") ?? []).compactMap { ref -> String? in
            guard let item = ref.attrs["idref"].flatMap({ manifest[$0] }), pages.contains(item.attrs["media-type"] ?? ""),
                  let href = item.attrs["href"] else { return nil }
            return Epub.resolve(href, from: opfPath)
        }
        guard !found.isEmpty else { return nil }
        spine = found
        indexOfPath = Dictionary(found.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

        // EPUB 3 has a "nav" page. EPUB 2 has an NCX file.
        if let nav = manifest.values.first(where: { ($0.attrs["properties"] ?? "").contains("nav") }), let href = nav.attrs["href"] {
            let path = Epub.resolve(href, from: opfPath)
            if let tree = archive.read(path).flatMap(XParser.parse),
               let list = tree.all("nav").first(where: { ($0.attrs["epub:type"] ?? $0.attrs["type"] ?? "").contains("toc") })?.find("ol") {
                toc = Epub.readNav(list, from: path, level: 0)
            }
        }
        if toc.isEmpty, let ncx = manifest.values.first(where: { $0.attrs["media-type"] == "application/x-dtbncx+xml" }), let href = ncx.attrs["href"] {
            let path = Epub.resolve(href, from: opfPath)
            if let tree = archive.read(path).flatMap(XParser.parse), let map = tree.find("navMap") {
                toc = Epub.readNCX(map, from: path, level: 0)
            }
        }
        toc = toc.filter { indexOfPath[$0.path] != nil }

        // A narrated book names a timing file on each page of its reading order.
        for ref in opf.find("spine")?.kids("itemref") ?? [] {
            guard let item = ref.attrs["idref"].flatMap({ manifest[$0] }), let id = item.attrs["media-overlay"],
                  let href = manifest[id]?.attrs["href"] else { continue }
            let path = Epub.resolve(href, from: opfPath)
            if !smilPaths.contains(path) { smilPaths.append(path) }
        }
    }

    // A book made from some other kind of document, as pages.
    init(title: String, author: String, files: VirtualFiles, spine: [String], toc: [TocEntry], clips: [OverlayClip]? = nil) {
        syntheticClips = clips
        archive = files
        self.title = title; self.author = author; language = nil
        self.spine = spine
        indexOfPath = Dictionary(spine.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        self.toc = toc
    }

    // One sentence of a narrated book: which one, and when it's said in which audio file.
    struct OverlayClip { let page: Int; let fragment: String; let file: String; let begin, end: Double }
    func overlayClips() -> [OverlayClip] {
        if let syntheticClips { return syntheticClips }
        var out: [OverlayClip] = []
        for smil in smilPaths {
            guard let root = archive.read(smil).flatMap(XParser.parse) else { continue }
            for par in root.all("par") {
                guard let src = par.kids("text").first?.attrs["src"], let audio = par.kids("audio").first, let file = audio.attrs["src"],
                      let begin = Epub.clock(audio.attrs["clipBegin"] ?? audio.attrs["clipbegin"]) ?? Optional(0.0),
                      let end = Epub.clock(audio.attrs["clipEnd"] ?? audio.attrs["clipend"]) else { continue }
                let (path, fragment) = Epub.split(src, from: smil)
                guard let fragment, let page = indexOfPath[path] else { continue }
                out.append(OverlayClip(page: page, fragment: fragment, file: Epub.resolve(file, from: smil), begin: begin, end: end))
            }
        }
        return out
    }
    // "12.5s", "250ms", "00:01:02.5" and a plain 12.5 all mean a time.
    static func clock(_ text: String?) -> Double? {
        guard var t = text?.trimmingCharacters(in: .whitespaces).lowercased(), !t.isEmpty else { return nil }
        if t.hasPrefix("npt=") { t.removeFirst(4) }
        if t.contains(":") { return t.split(separator: ":").map { Double($0) ?? 0 }.reduce(0) { $0 * 60 + $1 } }
        for (suffix, scale) in [("ms", 0.001), ("min", 60.0), ("h", 3600.0), ("s", 1.0)] where t.hasSuffix(suffix) {
            return Double(t.dropLast(suffix.count)).map { $0 * scale }
        }
        return Double(t)
    }

    func index(of path: String) -> Int? { indexOfPath[path] }
    func data(for path: String) -> Data? { archive.read(path) }
    func html(_ index: Int) -> String? { spine.indices.contains(index) ? archive.read(spine[index]).map { String(decoding: $0, as: UTF8.self) } : nil }

    // "../Images/a.png" next to "OEBPS/Text/ch1.xhtml" is "OEBPS/Images/a.png".
    static func resolve(_ href: String, from file: String) -> String {
        let clean = (href.components(separatedBy: "#").first ?? href)
        let decoded = clean.removingPercentEncoding ?? clean
        var parts = file.split(separator: "/", omittingEmptySubsequences: true).dropLast().map(String.init)
        for piece in decoded.split(separator: "/", omittingEmptySubsequences: true) {
            if piece == ".." { _ = parts.popLast() } else if piece != "." { parts.append(String(piece)) }
        }
        return parts.joined(separator: "/")
    }
    private static func split(_ href: String, from file: String) -> (String, String?) {
        let frag = href.components(separatedBy: "#").dropFirst().first.flatMap { $0.isEmpty ? nil : $0.removingPercentEncoding ?? $0 }
        return (href.hasPrefix("#") ? file : resolve(href, from: file), frag)
    }
    private static func readNav(_ list: XNode, from file: String, level: Int) -> [TocEntry] {
        var out: [TocEntry] = []
        for li in list.kids("li") {
            if let a = li.kids("a").first ?? li.kids("span").first, let href = li.kids("a").first?.attrs["href"] {
                let (path, frag) = split(href, from: file)
                let title = a.allText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                out.append(TocEntry(title: title, path: path, fragment: frag, level: level))
            }
            if let sub = li.kids("ol").first { out += readNav(sub, from: file, level: level + 1) }
        }
        return out
    }
    private static func readNCX(_ node: XNode, from file: String, level: Int) -> [TocEntry] {
        var out: [TocEntry] = []
        for point in node.kids("navPoint") {
            if let src = point.kids("content").first?.attrs["src"] {
                let (path, frag) = split(src, from: file)
                let title = (point.kids("navLabel").first?.allText ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                out.append(TocEntry(title: title, path: path, fragment: frag, level: level))
            }
            out += readNCX(point, from: file, level: level + 1)
        }
        return out
    }
}
