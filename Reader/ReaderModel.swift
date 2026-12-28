import SwiftUI

// What the reader shows, and how its sentences are timed. Every kind of book (live text, generated text, EPUB and
// the other documents) becomes this one shape, so there is only one way of drawing and highlighting it.

struct ReaderSentence: Identifiable, Sendable {
    let id: Int                  // position in the whole book
    let text: String
    var start: Double? = nil     // seconds into the audiobook, when known
    var end: Double? = nil
    var word = 0                 // where its first word falls among all the book's words
    var words = 0
    var place = 0.0              // the same, as ReadAlong counts them, for estimates
}
struct ReaderParagraph: Identifiable, Sendable { let id: Int; var sentences: [ReaderSentence] }
struct ReaderChapter: Sendable {
    var title: String
    var page: Int                // the EPUB page it came from
    var paragraphs: [ReaderParagraph]
}

struct ReaderLook {
    var theme = "system"       // system, light, sepia, dark
    var dark = false           // what "system" turns out to be
    private var name: String { theme == "system" ? (dark ? "dark" : "light") : theme }
    var highlight: Color {
        switch name {
        case "dark": return Color.yellow.opacity(0.28)
        case "sepia": return Color.orange.opacity(0.3)
        default: return Color.yellow.opacity(0.4)
        }
    }
    var foreground: Color {
        switch name {
        case "dark": return Color(red: 0.9, green: 0.9, blue: 0.92)
        case "sepia": return Color(red: 0.357, green: 0.275, blue: 0.212)
        default: return Color(red: 0.11, green: 0.11, blue: 0.12)
        }
    }
    var background: Color {
        switch name {
        case "dark": return Color(red: 0.11, green: 0.11, blue: 0.12)
        case "sepia": return Color(red: 0.957, green: 0.925, blue: 0.847)
        default: return .white
        }
    }
}

// How much later (positive) or earlier (negative) than the narration the highlight moves, in seconds.
enum HighlightTiming {
    static let key = "highlightOffset"
    // What the listen-along reader did before this was a setting in seconds.
    static var standard: Double { -((UserDefaults.standard.object(forKey: "liveLead") as? Double) ?? 0.35) }
    static func label(_ v: Double) -> String {
        abs(v) < 0.005 ? "On the word" : String(format: "%.2f s %@", abs(v), v > 0 ? "later" : "earlier")
    }
}

// The sentence being said at a point of the audio, among sentences listed in the order they're said.
enum SentenceClock {
    struct Mark: Sendable { let id: Int; let start, end: Double }
    static func current(at t: Double, in marks: [Mark]) -> Int? {
        var low = 0, high = marks.count - 1, best = -1
        while low <= high {
            let mid = (low + high) / 2
            if marks[mid].start <= t { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        guard best >= 0, t <= marks[best].end + 3 else { return nil }
        // Once the last word is said, go to the next sentence without waiting for its first word.
        if best + 1 < marks.count, t >= marks[best].end, marks[best + 1].start - t < 1.15 { return marks[best + 1].id }
        return marks[best].id
    }
}

// Lines up the words of an ebook with words heard in the audio, which carry real times. This is what gives an
// ebook the same accuracy as live text: nothing is worked out from how long the book is.
struct HeardAlignment: Sendable {
    private let index: [String: [Int]]      // every run of three words in the book, and where it is
    private var anchors: [(w: Int, t: Double)] = []
    var isEmpty: Bool { anchors.isEmpty }
    // Places you've pointed out yourself. They win over anything matched automatically.
    var pins: [(w: Int, t: Double)] = []

    static func conflicts(_ a: (w: Int, t: Double), _ pin: (w: Int, t: Double)) -> Bool {
        abs(a.w - pin.w) <= 40 || (a.w < pin.w && a.t >= pin.t) || (a.w > pin.w && a.t <= pin.t)
    }

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { $0.isWhitespace || "-–—…".contains($0) }).compactMap {
            let word = $0.filter { $0.isLetter || $0.isNumber }
            return word.isEmpty ? nil : word
        }
    }

    init(book: [String]) {
        var index: [String: [Int]] = [:]
        if book.count >= 3 {
            for i in 0..<(book.count - 2) { index[book[i] + " " + book[i + 1] + " " + book[i + 2], default: []].append(i) }
        }
        self.index = index
    }

    mutating func listen(_ heard: [TWord]) {
        var said: [(word: String, t: Double)] = []
        for w in heard { for part in Self.tokens(w.w) { said.append((part, w.s)) } }
        anchors = []
        let mine = pins
        defer {
            anchors.removeAll { a in mine.contains { Self.conflicts(a, $0) } }
            anchors = (anchors + mine).sorted { $0.w < $1.w }
        }
        guard said.count >= 3 else { return }
        var hits: [(h: Int, w: Int)] = []
        for h in 0..<(said.count - 2) {
            // A phrase that turns up all over the book says nothing.
            guard let places = index[said[h].word + " " + said[h + 1].word + " " + said[h + 2].word], places.count <= 4 else { continue }
            for p in places { hits.append((h, p)) }
        }
        // A match counts only when its neighbours agree on where in the book this is.
        var good: [(w: Int, t: Double)] = []
        for (i, hit) in hits.enumerated() {
            var agree = 0
            for step in [-1, 1] {
                var j = i + step
                while j >= 0, j < hits.count, abs(hits[j].h - hit.h) <= 25 {
                    if hits[j].h != hit.h, abs((hits[j].w - hits[j].h) - (hit.w - hit.h)) <= 6 { agree += 1 }
                    j += step
                }
            }
            if agree >= 2 { good.append((hit.w, said[hit.h].t)) }
        }
        good.sort { ($0.w, $0.t) < ($1.w, $1.t) }
        anchors = Self.rising(good)
    }

    // The longest run in which later words are also said later. Anything out of step is a false match.
    private static func rising(_ list: [(w: Int, t: Double)]) -> [(w: Int, t: Double)] {
        var tails: [Int] = [], before = [Int](repeating: -1, count: list.count)
        for i in list.indices {
            var low = 0, high = tails.count
            while low < high {
                let mid = (low + high) / 2
                if list[tails[mid]].t <= list[i].t { low = mid + 1 } else { high = mid }
            }
            if low > 0 { before[i] = tails[low - 1] }
            if low == tails.count { tails.append(i) } else { tails[low] = i }
        }
        var out: [(w: Int, t: Double)] = []
        var k = tails.last ?? -1
        while k >= 0 {
            if out.last?.w != list[k].w { out.append(list[k]) }
            k = before[k]
        }
        return out.reversed()
    }

    // When a word of the book is said, if that stretch has been heard.
    func time(ofWord w: Int) -> Double? {
        var low = 0, high = anchors.count - 1, i = -1
        while low <= high {
            let mid = (low + high) / 2
            if anchors[mid].w <= w { i = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let a = i >= 0 ? anchors[i] : nil, b = i + 1 < anchors.count ? anchors[i + 1] : nil
        if let a, a.w == w { return a.t }
        if let a, let b, b.w - a.w <= 80, b.t - a.t <= 40 { return a.t + (b.t - a.t) * Double(w - a.w) / Double(b.w - a.w) }
        // Just past either end of what matched, carry on at speaking pace.
        if let a, w - a.w <= 20 { return a.t + Double(w - a.w) / 2.7 }
        if let b, b.w - w <= 20 { return b.t - Double(b.w - w) / 2.7 }
        return nil
    }

    func marks(_ sentences: [ReaderSentence]) -> [SentenceClock.Mark] {
        var out: [SentenceClock.Mark] = []
        for s in sentences {
            guard let start = time(ofWord: s.word), start >= (out.last?.start ?? 0) else { continue }
            let end = time(ofWord: s.word + max(s.words - 1, 0)) ?? start + Double(s.words) / 2.7
            out.append(.init(id: s.id, start: start, end: max(end, start) + 0.4))
        }
        return out
    }
}

// The book's text, built from whichever source it has.
enum ReaderDocument {
    // Generated text already has a time for every sentence.
    static func transcript(_ file: TranscriptFile) -> [ReaderChapter] {
        var chapters: [ReaderChapter] = []
        var n = 0, p = 0
        for chapter in file.chapters where !chapter.sentences.isEmpty {
            var groups: [[ReaderSentence]] = []
            for s in chapter.sentences {
                if s.newParagraph || groups.isEmpty { groups.append([]) }
                groups[groups.count - 1].append(ReaderSentence(id: n, text: s.text, start: s.start, end: s.end))
                n += 1
            }
            chapters.append(ReaderChapter(title: chapter.title, page: chapters.count,
                                          paragraphs: groups.map { g in p += 1; return ReaderParagraph(id: p, sentences: g) }))
        }
        return chapters
    }

    // Live text is one long chapter that grows.
    static func live(_ list: [TranscriptFile.Sentence]) -> [ReaderChapter] {
        transcript(TranscriptFile(title: "", author: "", chapters: [.init(title: "", sentences: list)]))
    }

    @MainActor static func ebook(_ epub: Epub, url: URL, along: ReadAlong) async -> [ReaderChapter] {
        let docWords = along.docWords, docStart = along.docStart
        return await Task.detached(priority: .userInitiated) {
            build(epub, BookText.extract(epub, savedFor: url), docWords: docWords, docStart: docStart)
        }.value
    }

    private static func build(_ epub: Epub, _ pages: [BookText.PageText], docWords: [Int], docStart: [Double]) -> [ReaderChapter] {
        var chapters: [ReaderChapter] = []
        var n = 0, p = 0, word = 0
        for page in pages where docWords.indices.contains(page.page) {
            let counted = page.paragraphs.reduce(0) { $0 + $1.reduce(0) { $0 + $1.words } }
            // ReadAlong counts a page's words a little differently, so scale one to the other.
            let scale = Double(docWords[page.page]) / Double(max(counted, 1))
            var run = 0
            let paragraphs = page.paragraphs.map { raw -> ReaderParagraph in
                p += 1
                return ReaderParagraph(id: p, sentences: raw.map { s in
                    let count = HeardAlignment.tokens(s.text).count
                    let sentence = ReaderSentence(id: n, text: s.text, word: word, words: count,
                                                  place: docStart[page.page] + Double(run) * scale)
                    n += 1; word += count; run += s.words
                    return sentence
                })
            }
            let title = epub.toc.last { (epub.index(of: $0.path) ?? 0) <= page.page }?.title ?? ""
            chapters.append(ReaderChapter(title: title, page: page.page, paragraphs: paragraphs))
        }
        return chapters
    }
}

// Finding highlighted text in the audio.
extension HeardAlignment {
    // When the word at `focus` in `phrase` is said, going by the heard words. Needs most of the phrase, in order.
    // With more than one good place, the one nearest `now` wins.
    static func find(_ phrase: [String], focus: Int, in heard: [TWord], near now: Double) -> Double? {
        var said: [(word: String, t: Double)] = []
        for w in heard { for part in tokens(w.w) { said.append((part, w.s)) } }
        let n = phrase.count
        guard n >= 5, said.count >= 5 else { return nil }
        let wanted = Set(phrase), need = max(5, Int(Double(n) * 0.6))
        var best: (score: Int, distance: Double, t: Double)?
        for start in 0..<said.count {
            let window = said[start..<min(start + n + 4, said.count)]
            guard wanted.contains(said[start].word), window.filter({ wanted.contains($0.word) }).count >= need else { continue }
            // The longest run of words the two share in the same order.
            let w = Array(window), m = w.count
            var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i][j] = phrase[i] == w[j].word ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
            let score = table[0][0]
            guard score >= need else { continue }
            var i = 0, j = 0
            var nearest: (gap: Int, t: Double)?
            while i < n, j < m {
                if phrase[i] == w[j].word {
                    let gap = abs(i - focus)
                    if nearest == nil || gap < nearest!.gap { nearest = (gap, w[j].t + Double(focus - i) / 2.7) }
                    i += 1; j += 1
                } else if table[i + 1][j] >= table[i][j + 1] { i += 1 } else { j += 1 }
            }
            guard let t = nearest?.t else { continue }
            let distance = abs(t - now)
            if best == nil || score > best!.score || (score == best!.score && distance < best!.distance) { best = (score, distance, t) }
        }
        return best?.t
    }

    // Listens to the stretch around a point in the book, for when it hasn't been written out already.
    @MainActor static func listenAround(_ seconds: Double, player: Player, locale: Locale) async -> [TWord] {
        guard let spot = player.trackTime(atBookSeconds: seconds), let source = player.clipSource(spot.index) else { return [] }
        let fileLength = Double(player.tracks[spot.index].duration ?? 0) / 1000
        let from = max(spot.time - 40, 0), length = min(55, fileLength - from)
        guard length > 5, let clip = await Hearing.clip(source, from: from, length: length) else { return [] }
        defer { try? FileManager.default.removeItem(at: clip) }
        var utterances: [Utterance] = []
        if await ModernSpeech.available(for: locale) {
            utterances = (try? await ModernSpeech.transcribe(clip, locale: locale)) ?? []
        } else if await Hearing.authorized(), let u = await Hearing.utterance(clip, locale: locale, length: length) {
            utterances = [u]
        }
        let offset = seconds - spot.time + from
        return utterances.flatMap { Transcription.words(from: $0, offset: offset) }
    }
}
