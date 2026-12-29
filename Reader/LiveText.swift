import SwiftUI

// Text of the audiobook, written as it plays. Talehold listens a few minutes ahead of you and keeps what it has heard,
// so it works while streaming, with nothing downloaded, and the text is there already when you get to it.
@MainActor @Observable final class LiveText {
    static let shared = LiveText()
    private(set) var bookID: String?
    private(set) var sentences: [TranscriptFile.Sentence] = []
    private(set) var status: String?
    private(set) var ahead = 0.0              // seconds of text ready beyond where you are
    private(set) var fromDownload: Bool?      // whether the last stretch was read from the downloaded file
    @ObservationIgnored private(set) var words: [TWord] = []
    @ObservationIgnored private var covered: [[Double]] = []   // stretches of the book already heard, as [start, end]
    @ObservationIgnored private var working = false
    @ObservationIgnored private var modern: Bool?
    @ObservationIgnored private var failures = 0

    private struct Saved: Codable { var words: [TWord]; var covered: [[Double]] }
    // Saving a long book's words takes a while, so it happens here, in order.
    private let writer = DispatchQueue(label: "talehold.livetext", qos: .utility)
    private func file(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "live/" + (Scope.server + "-" + id).filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json")
    }

    func open(_ book: Item) {
        guard bookID != book.id else { return }
        bookID = book.id; status = nil; failures = 0; fromDownload = nil
        writer.sync {}   // let a save in progress finish before reading
        let saved = (try? Data(contentsOf: file(book.id))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        words = saved?.words ?? []; covered = saved?.covered ?? []
        rebuild()
    }
    // Throws away what's been written out for a book.
    func clear(_ book: Item) {
        let url = file(book.id)
        writer.sync { try? FileManager.default.removeItem(at: url) }
        if bookID == book.id { words = []; covered = []; failures = 0; rebuild() }
    }
    static func hasSaved(_ id: String) -> Bool { FileManager.default.fileExists(atPath: shared.file(id).path) }
    // What has been written out for a book so far, read from the saved file without opening the live view.
    static func savedSentences(_ id: String) -> [TranscriptFile.Sentence] {
        guard let data = try? Data(contentsOf: shared.file(id)), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return Transcription.sentences(saved.words.sorted { $0.s < $1.s })
    }
    var hasText: Bool { !sentences.isEmpty }
    // When the heard words were last saved, to tell whether they've changed without reading them.
    static func savedStamp(_ id: String) -> Double {
        let values = try? shared.file(id).resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate?.timeIntervalSince1970 ?? 0
    }
    static func savedWords(_ id: String) -> [TWord] {
        guard let data = try? Data(contentsOf: shared.file(id)), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return saved.words.sorted { $0.s < $1.s }
    }

    // Books being read with live text, so "Read along" goes straight back to it.
    static func setPreferred(_ on: Bool, _ id: String) {
        var all = Set(Prefs.d.stringArray(forKey: Scope.key("liveRead")) ?? [])
        if on { all.insert(id) } else { all.remove(id) }
        Prefs.d.set(Array(all), forKey: Scope.key("liveRead"))
    }
    static func preferred(_ id: String) -> Bool {
        if (Prefs.d.stringArray(forKey: Scope.key("liveRead")) ?? []).contains(id) { return true }
        return !EbookLibrary.shared.has(id) && hasSaved(id)   // used before this was remembered
    }

    private func rebuild() { sentences = Transcription.sentences(words) }
    private func markCovered(_ from: Double, _ to: Double) {
        covered.append([from, to])
        covered.sort { $0[0] < $1[0] }
        var merged: [[Double]] = []
        for r in covered {
            if var last = merged.last, r[0] <= last[1] + 0.5 { last[1] = max(last[1], r[1]); merged[merged.count - 1] = last } else { merged.append(r) }
        }
        covered = merged
    }
    private func persist(_ id: String) {
        let url = file(id), saved = Saved(words: words, covered: covered)
        writer.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(saved).write(to: url, options: .atomic)
        }
    }

    // Called every moment or so while the text is open. Does one stretch at a time, when there isn't enough ahead.
    func keepAhead(book: Item, player: Player, locale: Locale) async {
        guard !working, player.book?.id == book.id, let now = player.bookSeconds else { return }
        var t = max(now - 3, 0)
        for r in covered where r[0] <= t && t < r[1] { t = r[1] }
        ahead = max(t - now, 0)
        let want = 240.0
        guard t < now + want, t < player.bookDuration - 1 else { return }

        working = true
        defer { working = false }
        guard let spot = player.trackTime(atBookSeconds: t), let source = player.clipSource(spot.index) else { status = "Can’t reach the audio for this part."; return }
        // The audio is fetched a second time for this, so not over mobile data.
        if !source.isFileURL && (Net.shared.expensive || Mode.lowData) { status = "Paused on mobile data. It carries on over Wi-Fi."; return }
        fromDownload = source.isFileURL
        if modern == nil { modern = await ModernSpeech.available(for: locale) }
        if modern == false, !(await Hearing.authorized()) { status = "Allow Speech Recognition for Talehold in iOS Settings to use this."; return }

        let fileLength = Double(player.tracks[spot.index].duration ?? 0) / 1000
        // A short first stretch, so text turns up quickly. Longer ones once it's ahead.
        let length = min(ahead < 5 ? 30 : (modern == true ? 120 : 55), fileLength - spot.time)
        guard length >= 3 else { markCovered(t, t + max(length, 0) + 1); return }   // the very end of a file
        status = ahead < 5 ? "Listening ahead…" : nil
        guard let clip = await Hearing.clip(source, from: spot.time, length: length) else {
            failures += 1
            if failures >= 3 { markCovered(t, t + length); failures = 0 }   // give this stretch up rather than keep trying
            status = "Couldn’t get that part of the audio."; return
        }
        defer { try? FileManager.default.removeItem(at: clip) }
        var utterances: [Utterance]?
        if modern == true { utterances = try? await ModernSpeech.transcribe(clip, locale: locale) }
        else if let u = await Hearing.utterance(clip, locale: locale, length: length) { utterances = [u] }
        guard let utterances else {
            status = "This iPhone can’t recognize that language without the internet."; return
        }
        // Another book may have been opened while this one was being listened to.
        guard bookID == book.id else { return }
        failures = 0; status = nil
        for u in utterances { words += Transcription.words(from: u, offset: t) }
        words.sort { $0.s < $1.s }
        markCovered(t, t + length)
        persist(book.id)
        ahead = max(t + length - now, 0)
        let all = words
        let built = await Task.detached(priority: .userInitiated) { Transcription.sentences(all) }.value
        if bookID == book.id, words.count == all.count { sentences = built }
    }
}

