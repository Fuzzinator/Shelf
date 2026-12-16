import Foundation

// Works out where the narration is in the text, and where in the narration a spot of text is.
//
// Without a recording of when each sentence is said, this is an estimate: chapters are matched by name to the
// book's contents list, and within a chapter the place is worked out from how much text has gone by. Spots you
// mark yourself are exact, and the estimate bends around them.
// What the read-along needs to know about a document, whatever kind it is.
struct ReadAlongSource {
    struct Point { let title: String; let page: Int; let offset: @Sendable () -> Int }   // a contents entry, and how many words into its page
    let pages: Int
    let points: [Point]
    // Makes the function that counts a page's words. Called in the background, so each use gets its own.
    let makeCounter: @Sendable () -> (Int) -> Int

    static func epub(_ epub: Epub) -> ReadAlongSource {
        let points = epub.toc.map { entry -> Point in
            Point(title: entry.title, page: epub.index(of: entry.path) ?? 0, offset: {
                guard let f = entry.fragment, let page = epub.index(of: entry.path), let html = epub.html(page) else { return 0 }
                return ReadAlong.offset(of: f, in: html)
            })
        }
        return ReadAlongSource(pages: epub.spine.count, points: points, makeCounter: { { ReadAlong.words(epub.html($0) ?? "") } })
    }
}

@MainActor final class ReadAlong {
    struct Anchor: Codable, Hashable { var t: Double; var w: Double; var user = false }   // seconds into the book, words into the text

    let source: ReadAlongSource
    private let bookID: String
    private(set) var docWords: [Int] = []      // words on each page
    private(set) var docStart: [Double] = []   // words before each page
    private(set) var total = 0.0
    private var tocWords: [Double] = []        // where each contents entry begins, in words
    private(set) var duration = 1.0
    private(set) var anchors: [Anchor] = []
    private(set) var matched = 0              // chapters matched by name
    private var user: [Anchor]

    init(source: ReadAlongSource, bookID: String) {
        self.source = source; self.bookID = bookID
        let saved = Prefs.d.data(forKey: Scope.key("readAlongAnchors")).flatMap { try? JSONDecoder().decode([String: [Anchor]].self, from: $0) } ?? [:]
        user = saved[bookID] ?? []
    }
    var isReady: Bool { !docWords.isEmpty }
    var hasMarks: Bool { !user.isEmpty }

    // Counts the words in every page, in the background.
    func prepare() async {
        guard docWords.isEmpty else { return }
        let source = self.source
        let (counts, offsets) = await Task.detached(priority: .userInitiated) { () -> ([Int], [Int]) in
            let count = source.makeCounter()
            return ((0..<source.pages).map(count), source.points.map { $0.offset() })
        }.value
        docWords = counts
        var running = 0.0
        docStart = counts.map { count in
            let start = running
            running += Double(count)
            return start
        }
        total = running
        tocWords = zip(source.points, offsets).map { (docStart.indices.contains($0.page) ? docStart[$0.page] : 0) + Double($1) }
    }

    // MARK: Matching chapters

    func rebuild(audio: [(title: String, start: Double)], duration: Double) {
        guard isReady, total > 0 else { return }
        self.duration = max(duration, 1)
        var found: [Anchor] = []
        var lastEntry = -1, lastWord = -1.0
        for chapter in audio {
            let name = Self.norm(chapter.title)
            guard !name.isEmpty else { continue }
            if let j = ((lastEntry + 1)..<max(source.points.count, lastEntry + 1)).first(where: {
                Self.same(name, Self.norm(source.points[$0].title)) && tocWords[$0] > lastWord
            }) {
                found.append(Anchor(t: chapter.start, w: tocWords[j])); lastEntry = j; lastWord = tocWords[j]
            }
        }
        matched = found.count
        if found.count < 3 { found = byCount(audio) ?? byEnds() }
        // Before the first match and after the last, carry on at the book's average pace.
        let pace = total / self.duration
        if let first = found.first, first.t > 1 { found.insert(Anchor(t: 0, w: max(0, first.w - first.t * pace)), at: 0) }
        if let last = found.last, last.t < self.duration - 1 { found.append(Anchor(t: self.duration, w: min(total, last.w + (self.duration - last.t) * pace))) }
        merge(found)
    }
    // Same number of chapters on both sides, once the front and back of the book are set aside.
    private func byCount(_ audio: [(title: String, start: Double)]) -> [Anchor]? {
        let entries = source.points.indices.filter { !Self.isMatter(source.points[$0].title) }
        let chapters = audio.filter { !Self.isMatter($0.title) && !Self.norm($0.title).contains("credits") }
        guard entries.count >= 4, chapters.count >= 4, abs(entries.count - chapters.count) <= 2 else { return nil }
        let pairs = min(entries.count, chapters.count)
        var out: [Anchor] = []
        for k in 0..<pairs where tocWords[entries[k]] > (out.last?.w ?? -1) { out.append(Anchor(t: chapters[k].start, w: tocWords[entries[k]])) }
        return out.count >= 3 ? out : nil
    }
    // Nothing to go on but the ends: the first chapter at the start, and the back matter at the end.
    private func byEnds() -> [Anchor] {
        let start = source.points.indices.first { !Self.isMatter(source.points[$0].title) }.map { tocWords[$0] } ?? 0
        let back = source.points.indices.first { tocWords[$0] > total * 0.6 && Self.isBack(source.points[$0].title) }.map { tocWords[$0] } ?? total
        return [Anchor(t: 0, w: start), Anchor(t: duration, w: max(back, start + 1))]
    }

    // Your marks win. Estimated anchors that would put the text out of order around them are dropped.
    private func merge(_ auto: [Anchor]) {
        var result: [Anchor] = []
        for a in (auto + user).sorted(by: { $0.t < $1.t }) {
            if a.user { while let last = result.last, !last.user, last.w >= a.w { result.removeLast() } }
            if let last = result.last, last.w >= a.w { continue }
            result.append(a)
        }
        anchors = result
        autoCache = auto
    }
    private var autoCache: [Anchor] = []

    // Marks that the narration is at this spot of text now.
    func mark(seconds: Double, word: Double) {
        user.removeAll { abs($0.t - seconds) < 3 }
        user.append(Anchor(t: seconds, w: word, user: true))
        save(); merge(autoCache)
    }
    func resetMarks() { user = []; save(); merge(autoCache) }
    private func save() {
        var all = Prefs.d.data(forKey: Scope.key("readAlongAnchors")).flatMap { try? JSONDecoder().decode([String: [Anchor]].self, from: $0) } ?? [:]
        all[bookID] = user.isEmpty ? nil : user
        Prefs.d.set(try? JSONEncoder().encode(all), forKey: Scope.key("readAlongAnchors"))
    }

    // MARK: Converting

    func word(at seconds: Double) -> Double {
        guard anchors.count >= 2 else { return total * min(max(seconds / duration, 0), 1) }
        let i = segment { $0.t <= seconds }
        let a = anchors[i], b = anchors[i + 1]
        let w = a.w + (seconds - a.t) * (b.w - a.w) / max(b.t - a.t, 0.001)
        return min(max(w, 0), total)
    }
    func seconds(atWord word: Double) -> Double {
        guard anchors.count >= 2 else { return duration * word / max(total, 1) }
        let i = segment { $0.w <= word }
        let a = anchors[i], b = anchors[i + 1]
        let s = a.t + (word - a.w) * (b.t - a.t) / max(b.w - a.w, 0.001)
        return min(max(s, 0), duration)
    }
    // The last anchor that fits, kept so a pair is always there to measure between.
    private func segment(_ fits: (Anchor) -> Bool) -> Int {
        let last = anchors.lastIndex(where: fits) ?? 0
        return min(last, anchors.count - 2)
    }
    func page(forWord word: Double) -> (index: Int, fraction: Double) {
        guard !docWords.isEmpty else { return (0, 0) }
        // The last page with text that begins at or before this word. Pages with none, like a cover, are skipped.
        var index = docWords.firstIndex { $0 > 0 } ?? 0
        for i in docStart.indices where docWords[i] > 0 && docStart[i] <= word { index = i }
        let count = Double(max(docWords[index], 1))
        return (index, min(max((word - docStart[index]) / count, 0), 1))
    }
    func word(page: Int, fraction: Double) -> Double {
        guard docStart.indices.contains(page) else { return 0 }
        return docStart[page] + fraction * Double(docWords[page])
    }

    // MARK: Text

    nonisolated static func words(_ html: String) -> Int {
        var text = html
        for pattern in ["<head[\\s\\S]*?</head>", "<(script|style)[^>]*>[\\s\\S]*?</\\1>", "<[^>]*>"] {
            text = text.replacingOccurrences(of: pattern, with: " ", options: [.regularExpression, .caseInsensitive])
        }
        var n = 0
        for token in text.split(whereSeparator: { $0.isWhitespace }) where token.contains(where: { $0.isLetter || $0.isNumber }) { n += 1 }
        return n
    }
    nonisolated static func plainWords(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }.count
    }
    nonisolated static func offset(of fragment: String, in html: String) -> Int {
        for pattern in ["id=\"\(fragment)\"", "id='\(fragment)'", "name=\"\(fragment)\""] {
            if let r = html.range(of: pattern) { return words(String(html[html.startIndex..<r.lowerBound])) }
        }
        return 0
    }

    // MARK: Chapter names

    private static let small = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
                                "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
                                "eighteen": 18, "nineteen": 19]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
    // "Chapter Twenty-One: The Road" and "21. The Road" both become "21 the road".
    static func norm(_ title: String) -> String {
        var words = title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        words.removeAll { ["chapter", "part", "book", "section"].contains($0) }
        var out: [String] = []
        var i = 0
        while i < words.count {
            if let t = tens[words[i]] {
                if i + 1 < words.count, let o = small[words[i + 1]] { out.append(String(t + o)); i += 2; continue }
                out.append(String(t)); i += 1; continue
            }
            out.append(small[words[i]].map(String.init) ?? words[i]); i += 1
        }
        return out.joined(separator: " ")
    }
    static func same(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let x = a.split(separator: " "), y = b.split(separator: " ")
        // "7" against "7 the road".
        if let p = x.first.flatMap({ Int($0) }), let q = y.first.flatMap({ Int($0) }), p == q, x.count == 1 || y.count == 1 { return true }
        return min(a.count, b.count) >= 5 && (a.hasPrefix(b) || b.hasPrefix(a))
    }
    private static func isBack(_ title: String) -> Bool {
        let t = title.lowercased()
        return ["acknowledg", "about the author", "also by", "discover", "excerpt", "newsletter", "index", "glossary", "permissions", "copyright"].contains { t.contains($0) }
    }
    private static func isMatter(_ title: String) -> Bool {
        let t = title.lowercased()
        return isBack(title) || ["cover", "title page", "half title", "contents", "dedication", "epigraph", "praise", "other books", "map", "credits", "also by"].contains { t.contains($0) }
    }
}

extension Player {
    var bookDuration: Double { tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 } }
    // Seconds into the whole book, not just the file.
    var bookSeconds: Double? {
        guard book != nil, tracks.indices.contains(index) else { return nil }
        return tracks.prefix(index).reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 } + time
    }
    // Every chapter of the book with its start, across all its files.
    func audioChapters() -> [(title: String, start: Double)] {
        var out: [(title: String, start: Double)] = []
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            if let list = chapters[track.id], list.count > 1 {
                for c in list { out.append((c.title.isEmpty ? "Chapter \(out.count + 1)" : c.title, offset + c.start)) }
            } else {
                out.append((book?.folder == nil ? track.label(i + 1) : track.title, offset))
            }
            offset += Double(track.duration ?? 0) / 1000
        }
        return out
    }
    func jump(toBookSeconds seconds: Double) {
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            let length = Double(track.duration ?? 0) / 1000
            if seconds < offset + length || i == tracks.count - 1 { return jump(to: i, at: max(0, min(seconds - offset, length))) }
            offset += length
        }
    }
}
