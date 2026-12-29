import SwiftUI
import AVFoundation

// Something said, as written text, with the times of some of its words.
struct Utterance {
    var text: String
    var marks: [(Int, Double)]   // a place in the text (in characters) and when it's said, in seconds
    var start, end: Double       // when it begins and ends
}
struct TWord: Codable { var w: String; var s, e: Double }   // a word, and when it starts and ends, in seconds into the book

// A book written out from its audio, with a time for each sentence. Talehold reads it like an ebook.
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

struct TranscriptWork: Codable { var windows: Int; var done: Int; var words: [TWord] }

// Writes the audiobook out as text, a stretch at a time, so it can be stopped and picked up again.
@MainActor @Observable final class Transcriber {
    static let shared = Transcriber()
    private(set) var running = false
    private(set) var stopping = false   // told to stop, but the stretch in hand is still finishing
    var active: Bool { running && !stopping }
    private(set) var bookID: String?
    private(set) var progress = 0.0
    private(set) var remaining: TimeInterval?   // an estimate, once there's been time to measure the pace
    private(set) var status: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var work: TranscriptWork?
    @ObservationIgnored private var generation = 0

    static func workingFile(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "transcribing/" + (Scope.server + "-" + id).filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json")
    }
    private static func metaFile(_ id: String) -> URL { workingFile(id).appendingPathExtension("meta") }
    // How far a started job got, from 0 to 1. Nil if none was started.
    static func saved(_ id: String) -> Double? {
        guard let data = try? Data(contentsOf: metaFile(id)), let m = try? JSONDecoder().decode([Int].self, from: data), m.count == 2, m[1] > 0 else { return nil }
        return Double(m[0]) / Double(m[1])
    }
    static func discard(_ id: String) {
        try? FileManager.default.removeItem(at: workingFile(id))
        try? FileManager.default.removeItem(at: metaFile(id))
    }

    func start(book: Item, tracks: [Item], locale: Locale) {
        // Stopped but not finished stopping: carry straight on with the same run.
        if running && stopping && bookID == book.id { stopping = false; status = nil; UIApplication.shared.isIdleTimerDisabled = true; return }
        guard !active else { return }
        guard tracks.allSatisfy({ Downloads.local(book.id, $0) != nil }) else { status = "Download the book first, so Talehold can listen to it without using data."; bookID = book.id; return }
        let previous = task
        previous?.cancel()
        generation += 1
        let mine = generation
        running = true; stopping = false; work = nil; bookID = book.id; progress = 0; remaining = nil; status = nil
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            await previous?.value   // one recognizer at a time
            await run(book: book, tracks: tracks, locale: locale, mine: mine)
        }
    }
    // Takes effect on screen at once. The stretch being listened to finishes in the background and is kept.
    func stop(book: Item, tracks: [Item], useSoFar: Bool) {
        guard active else { return }
        stopping = true; remaining = nil
        UIApplication.shared.isIdleTimerDisabled = false
        persist(book.id)
        status = useSoFar ? finish(book: book, tracks: tracks, words: work?.words ?? [], complete: false)
                          : "Stopped. You can carry on from here later, or delete what was done."
    }
    // Stops for good, before the progress is deleted.
    func abandon(_ id: String) {
        if bookID == id { task?.cancel(); generation += 1; running = false; stopping = false; work = nil; status = nil }
        Self.discard(id)
    }
    private func persist(_ id: String) {
        guard let work else { return }
        let url = Self.workingFile(id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(work).write(to: url, options: .atomic)
        try? JSONEncoder().encode([work.done, work.windows]).write(to: Self.metaFile(id), options: .atomic)
    }

    // Makes text from a job that was stopped part of the way.
    func buildFromSaved(book: Item, tracks: [Item]) {
        guard !active, let data = try? Data(contentsOf: Self.workingFile(book.id)),
              let work = try? JSONDecoder().decode(TranscriptWork.self, from: data) else { return }
        bookID = book.id
        status = finish(book: book, tracks: tracks, words: work.words, complete: work.done >= work.windows)
    }

    private func run(book: Item, tracks: [Item], locale: Locale, mine: Int) async {
        // A run that's been replaced or abandoned leaves everything alone.
        var current: Bool { mine == generation && !Task.isCancelled }
        guard current else { return }
        defer { if mine == generation { running = false; stopping = false; work = nil; remaining = nil; UIApplication.shared.isIdleTimerDisabled = false } }
        // The newer recognizer takes long stretches. The older one is best with about a minute at a time.
        let modern = await ModernSpeech.available(for: locale)
        if !modern {
            guard await Hearing.authorized() else { status = "Allow Speech Recognition for Talehold in iOS Settings to use this."; return }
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

        let url = Self.workingFile(book.id)
        var state = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TranscriptWork.self, from: $0) } ?? TranscriptWork(windows: plan.count, done: 0, words: [])
        if state.windows != plan.count { state = TranscriptWork(windows: plan.count, done: 0, words: []) }
        work = state
        // The time left comes from how fast the audio has been getting through, so it settles as it goes.
        let totalAudio = plan.reduce(0.0) { $0 + $1.length }
        var doneAudio = plan.prefix(state.done).reduce(0.0) { $0 + $1.length }
        let startAudio = doneAudio, startedAt = Date()
        var failures = 0
        while state.done < plan.count, current, !stopping {
            let w = plan[state.done]
            progress = Double(state.done) / Double(plan.count)
            var piece: URL?
            if let source = Downloads.local(book.id, tracks[w.track]) { piece = await Hearing.clip(source, from: w.from, length: w.length) }
            guard let clip = piece else {
                guard current else { return }
                failures += 1
                if failures > 3 { status = "Couldn’t read the audio files."; persist(book.id); return }
                state.done += 1; work = state; continue
            }
            var utterances: [Utterance]?
            if modern { utterances = try? await ModernSpeech.transcribe(clip, locale: locale) }
            else if let u = await Hearing.utterance(clip, locale: locale, length: w.length) { utterances = [u] }
            try? FileManager.default.removeItem(at: clip)
            guard current else { return }
            if let utterances {
                for u in utterances { state.words += Transcription.words(from: u, offset: w.bookStart) }
            } else if state.done == 0 {
                status = "This iPhone can’t recognize that language without the internet."; return
            }
            state.done += 1
            doneAudio += w.length
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed > 10, doneAudio - startAudio > 30 { remaining = max(totalAudio - doneAudio, 0) / ((doneAudio - startAudio) / elapsed) }
            work = state
            if modern || stopping || state.done % 5 == 0 { persist(book.id) }
        }
        guard current else { return }
        persist(book.id)
        let complete = state.done >= plan.count
        if stopping && !complete { return }   // the screen already says so
        guard state.words.count >= 50 else { status = "Couldn’t hear enough speech to write out."; return }
        progress = 1
        status = finish(book: book, tracks: tracks, words: state.words, complete: complete)
    }

    // Turns the words into the book's text, and links it to the book. Returns what to tell the person.
    private func finish(book: Item, tracks: [Item], words: [TWord], complete: Bool) -> String {
        guard words.count >= 50 else { return "Not enough has been written out yet." }
        let file = Transcription.file(title: book.title, author: book.author, words: words, chapters: Self.chapterList(book: book, tracks: tracks))
        guard let data = try? JSONEncoder().encode(file) else { return "Couldn’t save the text." }
        let out = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".taleholdtranscript")
        do {
            try data.write(to: out)
            defer { try? FileManager.default.removeItem(at: out) }
            try EbookLibrary.shared.add(downloaded: out, for: book)
            if complete { Self.discard(book.id) }
            return complete ? "Done. Open Read along to follow the text." : "Made text from the part that was done. Carry on later to add the rest."
        } catch { Log.error(.reader, "Saving transcribed text failed: \(Log.describe(error))"); return error.localizedDescription }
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

// In the ebook setup: make text from the audiobook, when there's no ebook to be had.
struct TranscribeSection: View {
    let book: Item
    let locale: Locale
    @Binding var showLive: Bool
    @Environment(Downloads.self) private var downloads
    @State private var refresh = 0   // nudged after deleting, since the files aren't observed
    private let job = Transcriber.shared
    private let live = LiveText.shared
    private let library = EbookLibrary.shared

    private var timeLeft: String {
        guard let r = job.remaining else { return "Working out the time left…" }
        if r < 60 { return "Less than a minute left" }
        return "About " + Duration.seconds(r).formatted(.units(allowed: [.hours, .minutes], width: .wide)) + " left"
    }

    var body: some View {
        let tracks = downloads.saved[book.id]?.tracks
        let mine = job.bookID == book.id
        let started = Transcriber.saved(book.id)
        let generated = library.url(for: book.id)?.pathExtension == "taleholdtranscript"
        let hasLive = LiveText.hasSaved(book.id)
        let _ = refresh
        Section {
            if job.active && mine {
                ProgressView(value: job.progress)
                Text("\(Int(job.progress * 100))% done. \(timeLeft). Keep Talehold open, and ideally plugged in.").font(.footnote).foregroundStyle(.secondary)
                Button("Stop and make text from what’s done") { if let tracks { job.stop(book: book, tracks: tracks, useSoFar: true) } }
                Button("Stop", role: .destructive) { if let tracks { job.stop(book: book, tracks: tracks, useSoFar: false) } }
            } else if let started {
                Text("Preprocessing is \(Int(started * 100))% done.").font(.footnote).foregroundStyle(.secondary)
                Button { if let tracks { job.start(book: book, tracks: tracks, locale: locale) } } label: { Label("Carry on preprocessing", systemImage: "play.circle") }
                    .disabled(tracks == nil || job.active)
                Button { if let tracks { job.buildFromSaved(book: book, tracks: tracks); refresh += 1 } } label: { Label("Make text from what’s done", systemImage: "doc.text") }
                    .disabled(tracks == nil || job.active)
                Button("Delete the progress", role: .destructive) { job.abandon(book.id); refresh += 1 }
            } else {
                Button { if let tracks { job.start(book: book, tracks: tracks, locale: locale) } } label: { Label("Preprocess the full book", systemImage: "gearshape.2") }
                    .disabled(job.active || tracks == nil)
            }
            if mine, let status = job.status { Text(status).font(.footnote).foregroundStyle(.secondary) }

            Button { showLive = true } label: { Label("Live text as I listen", systemImage: "text.word.spacing") }.disabled(job.active)
            if hasLive { Button("Clear the live text", role: .destructive) { live.clear(book); LiveText.setPreferred(false, book.id); refresh += 1 } }
            if generated { Button("Delete the generated text", role: .destructive) { library.remove(book.id); refresh += 1 } }
        } header: { Text("No ebook? Make text from the audio") } footer: {
            Text(tracks == nil
                 ? "Live text writes out the next few minutes as you listen, from the stream, and needs no download. Preprocessing the whole book needs it downloaded first."
                 : "Preprocess the full book: Talehold listens to the whole downloaded book now, and writes it out with every sentence timed, so you can read along later. Live text: Talehold writes out just the next few minutes as you listen. Both use the downloaded files. Names and unusual words may be misspelled.")
        }
    }
}
