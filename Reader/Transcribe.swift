import SwiftUI
import AVFoundation

// Something said, as written text, with the times of some of its words.
struct Utterance {
    var text: String
    var marks: [(Int, Double)]   // a place in the text (in characters) and when it's said, in seconds
    var start, end: Double       // when it begins and ends
}
struct TWord: Codable { var w: String; var s, e: Double }   // a word, and when it starts and ends, in seconds into the book

// A book written out from its audio, with a time for each sentence. Shelf reads it like an ebook.
struct TranscriptFile: Codable {
    struct Sentence: Codable { var text: String; var start, end: Double; var newParagraph: Bool }
    struct Chapter: Codable { var title: String; var sentences: [Sentence] }
    var title: String
    var author: String
    var chapters: [Chapter]

    // As pages, with each sentence marked so the narration can be followed exactly.
    func epub() -> Epub? {
        let files = VirtualFiles()
        var spine: [String] = [], toc: [TocEntry] = [], clips: [Epub.OverlayClip] = []
        var n = 0
        for chapter in chapters where !chapter.sentences.isEmpty {
            let page = spine.count
            let path = "page-\(page).html"
            var html = "<h2>\(BookOpener.escape(chapter.title))</h2><p>"
            for (i, s) in chapter.sentences.enumerated() {
                if s.newParagraph && i > 0 { html += "</p><p>" }
                n += 1
                html += "<span id=\"s\(n)\">\(BookOpener.escape(s.text))</span> "
                clips.append(Epub.OverlayClip(page: page, fragment: "s\(n)", file: "#book", begin: s.start, end: s.end))
            }
            html += "</p>"
            files.files[path] = Data("<!DOCTYPE html><html><head><meta charset=\"utf-8\"><title>\(BookOpener.escape(title))</title></head><body>\(html)</body></html>".utf8)
            spine.append(path)
            toc.append(TocEntry(title: chapter.title, path: path, fragment: nil, level: 0))
        }
        guard !spine.isEmpty else { return nil }
        return Epub(title: title, author: author, files: files, spine: spine, toc: toc, clips: clips)
    }
}

enum Transcription {
    // Words with times, spread through the text between the places whose times are known.
    static func words(from u: Utterance, offset: Double) -> [TWord] {
        let chars = Array(u.text)
        var pieces: [(String, Int, Int)] = []
        var i = 0
        while i < chars.count {
            if chars[i].isWhitespace { i += 1; continue }
            let start = i
            while i < chars.count, !chars[i].isWhitespace { i += 1 }
            pieces.append((String(chars[start..<i]), start, i))
        }
        var points: [(Int, Double)] = [(0, u.start)]
        for m in u.marks.sorted(by: { $0.0 < $1.0 }) where m.0 >= points.last!.0 && m.1 >= points.last!.1 { points.append(m) }
        if u.end >= points.last!.1 { points.append((max(chars.count, points.last!.0), u.end)) }
        func time(_ c: Int) -> Double {
            for k in 1..<points.count where c <= points[k].0 {
                let (c0, t0) = points[k - 1], (c1, t1) = points[k]
                return c1 > c0 ? t0 + (t1 - t0) * Double(c - c0) / Double(c1 - c0) : t0
            }
            return points.last?.1 ?? u.end
        }
        return pieces.map { TWord(w: $0.0, s: offset + time($0.1), e: offset + max(time($0.2), time($0.1))) }
    }

    // Splits the words into sentences, and sentences into paragraphs.
    static func sentences(_ words: [TWord]) -> [TranscriptFile.Sentence] {
        let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "st.", "prof.", "sr.", "jr.", "vs.", "etc.", "no."]
        func endsSentence(_ word: String) -> Bool {
            var t = word
            while let last = t.last, "\"'”’)]".contains(last) { t.removeLast() }
            guard let last = t.last, ".!?…".contains(last) else { return false }
            return !abbreviations.contains(t.lowercased())
        }
        var sentences: [TranscriptFile.Sentence] = []
        var current: [TWord] = []
        var sinceParagraph = 0
        var lastEnd = 0.0
        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let paragraph = sentences.isEmpty || first.s - lastEnd >= 1.2 || sinceParagraph >= 6
            sinceParagraph = paragraph ? 1 : sinceParagraph + 1
            sentences.append(.init(text: current.map(\.w).joined(separator: " "), start: first.s, end: last.e, newParagraph: paragraph))
            lastEnd = last.e; current = []
        }
        for (i, w) in words.enumerated() {
            current.append(w)
            // Without punctuation, a long run or a long pause ends a sentence.
            if endsSentence(w.w) || current.count >= 60 || (i + 1 < words.count ? words[i + 1].s - w.e > 1.5 : true) { flush() }
        }
        flush()
        return sentences
    }

    // Sorts the sentences into chapters, for a transcript kept as a book.
    static func file(title: String, author: String, words: [TWord], chapters: [(title: String, start: Double)]) -> TranscriptFile {
        let marks = chapters.isEmpty ? [("Transcript", 0.0)] : chapters.map { ($0.title, $0.start) }
        var out: [TranscriptFile.Chapter] = marks.map { .init(title: $0.0, sentences: []) }
        var c = 0
        for s in sentences(words) {
            while c + 1 < marks.count, marks[c + 1].1 <= s.start + 0.5 { c += 1 }
            out[c].sentences.append(s)
        }
        return TranscriptFile(title: title, author: author, chapters: out)
    }
}

// Writes the audiobook out as text, a stretch at a time, so it can be stopped and picked up again.
@MainActor @Observable final class Transcriber {
    static let shared = Transcriber()
    private(set) var running = false
    private(set) var bookID: String?
    private(set) var progress = 0.0
    private(set) var status: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var useSoFar = false

    private struct Working: Codable { var windows: Int; var done: Int; var words: [TWord] }
    private func workingFile(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "transcribing/" + (Scope.server + "-" + id).filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json")
    }

    func start(book: Item, tracks: [Item], locale: Locale) {
        guard !running else { return }
        guard tracks.allSatisfy({ Downloads.local(book.id, $0) != nil }) else { status = "Download the book first, so Shelf can listen to it without using data."; bookID = book.id; return }
        running = true; bookID = book.id; progress = 0; status = nil; useSoFar = false
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { await run(book: book, tracks: tracks, locale: locale) }
    }
    func stop(useSoFar: Bool) { self.useSoFar = useSoFar; task?.cancel() }

    private func run(book: Item, tracks: [Item], locale: Locale) async {
        defer { running = false; UIApplication.shared.isIdleTimerDisabled = false }
        // The newer recognizer takes long stretches. The older one is best with about a minute at a time.
        let modern = await ModernSpeech.available(for: locale)
        if !modern {
            guard await Hearing.authorized() else { status = "Allow Speech Recognition for Shelf in iOS Settings to use this."; return }
        }
        let window = modern ? 1200.0 : 55.0
        var plan: [(track: Int, from: Double, length: Double, bookStart: Double)] = []
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            let length = Double(track.duration ?? 0) / 1000
            var from = 0.0
            while from < length - 1 { plan.append((i, from, min(window, length - from), offset + from)); from += window }
            offset += length
        }
        guard !plan.isEmpty else { status = "This book has no audio to listen to."; return }

        let url = workingFile(book.id)
        var work = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Working.self, from: $0) }
        if work?.windows != plan.count { work = Working(windows: plan.count, done: 0, words: []) }
        var state = work!
        func save() {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(state).write(to: url, options: .atomic)
        }
        var failures = 0
        while state.done < plan.count, !Task.isCancelled {
            let w = plan[state.done]
            progress = Double(state.done) / Double(plan.count)
            guard let source = Downloads.local(book.id, tracks[w.track]), let clip = await Hearing.clip(source, from: w.from, length: w.length) else {
                failures += 1
                if failures > 3 { status = "Couldn’t read the audio files."; save(); return }
                state.done += 1; continue
            }
            var utterances: [Utterance]?
            if modern { utterances = try? await ModernSpeech.transcribe(clip, locale: locale) }
            else if let u = await Hearing.utterance(clip, locale: locale, length: w.length) { utterances = [u] }
            try? FileManager.default.removeItem(at: clip)
            if let utterances {
                for u in utterances { state.words += Transcription.words(from: u, offset: w.bookStart) }
            } else if state.done == 0 {
                status = "This iPhone can’t recognize that language without the internet."; return
            }
            state.done += 1
            if modern || state.done % 5 == 0 { save() }
        }
        save()
        if Task.isCancelled && !useSoFar { status = "Stopped. Start again to carry on from here."; return }
        guard state.words.count >= 50 else { status = "Couldn’t hear enough speech to write out."; return }
        progress = 1
        let chapters = Self.chapterList(book: book, tracks: tracks)
        let file = Transcription.file(title: book.title, author: book.author, words: state.words, chapters: chapters)
        guard let data = try? JSONEncoder().encode(file) else { return }
        let out = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".shelftranscript")
        do {
            try data.write(to: out)
            defer { try? FileManager.default.removeItem(at: out) }
            try EbookLibrary.shared.add(downloaded: out, for: book)
            try? FileManager.default.removeItem(at: url)
            status = Task.isCancelled ? "Made a text version of what was done so far." : "Done. Open Read along to follow the text."
        } catch { status = error.localizedDescription }
    }

    // Chapter names and starts across the whole book, from what the audiobook says about itself.
    static func chapterList(book: Item, tracks: [Item]) -> [(title: String, start: Double)] {
        let known = ChapterStore.load(book.id)
        var out: [(title: String, start: Double)] = []
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            if let list = known[track.id], list.count > 1 {
                for c in list { out.append((c.title.isEmpty ? "Chapter \(out.count + 1)" : c.title, offset + c.start)) }
            } else { out.append((book.folder == nil ? track.label(i + 1) : track.title, offset)) }
            offset += Double(track.duration ?? 0) / 1000
        }
        return out
    }
}

// In the ebook setup: write the audiobook out as text, when there's no ebook to be had.
struct TranscribeSection: View {
    let book: Item
    let locale: Locale
    @Environment(Downloads.self) private var downloads
    @State private var showLive = false
    private let job = Transcriber.shared

    var body: some View {
        let tracks = downloads.saved[book.id]?.tracks
        let mine = job.bookID == book.id
        Section {
            if job.running && mine {
                ProgressView(value: job.progress)
                Text("\(Int(job.progress * 100))%. Keep Shelf open, and ideally plugged in.").font(.footnote).foregroundStyle(.secondary)
                Button("Stop and use what’s done") { job.stop(useSoFar: true) }
                Button("Stop", role: .destructive) { job.stop(useSoFar: false) }
            } else {
                Button { if let tracks { job.start(book: book, tracks: tracks, locale: locale) } } label: {
                    Label("Write out the audiobook as text", systemImage: "text.bubble")
                }.disabled(job.running || tracks == nil)
            }
            if mine, let status = job.status { Text(status).font(.footnote).foregroundStyle(.secondary) }
            Button { showLive = true } label: { Label("Follow along with live text", systemImage: "text.word.spacing") }
                .disabled(job.running)
        } header: { Text("No ebook? Make one") } footer: {
            Text(tracks == nil ? "Download the book first. Shelf listens to the files on this iPhone."
                 : "Shelf listens to the audiobook on this iPhone, with Apple’s speech recognition, and writes it out. Each sentence is timed, so the text follows the narration exactly. It takes a while for a long book, and names and unusual words may be misspelled.")
            + Text(" Live text needs no download. It writes out the next few minutes as you listen, and streams that stretch a second time.")
        }
        .fullScreenCover(isPresented: $showLive) { LiveTextView(book: book, locale: locale) }
    }
}
