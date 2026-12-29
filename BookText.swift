import SwiftUI
import NaturalLanguage
#if canImport(FoundationModels)
import FoundationModels
#endif

// The words of a book with when each is said, from whatever Talehold has: text made from the audio (kept, or heard so far
// while listening), or an ebook. Search, bookmark quotes and "Where was I?" all work from this.

// One sentence, and when it begins, in seconds into the book.
struct TextSentence: Identifiable, Hashable, Sendable {
    let id: Int
    let text: String
    let key: String      // for searching: lowercase, no accents or punctuation
    let start: Double
    let paragraph: Int
}

struct BookTextIndex {
    var sentences: [TextSentence]
    var exact: Bool      // the times come from text made from the audio, or a narrated ebook, not from an estimate
    var partial: Bool    // only part of the book has been written out
}

// Where seconds into the book fall among the files, and the other sums that need the files' lengths.
enum BookClock {
    static func length(_ track: Item) -> Double { Double(track.duration ?? 0) / 1000 }
    static func duration(_ tracks: [Item]) -> Double { tracks.reduce(0) { $0 + length($1) } }
    static func spans(_ tracks: [Item]) -> [(start: Double, length: Double)] {
        var out: [(start: Double, length: Double)] = []
        var offset = 0.0
        for t in tracks { out.append((offset, length(t))); offset += length(t) }
        return out
    }
    static func bookSeconds(track: Int, seconds: Double, tracks: [Item]) -> Double {
        tracks.prefix(max(track, 0)).reduce(0) { $0 + length($1) } + seconds
    }
    static func spot(atBookSeconds seconds: Double, tracks: [Item]) -> PinnedSpot? {
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            let len = length(track)
            if seconds < offset + len || i == tracks.count - 1 {
                return PinnedSpot(track: i, trackID: track.ratingKey, seconds: max(0, min(seconds - offset, len)))
            }
            offset += len
        }
        return nil
    }
    static func chapterName(at seconds: Double, in chapters: [(title: String, start: Double)]) -> String? {
        chapters.last { $0.start <= seconds + 0.5 }?.title
    }
    static func ago(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: Date())
    }
}

@MainActor final class BookText {
    static let shared = BookText()
    private static var checking: Set<URL> = []   // PDFs being looked at for text
    private var cache: [String: (key: String, index: BookTextIndex)] = [:]
    private var building: [String: Task<BookTextIndex?, Never>] = [:]

    // Whether there's text to work from, without opening all of it.
    static func available(for id: String) -> Bool {
        if let url = EbookLibrary.shared.url(for: id) {
            if url.pathExtension.lowercased() != "pdf" { return true }
            switch PDFText.knownHasText(url) {
            case .some(true): return true
            case .some(false): break
            case .none:
                // Look in the background. Until then, assume there's text: a search of a picture PDF just finds none.
                if checking.insert(url).inserted {
                    Task {
                        _ = await Task.detached(priority: .utility) { PDFText.hasText(url) }.value
                        checking.remove(url)
                    }
                }
                return true
            }
        }
        return LiveText.hasSaved(id)
    }

    // The book's sentences with their times. `tracks` are the book's files, which an ebook needs to place its text in the audio.
    func index(for book: Item, tracks: [Item]) async -> BookTextIndex? {
        let duration = BookClock.duration(tracks)
        var ebook = EbookLibrary.shared.url(for: book.id)
        if let url = ebook, url.pathExtension.lowercased() == "pdf" {
            if await Task.detached(priority: .userInitiated, operation: { PDFText.hasText(url) }).value == false { ebook = nil }
        }
        if let url = ebook {
            let transcript = url.pathExtension.lowercased() == "taleholdtranscript"
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let marks = Prefs.d.data(forKey: Scope.key("readAlongAnchors"))?.count ?? 0
            let leads = (Prefs.d.dictionary(forKey: Scope.key("readAlongLead")) ?? [:]).count
            let key = "\(url.lastPathComponent)-\(modified)-\(Int(duration))-\(marks)-\(leads)-\(LiveText.savedStamp(book.id))"
            if let c = cache[book.id], c.key == key { return c.index }
            if let running = building[book.id + key] { return await running.value }
            let task = Task { () -> BookTextIndex? in
                transcript ? await self.loadTranscript(url, duration: duration) : await self.loadEbook(url, book: book, tracks: tracks)
            }
            building[book.id + key] = task
            let result = await task.value
            building[book.id + key] = nil
            if let result { cache[book.id] = (key, result) }
            return result
        }
        // No ebook: what live transcription has heard of the book so far.
        let live = LiveText.shared
        let list = live.bookID == book.id ? live.sentences : LiveText.savedSentences(book.id)
        guard !list.isEmpty else { return nil }
        let key = "live-\(list.count)"
        if let c = cache[book.id], c.key == key { return c.index }
        let sentences = await Task.detached(priority: .userInitiated) { Self.make(from: list) }.value
        let result = BookTextIndex(sentences: sentences, exact: true, partial: (list.last?.end ?? 0) < duration * 0.95)
        cache[book.id] = (key, result)
        return result
    }

    private func loadTranscript(_ url: URL, duration: Double) async -> BookTextIndex? {
        let (sentences, last) = await Task.detached(priority: .userInitiated) { () -> ([TextSentence], Double) in
            guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(TranscriptFile.self, from: data) else { return ([], 0) }
            var flat: [TranscriptFile.Sentence] = []
            for chapter in file.chapters {
                for (i, var s) in chapter.sentences.enumerated() { if i == 0 { s.newParagraph = true }; flat.append(s) }
            }
            flat.sort { $0.start < $1.start }
            return (Self.make(from: flat), flat.last?.end ?? 0)
        }.value
        guard !sentences.isEmpty else { return nil }
        return BookTextIndex(sentences: sentences, exact: true, partial: duration > 0 && last < duration * 0.9)
    }

    private func loadEbook(_ url: URL, book: Item, tracks: [Item]) async -> BookTextIndex? {
        guard !tracks.isEmpty else { return nil }
        let opened = await Task.detached(priority: .userInitiated) { BookOpener.open(url) }.value
        guard let epub = opened else { return nil }
        let pages = await Task.detached(priority: .userInitiated) { Self.extract(epub, savedFor: url) }.value
        let along = ReadAlong(source: .epub(epub), bookID: book.id)
        await along.prepare()
        guard along.isReady else { return nil }
        along.rebuild(audio: Transcriber.chapterList(book: book, tracks: tracks), duration: BookClock.duration(tracks), tracks: BookClock.spans(tracks))
        // Going through a whole book happens off the main thread; only the timing lookups need it.
        let docWords = along.docWords, docStart = along.docStart, story = along.storyStart
        let made = await Task.detached(priority: .userInitiated) { () -> ([(TextSentence, Double)], [ReaderSentence], [String]) in
            var list: [(TextSentence, Double)] = []
            var spoken: [ReaderSentence] = []   // the same sentences, for lining up with what has been heard
            var tokens: [String] = []
            var paragraph = 0
            for page in pages where docWords.indices.contains(page.page) {
                let total = page.paragraphs.reduce(0) { $0 + $1.reduce(0) { $0 + $1.words } }
                guard total > 0 else { continue }
                // The page's words as counted here and as the read-along counts them differ a little, so scale one to the other.
                let scale = Double(docWords[page.page]) / Double(total)
                var run = 0
                for p in page.paragraphs {
                    paragraph += 1
                    for s in p {
                        let word = docStart[page.page] + Double(run) * scale
                        run += s.words
                        if word < story { continue }   // the cover and other front matter aren't in the audio
                        let said = HeardAlignment.tokens(s.text)
                        spoken.append(ReaderSentence(id: list.count, text: s.text, word: tokens.count, words: said.count))
                        tokens += said
                        list.append((TextSentence(id: list.count, text: s.text, key: s.key, start: 0, paragraph: paragraph), word))
                    }
                }
            }
            return (list, spoken, tokens)
        }.value
        let (list, spoken, tokens) = made
        guard !list.isEmpty else { return nil }
        let timed = list.map { s, word in
            TextSentence(id: s.id, text: s.text, key: s.key, start: along.seconds(atWord: word), paragraph: s.paragraph)
        }
        let exact = along.exact, id = book.id
        let stampedWords = exact ? [] : LiveText.savedWords(id)
        // Where the audio has been heard, real times replace the estimates.
        let out = await Task.detached(priority: .userInitiated) { () -> [TextSentence] in
            var out = timed
            guard !stampedWords.isEmpty else { return out }
            var alignment = HeardAlignment(book: tokens)
            alignment.listen(stampedWords)
            for mark in alignment.marks(spoken) {
                let s = out[mark.id]
                out[mark.id] = TextSentence(id: s.id, text: s.text, key: s.key, start: mark.start, paragraph: s.paragraph)
            }
            return out
        }.value
        return BookTextIndex(sentences: out, exact: exact, partial: false)
    }

    // MARK: Building sentences

    nonisolated static func make(from list: [TranscriptFile.Sentence]) -> [TextSentence] {
        var out: [TextSentence] = []
        var paragraph = 0
        for (i, s) in list.enumerated() {
            if s.newParagraph && i > 0 { paragraph += 1 }
            out.append(TextSentence(id: out.count, text: s.text, key: TextSearch.norm(s.text), start: s.start, paragraph: paragraph))
        }
        return out
    }

    struct RawSentence: Codable, Sendable { let text, key: String; let words: Int }
    struct PageText: Codable, Sendable { let page: Int; let paragraphs: [[RawSentence]] }

    nonisolated static func extract(_ epub: Epub, savedFor url: URL) -> [PageText] {
        TextCache.value(for: url, kind: "pages") { extract(epub) }
    }
    nonisolated static func extract(_ epub: Epub) -> [PageText] {
        var out: [PageText] = []
        for i in 0..<epub.spine.count {
            guard let html = epub.html(i) else { continue }
            let paragraphs = plainParagraphs(html).map(sentences(in:)).filter { !$0.isEmpty }
            if !paragraphs.isEmpty { out.append(PageText(page: i, paragraphs: paragraphs)) }
        }
        return out
    }
    nonisolated static func sentences(in paragraph: String) -> [RawSentence] {
        var out: [RawSentence] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = paragraph
        tokenizer.enumerateTokens(in: paragraph.startIndex..<paragraph.endIndex) { range, _ in
            let s = paragraph[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if s.contains(where: { $0.isLetter || $0.isNumber }) {
                out.append(RawSentence(text: s, key: TextSearch.norm(s), words: ReadAlong.plainWords(s)))
            }
            return true
        }
        return out
    }
    // A page's text, one paragraph to a line.
    nonisolated static func plainParagraphs(_ html: String) -> [String] {
        var s = html
        for pattern in ["(?is)<(script|style|head)\\b.*?</\\1\\s*>", "(?s)<!--.*?-->"] {
            s = s.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        s = s.replacingOccurrences(of: "(?i)</?(p|div|br|h[1-6]|li|ul|ol|blockquote|tr|table|section|article|pre|hr)\\b[^>]*>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "<[^>]*>", with: "", options: .regularExpression)
        return decode(s).components(separatedBy: "\n")
            .map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .filter { !$0.isEmpty }
    }
    nonisolated static func decode(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].prefix(12).firstIndex(of: ";"),
               let value = entity(String(s[s.index(after: i)..<semi])) {
                out += value
                i = s.index(after: semi)
                continue
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }
    private nonisolated static func entity(_ name: String) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "mdash": return "—"
        case "ndash": return "–"
        case "hellip": return "…"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "ldquo": return "“"
        case "rdquo": return "”"
        default:
            guard name.hasPrefix("#") else { return nil }
            let digits = name.dropFirst()
            let code = digits.hasPrefix("x") || digits.hasPrefix("X") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            return code.flatMap { Unicode.Scalar($0) }.map { String(Character($0)) }
        }
    }

    // MARK: Reading the index

    // The last sentence that has begun by this point of the book.
    nonisolated static func lastIndex(atOrBefore t: Double, in list: [TextSentence]) -> Int? {
        var low = 0, high = list.count - 1, best: Int?
        while low <= high {
            let mid = (low + high) / 2
            if list[mid].start <= t { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        return best
    }

    // The last couple of sentences before this point, for a bookmark. Empty when the text doesn't reach here.
    nonisolated static func words(before t: Double, in list: [TextSentence], count: Int = 2) -> String {
        guard let i = lastIndex(atOrBefore: t, in: list), t - list[i].start <= 90 else { return "" }
        return list[max(0, i - count + 1)...i].map(\.text).joined(separator: " ")
    }

    struct Passage: Identifiable { let id: Int; let text: String; let start: Double }

    // The last few paragraphs before this point, the last of them only as far as it has been said.
    nonisolated static func passage(before t: Double, in list: [TextSentence], paragraphs want: Int = 4,
                                    minWords: Int = 150, maxWords: Int = 450) -> [Passage] {
        guard let last = lastIndex(atOrBefore: t, in: list), t - list[last].start <= 120 else { return [] }
        var groups: [[TextSentence]] = []
        var words = 0
        var i = last
        while i >= 0 {
            let p = list[i].paragraph
            var group: [TextSentence] = []
            while i >= 0, list[i].paragraph == p { group.insert(list[i], at: 0); i -= 1 }
            groups.insert(group, at: 0)
            words += group.reduce(0) { $0 + ReadAlong.plainWords($1.text) }
            if words >= maxWords || (groups.count >= want && words >= minWords) { break }
        }
        return groups.map { Passage(id: $0[0].id, text: $0.map(\.text).joined(separator: " "), start: $0[0].start) }
    }

    // The most recent text before this point, up to a length, for writing a recap from.
    nonisolated static func recent(before t: Double, in list: [TextSentence], maxChars: Int) -> String {
        guard let last = lastIndex(atOrBefore: t, in: list), t - list[last].start <= 120 else { return "" }
        var pieces: [String] = []
        var chars = 0
        var i = last
        while i >= 0, chars < maxChars {
            pieces.insert(list[i].text, at: 0)
            chars += list[i].text.count + 1
            i -= 1
        }
        return pieces.joined(separator: " ")
    }
}

// MARK: - Search

struct TextHit: Identifiable, Sendable { let index: Int; let score: Double; var id: Int { index } }

enum TextSearch {
    nonisolated static func norm(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        var out = ""
        var gap = false
        for ch in folded {
            if ch.isLetter || ch.isNumber { out.append(ch); gap = false }
            else if !gap, !out.isEmpty { out.append(" "); gap = true }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
    private nonisolated static let filler: Set<String> = ["the", "a", "an", "and", "of", "to", "in", "on", "at", "it", "is", "was", "he", "she", "i",
                                                          "you", "that", "this", "with", "for", "as", "but", "his", "her", "had", "have", "not", "be", "by", "or"]

    // A line you half remember: finds the sentence that says it, or the ones that share most of its words.
    nonisolated static func search(_ query: String, in list: [TextSentence], limit: Int = 40) -> [TextHit] {
        let q = norm(query)
        guard q.count >= 3 else { return [] }
        let all = q.split(separator: " ").map(String.init)
        let key = all.filter { !filler.contains($0) }
        let want = key.isEmpty ? all : key
        let first = all.first ?? q
        var hits: [TextHit] = []
        for i in list.indices {
            let one = list[i].key
            let next = i + 1 < list.count ? list[i + 1].key : ""
            var score = 0.0
            if one.contains(q) { score = 100 }
            else if !next.isEmpty, one.contains(first), (one + " " + next).contains(q) { score = 90 }   // said across two sentences
            else {
                let found = want.filter { word in
                    let has: (String) -> Bool = { text in
                        word.count >= 4 ? text.contains(word) : (" " + text + " ").contains(" " + word + " ")   // "walk" finds "walking"
                    }
                    return has(one) || (!next.isEmpty && has(next))
                }.count
                let share = Double(found) / Double(want.count)
                guard found >= min(2, want.count), share >= 0.6 else { continue }
                score = 50 * share + (found == want.count ? 10 : 0)
            }
            hits.append(TextHit(index: i, score: score))
        }
        hits.sort { ($0.score, -$0.index) > ($1.score, -$1.index) }
        var kept: [TextHit] = []
        for h in hits where !kept.contains(where: { abs($0.index - h.index) <= 1 }) {
            kept.append(h)
            if kept.count == limit { break }
        }
        return kept
    }

    // The sentence with the words that were searched for in bold.
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var out = AttributedString(text)
        let words = query.split(whereSeparator: { $0.isWhitespace })
            .map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
            .filter { $0.count >= 3 && !filler.contains($0.lowercased()) }
        for word in words {
            var from = text.startIndex
            while let r = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                if let a = Range(r, in: out) { out[a].inlinePresentationIntent = .stronglyEmphasized; out[a].foregroundColor = .accentColor }
                from = r.upperBound
            }
        }
        return out
    }
}

// MARK: - Recap

// A short summary of what you just heard, written on the phone by Apple's model, when this one has it (iOS 26 with
// Apple Intelligence). It is only given the text up to where you stopped, and no title, so it can't give away more.
@MainActor enum Recap {
    static var cache: [String: String] = [:]
    struct Unavailable: Error {}

    static var available: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *), case .available = SystemLanguageModel.default.availability { return true }
        #endif
        return false
    }

    static func write(from passage: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let instructions = """
            You help someone remember where they were in an audiobook. You are given the passage they heard most recently, and nothing else. \
            Write a short recap of it, three to five sentences, in the past tense. Use only what the passage says. \
            Do not guess what comes next, do not add anything from other parts of the book, and do not use anything you may know about this book. \
            Do not comment on the writing.
            """
            var text = passage
            // The model reads only so much at once, so if it's too much, try again with the most recent half.
            for attempt in 0..<2 {
                do {
                    let session = LanguageModelSession(instructions: instructions)
                    let response = try await session.respond(to: "The passage:\n\n\(text)")
                    return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    if attempt == 1 { throw error }
                    text = String(text.suffix(max(text.count / 2, 400)))
                }
            }
        }
        #endif
        throw Unavailable()
    }
}

// MARK: - Bookmarks with the words

extension Player {
    // Saves the last couple of sentences before this point on a bookmark, once the text is ready.
    func captureQuote(for spot: PinnedSpot) {
        guard let item = book, BookText.available(for: item.id), let seconds = bookSeconds else { return }
        let files = tracks
        Task {
            guard let index = await BookText.shared.index(for: item, tracks: files) else { return }
            let quote = BookText.words(before: seconds, in: index.sentences)
            if !quote.isEmpty { setQuote(quote, on: spot.id) }
        }
    }
    func setQuote(_ quote: String, on spot: UUID) {
        guard let id = bookmarks.first(where: { $0.value.contains { $0.id == spot } })?.key,
              let i = bookmarks[id]?.firstIndex(where: { $0.id == spot }) else { return }
        let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        bookmarks[id]?[i].quote = trimmed.isEmpty ? nil : trimmed
        persistBookData()
    }
}
