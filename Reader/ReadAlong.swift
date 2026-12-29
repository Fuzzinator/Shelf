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
    // Makes the function that lists a page's words, simplified to lowercase letters and digits, for finding what was heard.
    let makeWords: @Sendable () -> (Int) -> [String]
    // For a narrated book: its sentence timings, and how many words into a page each sentence begins.
    var overlay: (clips: @Sendable () -> [Epub.OverlayClip], offsets: @Sendable (Int, Set<String>) -> [String: Int])? = nil

    static func epub(_ epub: Epub) -> ReadAlongSource {
        let points = epub.toc.map { entry -> Point in
            Point(title: entry.title, page: epub.index(of: entry.path) ?? 0, offset: {
                guard let f = entry.fragment, let page = epub.index(of: entry.path), let html = epub.html(page) else { return 0 }
                return ReadAlong.offset(of: f, in: html)
            })
        }
        return ReadAlongSource(pages: epub.spine.count, points: points,
                               makeCounter: { { ReadAlong.words(epub.html($0) ?? "") } },
                               makeWords: { { ReadAlong.tokens(html: epub.html($0) ?? "") } },
                               overlay: !epub.hasOverlay ? nil : (
                                   clips: { epub.overlayClips() },
                                   offsets: { page, wanted in epub.html(page).map { ReadAlong.scan($0, wanted: wanted).offsets } ?? [:] }))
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
    private(set) var exact = false            // the book carries its own sentence timings
    private struct OverlayPoint { let file: String; let begin, end: Double; let page: Int; let fragment: String; let word: Double }
    private var overlayPoints: [OverlayPoint] = []
    private var timeline: [(t: Double, page: Int, fragment: String)] = []
    private var user: [Anchor]
    private(set) var lead = 0.0              // seconds of introduction before the audio gets to the text, as set by you
    private(set) var autoLead = 0.0          // the same, when Talehold worked it out itself
    // Where the book's own text begins in the audio: what you set, or else what was worked out.
    var introEnd: Double { lead != 0 ? lead : autoLead }

    init(source: ReadAlongSource, bookID: String) {
        self.source = source; self.bookID = bookID
        let saved = Prefs.d.data(forKey: Scope.key("readAlongAnchors")).flatMap { try? JSONDecoder().decode([String: [Anchor]].self, from: $0) } ?? [:]
        user = saved[bookID] ?? []
        lead = (Prefs.d.dictionary(forKey: Scope.key("readAlongLead")) as? [String: Double])?[bookID] ?? 0
    }
    var isReady: Bool { !docWords.isEmpty }
    var hasMarks: Bool { !user.isEmpty }

    // Spots marked or heard before were placed against the old start, so they're dropped.
    func setLead(_ seconds: Double) {
        lead = abs(seconds) < 0.5 ? 0 : seconds
        var all = Prefs.d.dictionary(forKey: Scope.key("readAlongLead")) as? [String: Double] ?? [:]
        all[bookID] = lead == 0 ? nil : lead
        Prefs.d.set(all, forKey: Scope.key("readAlongLead"))
        resetMarks()
    }
    // The first word of the story, past the cover and other front matter.
    var storyStart: Double {
        source.points.indices.first { !Self.isMatter(source.points[$0].title) && tocWords.indices.contains($0) }.map { tocWords[$0] } ?? 0
    }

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

        if let overlay = source.overlay {
            let found = await Task.detached(priority: .userInitiated) { () -> [(clip: Epub.OverlayClip, offset: Int)] in
                let clips = overlay.clips()
                var wanted: [Int: Set<String>] = [:]
                for c in clips { wanted[c.page, default: []].insert(c.fragment) }
                var where_: [Int: [String: Int]] = [:]
                for (page, ids) in wanted { where_[page] = overlay.offsets(page, ids) }
                return clips.compactMap { c in where_[c.page]?[c.fragment].map { (c, $0) } }
            }.value
            overlayPoints = found.map {
                OverlayPoint(file: $0.clip.file, begin: $0.clip.begin, end: $0.clip.end, page: $0.clip.page, fragment: $0.clip.fragment,
                             word: (docStart.indices.contains($0.clip.page) ? docStart[$0.clip.page] : 0) + Double($0.offset))
            }
        }
    }

    // MARK: Matching chapters

    func rebuild(audio: [(title: String, start: Double)], duration: Double, tracks: [(start: Double, length: Double)] = []) {
        guard isReady, total > 0 else { return }
        self.duration = max(duration, 1)
        // A narrated book says exactly when each sentence is spoken, so nothing needs estimating.
        if let exact = fromOverlay(tracks: tracks) {
            self.exact = true; matched = exact.count; autoLead = 0
            merge(exact)
            return
        }
        self.exact = false
        // Without a start you've set, look for an introduction file at the front.
        autoLead = self.lead == 0 ? introFile(audio: audio, tracks: tracks) : 0
        let lead = introEnd
        // Files or chapters that are all introduction have no text to match.
        var audio = audio
        if lead > 1 {
            audio = audio.filter { $0.start >= lead - 1 }
            if audio.first.map({ $0.start > lead + 1 }) ?? true { audio.insert(("", lead), at: 0) }
        }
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
        if lead <= 1, let first = found.first, first.t > 1 { found.insert(Anchor(t: 0, w: max(0, first.w - first.t * pace)), at: 0) }
        if let last = found.last, last.t < self.duration - 1 { found.append(Anchor(t: self.duration, w: min(total, last.w + (self.duration - last.t) * pace))) }
        merge(found)
    }
    // A short file at the front ("Publisher Presents...") when there's one more file than the book has chapters.
    // Left in, it would be matched to chapter 1, and every chapter after it would be one out.
    private func introFile(audio: [(title: String, start: Double)], tracks: [(start: Double, length: Double)]) -> Double {
        guard tracks.count >= 3, let first = tracks.first, first.length > 0, first.length < 600 else { return 0 }
        let chapters = source.points.indices.filter { !Self.isMatter(source.points[$0].title) }.count
        let presents = audio.first.map { Self.norm($0.title).contains("present") } ?? false
        guard presents || chapters == tracks.count - 1 else { return 0 }
        return tracks[1].start
    }
    // The book's own timings, laid against this recording. Its audio is the same recording if its files match
    // the recording's one for one, or if the whole of it is about as long.
    private func fromOverlay(tracks: [(start: Double, length: Double)]) -> [Anchor]? {
        guard overlayPoints.count >= 20 else { return nil }
        var order: [String] = []
        var longest: [String: Double] = [:]
        for p in overlayPoints {
            if longest[p.file] == nil { order.append(p.file) }
            longest[p.file] = max(longest[p.file] ?? 0, p.end)
        }
        var start: [String: Double] = [:]
        var scale = 1.0
        // The files the text could be read from: all of them, less any introduction.
        var story = lead > 1 ? tracks.filter { $0.start >= lead - 1 } : tracks
        // One file more than the book expects is nearly always an introduction at the front.
        if lead == 0, tracks.count == order.count + 1, (tracks.first?.length ?? .infinity) < 600 { story = Array(tracks.dropFirst()) }
        let oneForOne = order.count == story.count
            && zip(order, story).allSatisfy({ (longest[$0] ?? 0) <= $1.length + 2 && (longest[$0] ?? 0) >= $1.length * 0.8 })
            && (lead <= 1 || abs((story.first?.start ?? 0) - lead) < 2)
        if order == ["#book"] {   // made from this audio, so already in seconds into the book
            start["#book"] = lead
        } else if oneForOne {
            for (file, track) in zip(order, story) { start[file] = track.start + (lead <= 1 ? lead : 0) }
        } else {
            var run = 0.0
            for file in order { start[file] = run; run += longest[file] ?? 0 }
            if lead != 0 {   // you've said where it starts, so take that rather than stretching it to fit
                for file in order { start[file, default: 0] += lead }
            } else {
                scale = run > 0 ? duration / run : 1
                guard abs(scale - 1) < 0.05 else { return nil }
            }
        }
        var found: [Anchor] = []
        var line: [(t: Double, page: Int, fragment: String)] = []
        for p in overlayPoints {
            let t = ((start[p.file] ?? 0) + p.begin) * scale
            if let last = found.last, t <= last.t || p.word <= last.w { continue }   // out of order, so it can't be trusted
            line.append((t, p.page, p.fragment))
            if found.last.map({ t - $0.t >= 2 }) ?? true { found.append(Anchor(t: t, w: p.word)) }
        }
        guard found.count >= 20 else { return nil }
        timeline = line
        return found
    }
    // The sentence being said at this point of the book, for a narrated book.
    func sentence(at seconds: Double) -> (page: Int, fragment: String)? {
        guard exact, !timeline.isEmpty else { return nil }
        var low = 0, high = timeline.count - 1, best = 0
        while low <= high {
            let mid = (low + high) / 2
            if timeline[mid].t <= seconds { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return (timeline[best].page, timeline[best].fragment)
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
        return [Anchor(t: max(introEnd, 0), w: start), Anchor(t: duration, w: max(back, start + 1))]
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
        let seconds = max(seconds, introEnd)   // during the introduction, stay at the start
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
        var low = 0, high = anchors.count - 1, best = 0
        while low <= high {
            let mid = (low + high) / 2
            if fits(anchors[mid]) { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return min(best, anchors.count - 2)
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

    // MARK: Finding what was heard

    // The words of the text around a spot, with the word number the first one has in the whole text.
    func textWords(from low: Double, to high: Double) async -> (start: Double, tokens: [String]) {
        guard isReady else { return (0, []) }
        let first = page(forWord: max(low, 0)).index, last = page(forWord: min(high, total)).index
        guard first <= last else { return (0, []) }
        let source = self.source
        let pieces = await Task.detached(priority: .userInitiated) { () -> [[String]] in
            let make = source.makeWords()
            return (first...last).map(make)
        }.value
        return (docStart[first], pieces.flatMap { $0 })
    }
    // Where the heard words sit in the text, as pairs of positions. Three words in a row that appear
    // in the same order in both are a match, and a place that many matches agree on is the answer.
    nonisolated static func align(heard: [String], text: [String]) -> [(h: Int, t: Int)]? {
        guard heard.count >= 8, text.count >= 8 else { return nil }
        var index: [String: [Int]] = [:]
        for i in 0..<(text.count - 2) { index[text[i] + " " + text[i + 1] + " " + text[i + 2], default: []].append(i) }
        var votes: [Int: Int] = [:]
        var hits: [(h: Int, t: Int)] = []
        for h in 0..<(heard.count - 2) {
            // A phrase that turns up all over the text says nothing.
            guard let places = index[heard[h] + " " + heard[h + 1] + " " + heard[h + 2]], places.count <= 6 else { continue }
            for p in places { votes[p - h, default: 0] += 1; hits.append((h, p)) }
        }
        let scored = votes.keys.map { offset in (offset, (offset - 3...offset + 3).reduce(0) { $0 + (votes[$1] ?? 0) }) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= (heard.count >= 30 ? 4 : 3) else { return nil }
        var seen: Set<Int> = []
        return hits.filter { abs($0.t - $0.h - best.0) <= 3 && seen.insert($0.h).inserted }.sorted { $0.h < $1.h }
    }
    // Adds spots found by listening. One that would put the text out of order around your other spots is left out.
    @discardableResult func addHeard(_ spots: [(t: Double, w: Double)]) -> Int {
        var added = 0
        for s in spots {
            let before = user.filter { $0.t < s.t - 3 }.max { $0.t < $1.t }, after = user.filter { $0.t > s.t + 3 }.min { $0.t < $1.t }
            if let before, before.w >= s.w { continue }
            if let after, after.w <= s.w { continue }
            user.removeAll { abs($0.t - s.t) <= 3 }
            user.append(Anchor(t: s.t, w: s.w, user: true))
            added += 1
        }
        if added > 0 { save(); merge(autoCache) }
        return added
    }

    // MARK: Text

    nonisolated static func words(_ html: String) -> Int { scan(html).count }
    // The same words, one by one, in lowercase letters and digits, the way heard words are written.
    nonisolated static func tokens(plain text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace }).compactMap { raw in
            let word = raw.lowercased().filter { $0.isLetter || $0.isNumber }
            return word.isEmpty ? nil : word
        }
    }
    nonisolated static func tokens(html: String) -> [String] { scan(html, tokens: true).tokens }
    nonisolated static func plainWords(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }.count
    }
    nonisolated static func offset(of fragment: String, in html: String) -> Int {
        scan(html, wanted: [fragment]).offsets[fragment] ?? 0
    }

    // Reads a page once, counting its words and, if asked, listing them, and noting how many words come before each
    // of the named spots (an element's id or name). Tags, scripts, styles and the head aren't text.
    nonisolated static func scan(_ html: String, tokens wantTokens: Bool = false, wanted: Set<String> = []) -> (count: Int, tokens: [String], offsets: [String: Int]) {
        let s = Array(html.unicodeScalars)
        let n = s.count
        var count = 0
        var tokens: [String] = []
        var offsets: [String: Int] = [:]
        var word = String.UnicodeScalarView()
        var inWord = false, hasAlnum = false
        func finish() {
            guard inWord else { return }
            if hasAlnum { count += 1; if wantTokens { tokens.append(String(word).lowercased().filter { $0.isLetter || $0.isNumber }) } }
            word = String.UnicodeScalarView(); inWord = false; hasAlnum = false
        }
        func feed(_ c: Unicode.Scalar) {
            if c.properties.isWhitespace { finish(); return }
            inWord = true
            if wantTokens { word.append(c) }
            if c.properties.isAlphabetic || c.properties.numericType != nil { hasAlnum = true }
        }
        func matches(_ at: Int, _ text: String) -> Bool {
            var k = at
            for ch in text.unicodeScalars {   // the text is lowercase, and the page may not be
                guard k < n else { return false }
                let v = s[k].value
                guard (v >= 65 && v <= 90 ? v + 32 : v) == ch.value else { return false }
                k += 1
            }
            return true
        }
        func find(_ text: String, from: Int) -> Int? {
            guard let first = text.unicodeScalars.first else { return nil }
            var k = from
            while k < n { if s[k].value | 0x20 == first.value | 0x20, matches(k, text) { return k }; k += 1 }
            return nil
        }
        // The value of id="..." or name="..." in the tag between these places.
        func spot(_ from: Int, _ to: Int) -> String? {
            var k = from
            while k < to {
                if s[k].properties.isWhitespace {
                    for key in ["id=", "name="] where matches(k + 1, key) {
                        let q = k + 1 + key.unicodeScalars.count
                        guard q < to, s[q] == "\"" || s[q] == "'" else { continue }
                        var e = q + 1
                        while e < to, s[e] != s[q] { e += 1 }
                        return String(String.UnicodeScalarView(s[(q + 1)..<e]))
                    }
                }
                k += 1
            }
            return nil
        }
        func entity(_ name: String) -> String {
            if name.hasPrefix("#") {
                let hex = name.dropFirst().lowercased().hasPrefix("x")
                if let v = UInt32(name.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10), let u = Unicode.Scalar(v) { return String(u) }
                return "x"
            }
            switch name {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp", "ensp", "emsp", "thinsp": return " "
            case "ndash": return "\u{2013}"
            case "mdash": return "\u{2014}"
            case "hellip": return "\u{2026}"
            case "lsquo": return "\u{2018}"
            case "rsquo": return "\u{2019}"
            case "ldquo": return "\u{201C}"
            case "rdquo": return "\u{201D}"
            default: return "x"   // a letter with an accent, say
            }
        }
        var i = 0
        if let body = find("<body", from: 0) {
            i = body
            while i < n, s[i] != ">" { i += 1 }
            i += 1
        }
        while i < n {
            let c = s[i]
            if c == "<" {
                finish()
                if matches(i, "<!--") { i = find("-->", from: i + 4).map { $0 + 3 } ?? n; continue }
                var j = i + 1
                while j < n, s[j] != ">" { j += 1 }
                if !wanted.isEmpty, let id = spot(i, j), wanted.contains(id), offsets[id] == nil { offsets[id] = count }
                var name = ""
                var k = i + 1
                while k < j, s[k].properties.isAlphabetic { name.unicodeScalars.append(s[k]); k += 1 }
                i = j + 1
                name = name.lowercased()
                if name == "script" || name == "style", let close = find("</" + name, from: i) {
                    var m = close
                    while m < n, s[m] != ">" { m += 1 }
                    i = m + 1
                }
                continue
            }
            if c == "&" {
                var k = i + 1
                while k < n, k < i + 12, s[k] != ";", s[k] != " ", s[k] != "<" { k += 1 }
                if k < n, s[k] == ";" {
                    for ch in entity(String(String.UnicodeScalarView(s[(i + 1)..<k]))).unicodeScalars { feed(ch) }
                    i = k + 1
                    continue
                }
            }
            feed(c)
            i += 1
        }
        finish()
        return (count, tokens, offsets)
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
    // Where each file begins in the book, and how long it is.
    func trackSpans() -> [(start: Double, length: Double)] {
        var out: [(start: Double, length: Double)] = []
        var offset = 0.0
        for track in tracks {
            let length = Double(track.duration ?? 0) / 1000
            out.append((offset, length)); offset += length
        }
        return out
    }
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
