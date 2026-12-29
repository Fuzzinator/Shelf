import SwiftUI

// What the progress bar counts, how far to back up when playback picks up again, and landing on the start of a
// sentence. The settings live in Settings › Playback. Everything that shows or moves the playback position goes
// through here, so the player, the lock screen and the Live Activity agree, and CarPlay or Apple Watch can use the
// same calls when they arrive.
extension Player {
    // MARK: Playback time

    // Settings › Playback › Use Chapter Time. Off shows progress through the whole book.
    var usesChapterTime: Bool { Prefs.d.bool(forKey: "chapterTime") }

    // What the progress bar and clocks count right now: the chapter, or the whole book.
    // A book whose files don't say how long they are falls back to chapter time.
    var shownTimes: (elapsed: Double, length: Double) {
        let total = bookDuration
        if !usesChapterTime, total > 0 { return (min(max(bookSeconds ?? time, 0), total), total) }
        let chapter = span, length = max(chapter.end - chapter.start, 0)
        return (min(max(time - chapter.start, 0), length), length)
    }
    // Seconds of the book still to hear, as the recording runs and at your speed.
    var bookLeft: Double { max(bookDuration - (bookSeconds ?? 0), 0) }
    var bookLeftAtSpeed: Double { bookLeft / Double(max(speed, 0.1)) }

    // Moves to a spot on the progress bar, in whichever of the two kinds of time is showing.
    func seekShown(_ seconds: Double) {
        if usesChapterTime || bookDuration <= 0 {
            let chapter = span
            seek(chapter.start + min(max(seconds, 0), max(chapter.end - chapter.start - 1, 0)))
        } else {
            seekBook(seconds)
        }
    }
    // Moves to a number of seconds into the whole book, even when that is in another file.
    func seekBook(_ seconds: Double) {
        guard let spot = trackTime(atBookSeconds: max(seconds, 0)) else { return }
        if spot.index == index { seek(min(spot.time, max(length - 1, 0))) } else { load(spot.index, at: spot.time) }
    }

    // MARK: Automatic rewind

    // How far to back up after being away for this long, when "On Resume" is on.
    static func rewind(afterAway seconds: TimeInterval) -> Double {
        switch seconds {
        case ..<10: return 0           // just a tap on pause
        case ..<60: return 3
        case ..<600: return 10
        case ..<3600: return 20
        case ..<86_400: return 30
        default: return 45
        }
    }

    // Where to pick up from a spot in a file after backing up `back` seconds.
    // `toChapterStart`: when that lands near the beginning of the chapter, start the chapter from its beginning.
    func rewindSpot(from seconds: Double, track: Int, back: Double, toChapterStart: Bool) -> Double {
        guard back > 0 else { return seconds }
        let target = max(seconds - back, 0)
        if toChapterStart {
            let start = chapterStart(track: track, at: seconds)
            if target - start < 10 { return start }
        }
        return snapped(target, inTrack: track)
    }
    private func chapterStart(track: Int, at seconds: Double) -> Double {
        guard tracks.indices.contains(track), let list = chapters[tracks[track].id], list.count > 1 else { return 0 }
        let i = list.lastIndex { $0.start <= seconds + 0.75 } ?? 0
        return i == 0 ? 0 : list[i].start
    }

    // MARK: Snap to Sentences

    // A spot in a file moved to the start of the sentence it falls in, when Snap to Sentences is on and the book's
    // text covers that spot. `after`: the result must be later than this (a skip forward can't land behind you).
    func snapped(_ seconds: Double, inTrack track: Int, after floor: Double? = nil) -> Double {
        guard Prefs.d.bool(forKey: "snapSentences"), let book, tracks.indices.contains(track) else { return seconds }
        let spans = trackSpans()
        let offset = spans[track].start
        guard let start = SentenceSnap.shared.start(near: offset + seconds, in: book, after: floor.map { offset + $0 }) else { return seconds }
        return min(max(start - offset, 0), max(spans[track].length - 1, 0))
    }
}

// Where the sentences of a book begin, from text Talehold has already written out: the whole book if it was
// transcribed, otherwise what live transcription has heard so far. Turning on Snap to Sentences keeps live
// transcription going while a book plays, for books that haven't been transcribed.
@MainActor final class SentenceSnap {
    static let shared = SentenceSnap()
    private var cache: (id: String, url: URL, modified: Date?, sentences: [TranscriptFile.Sentence])?

    private func transcript(_ book: Item) -> URL? {
        guard let url = EbookLibrary.shared.url(for: book.id), url.pathExtension == "taleholdtranscript" else { return nil }
        return url
    }
    func hasTranscript(_ book: Item) -> Bool { transcript(book) != nil }

    private func sentences(for book: Item) -> [TranscriptFile.Sentence] {
        if let url = transcript(book) {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let c = cache, c.id == book.id, c.url == url, c.modified == modified { return c.sentences }
            if let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(TranscriptFile.self, from: data) {
                let all = file.chapters.flatMap(\.sentences).sorted { $0.start < $1.start }
                cache = (book.id, url, modified, all)
                return all
            }
        }
        let live = LiveText.shared
        return live.bookID == book.id ? live.sentences : []
    }

    // The start of the sentence being said at `t` seconds into the book, or of the next one if `t` falls in a pause
    // just before it. nil when the text doesn't reach that far, so the spot is left alone.
    func start(near t: Double, in book: Item, after floor: Double? = nil) -> Double? {
        let list = sentences(for: book)
        guard !list.isEmpty else { return nil }
        var low = 0, high = list.count - 1, i = -1   // i: the last sentence that starts at or before t
        while low <= high {
            let mid = (low + high) / 2
            if list[mid].start <= t { i = mid; low = mid + 1 } else { high = mid - 1 }
        }
        var pick: Int?
        if i >= 0, t <= list[i].end + 0.5, t - list[i].start <= 30 { pick = i }
        else if i + 1 < list.count, list[i + 1].start - t <= 3 { pick = i + 1 }
        guard var p = pick else { return nil }
        if let floor, list[p].start <= floor {
            guard p + 1 < list.count, list[p + 1].start - t <= 15 else { return nil }
            p += 1
        }
        return list[p].start
    }

    // Makes the saved text of a book available as soon as it starts playing.
    func prepare(_ book: Item) {
        guard Prefs.d.bool(forKey: "snapSentences"), !hasTranscript(book) else { return }
        LiveText.shared.open(book)
    }
    // Called a few times a minute while a book plays: writes out the next few minutes, if there's no transcript.
    func keepListening(player: Player) {
        guard Prefs.d.bool(forKey: "snapSentences"), player.playing, let book = player.book, !hasTranscript(book) else { return }
        let live = LiveText.shared
        if live.bookID != book.id { live.open(book) }
        let locale = Hearing.locale(for: BookLanguage.normalize(book.language) ?? Services.store.languages[book.id])
        Task { await live.keepAhead(book: book, player: player, locale: locale) }
    }
}
