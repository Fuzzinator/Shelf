import SwiftUI
import Speech
import AVFoundation

struct HeardWord { let word: String; let time: Double }   // a word the recognizer heard, in lowercase letters and digits, and when

// Listens to a few seconds of the audiobook, on the phone, to find where it is in the text.
enum Hearing {
    static func authorized() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined: return await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
        default: return false
        }
    }
    // A language code like "en" becomes a locale the recognizer supports, like en-US.
    static func locale(for code: String?) -> Locale {
        let supported = SFSpeechRecognizer.supportedLocales()
        guard let code, !code.isEmpty else { return Locale.current }
        let region = Locale.current.region?.identifier
        let matches = supported.filter { $0.language.languageCode?.identifier == code }
        return matches.first { $0.region?.identifier == region } ?? matches.first ?? Locale.current
    }
    // A short stretch of the audio, as a file of its own.
    static func clip(_ source: URL, from start: Double, length: Double) async -> URL? {
        // Exact timing matters here: without it, a variable-bitrate MP3 can be cut seconds away from where asked.
        let asset = AVURLAsset(url: source, options: source.isFileURL ? [AVURLAssetPreferPreciseDurationAndTimingKey: true] : nil)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        let out = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
        export.outputURL = out
        export.outputFileType = .m4a
        export.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in export.exportAsynchronously { c.resume() } }
        guard export.status == .completed else { try? FileManager.default.removeItem(at: out); return nil }
        return out
    }
    private final class Job { var task: SFSpeechRecognitionTask?; var finished = false }
    // What the recognizer made of a file, or nil when this phone can't recognize that language without the internet.
    static func recognize(_ file: URL, locale: Locale) async -> SFTranscription? {
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else { return nil }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let job = Job()
        return await withCheckedContinuation { (cont: CheckedContinuation<SFTranscription?, Never>) in
            job.task = recognizer.recognitionTask(with: request) { result, error in
                guard !job.finished else { return }
                if let result, result.isFinal { job.finished = true; cont.resume(returning: result.bestTranscription) }
                else if error != nil { job.finished = true; cont.resume(returning: nil) }
            }
        }
    }
    static func transcribe(_ file: URL, locale: Locale) async -> [HeardWord]? {
        guard let transcription = await recognize(file, locale: locale) else { return nil }
        return transcription.segments.compactMap { segment in
            let word = segment.substring.lowercased().filter { $0.isLetter || $0.isNumber }
            return word.isEmpty ? nil : HeardWord(word: word, time: segment.timestamp)
        }
    }
    // The same, as written text with the times of its words, for making a transcript.
    static func utterance(_ file: URL, locale: Locale, length: Double) async -> Utterance? {
        guard let t = await recognize(file, locale: locale) else { return nil }
        let text = t.formattedString
        var marks: [(Int, Double)] = []
        var cursor = text.startIndex
        for segment in t.segments {
            guard let r = text.range(of: segment.substring, options: .caseInsensitive, range: cursor..<text.endIndex) else { continue }
            marks.append((text.distance(from: text.startIndex, to: r.lowerBound), segment.timestamp))
            marks.append((text.distance(from: text.startIndex, to: r.upperBound), segment.timestamp + segment.duration))
            cursor = r.upperBound
        }
        return Utterance(text: text, marks: marks, start: 0, end: length)
    }
}

@MainActor @Observable final class SpeechSync {
    enum Outcome { case synced(Int), noSpeech, noMatch, needsPermission, unavailable, noAudio }
    private(set) var busy = false
    private(set) var progress: Double?     // while the whole book is being scanned
    private(set) var status: String?
    @ObservationIgnored private var lastAuto = Date.distantPast
    @ObservationIgnored private var scan: Task<Void, Never>?

    private func say(_ text: String?) {
        status = text
        guard text != nil else { return }
        Task { try? await Task.sleep(for: .seconds(7)); if status == text { status = nil } }
    }
    private func message(_ o: Outcome) -> String {
        switch o {
        case .synced(let n): return n > 1 ? "Synced to the narration." : "Synced."
        case .noSpeech: return "Couldn’t hear enough speech just now. Try again while it’s being read."
        case .noMatch: return "Couldn’t find those words in the text. This may be a different edition, or text the narrator skips."
        case .needsPermission: return "Allow Speech Recognition for Talehold in iOS Settings to use this."
        case .unavailable: return "This iPhone can’t recognize that language without the internet."
        case .noAudio: return "Couldn’t get the audio for this part of the book."
        }
    }

    // One listen, starting at this many seconds into the book.
    private func listen(book: Item, player: Player, along: ReadAlong, locale: Locale, start: Double, window: Int) async -> Outcome {
        guard await Hearing.authorized() else { return .needsPermission }
        guard let spot = player.trackTime(atBookSeconds: start), let source = player.clipSource(spot.index) else { return .noAudio }
        let fileLength = Double(player.tracks[spot.index].duration ?? 0) / 1000
        // Within one file, and about 25 seconds.
        let from = min(spot.time, max(fileLength - 25, 0)), length = min(25, fileLength - from)
        guard length > 8, let file = await Hearing.clip(source, from: from, length: length) else { return .noAudio }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let heard = await Hearing.transcribe(file, locale: locale) else { return .unavailable }
        guard heard.count >= 8 else { return .noSpeech }

        let clipStart = start - spot.time + from   // seconds into the book where the clip begins
        let guess = along.word(at: clipStart + length / 2)
        for span in [window, window * 4] {
            let text = await along.textWords(from: guess - Double(span), to: guess + Double(span))
            guard let pairs = ReadAlong.align(heard: heard.map(\.word), text: text.tokens), !pairs.isEmpty else { continue }
            let picks = Set([0, pairs.count / 2, pairs.count - 1]).sorted().map { pairs[$0] }
            let added = along.addHeard(picks.map { (t: clipStart + heard[$0.h].time, w: text.start + Double($0.t)) })
            return added > 0 ? .synced(added) : .noMatch
        }
        return .noMatch
    }

    func syncNow(book: Item, player: Player, along: ReadAlong, locale: Locale) async {
        guard !busy else { return }
        guard let now = player.bookSeconds else { say("Start the audiobook first."); return }
        busy = true; defer { busy = false }
        // Listening to a bit just played, which is certain to be there.
        say(message(await listen(book: book, player: player, along: along, locale: locale, start: max(now - 22, 0), window: 6000)))
    }

    // Listens near the start of the first few files and chapters for the opening words of the text,
    // and works out how much introduction comes before them.
    func findStart(book: Item, player: Player, along: ReadAlong, locale: Locale) async {
        guard !busy else { return }
        guard player.book?.id == book.id else { say("Start the audiobook first."); return }
        guard await Hearing.authorized() else { say(message(.needsPermission)); return }
        busy = true; defer { busy = false }
        say("Listening for where the book starts…")
        let early = ([0] + player.audioChapters().map(\.start)).filter { $0 < 1200 }
        let starts = Array(Set(early)).sorted().prefix(6)
        let story = along.storyStart
        for start in starts {
            guard let spot = player.trackTime(atBookSeconds: start + 0.1), let source = player.clipSource(spot.index) else { continue }
            if !source.isFileURL && Net.shared.expensive { say("Download the book, or try again on Wi-Fi."); return }
            let length = min(45, Double(player.tracks[spot.index].duration ?? 0) / 1000 - spot.time)
            guard length > 8, let file = await Hearing.clip(source, from: spot.time, length: length) else { continue }
            let heard = await Hearing.transcribe(file, locale: locale)
            try? FileManager.default.removeItem(at: file)
            guard let heard else { say(message(.unavailable)); return }
            let text = await along.textWords(from: story - 300, to: story + 3000)
            guard let first = ReadAlong.align(heard: heard.map(\.word), text: text.tokens)?.first else { continue }
            let at = start + heard[first.h].time, word = text.start + Double(first.t)

            along.setLead(0)
            along.rebuild(audio: player.audioChapters(), duration: player.bookDuration, tracks: player.trackSpans())
            var lead: Double
            if along.exact { lead = at - along.seconds(atWord: word) }
            else {
                // Back from what was heard to the first word, at the book's average pace.
                lead = at - max(word - story, 0) * player.bookDuration / max(along.total, 1)
                if let near = starts.first(where: { abs($0 - lead) < 30 }) { lead = near }
                lead = max(lead, 0)
            }
            along.setLead(abs(lead) < 1.5 ? 0 : lead)
            along.rebuild(audio: player.audioChapters(), duration: player.bookDuration, tracks: player.trackSpans())
            if !along.exact { along.addHeard([(t: at, w: word)]) }
            say(along.lead == 0 ? "The text starts with the audio." : "Found it: the text starts \(Self.clock(along.lead)) in.")
            return
        }
        say("Couldn’t find the opening words. Play to where the book begins and use “The book starts here”.")
    }
    static func clock(_ seconds: Double) -> String {
        let s = Int(abs(seconds).rounded())
        return (seconds < 0 ? "-" : "") + String(format: "%d:%02d", s / 60, s % 60)
    }

    // Every couple of minutes while reading along, once Speech Recognition has been allowed.
    func auto(book: Item, player: Player, along: ReadAlong, locale: Locale) async {
        guard Prefs.d.object(forKey: "readAlongAuto") as? Bool ?? true, player.playing, !busy,
              SFSpeechRecognizer.authorizationStatus() == .authorized,
              Date().timeIntervalSince(lastAuto) > 150, let now = player.bookSeconds else { return }
        // Listening to a download costs no data. Streaming a clip does, so not on mobile data.
        let onDevice = player.clipSource(player.index)?.isFileURL ?? false
        guard onDevice || !Net.shared.expensive else { return }
        lastAuto = Date()
        busy = true; defer { busy = false }
        _ = await listen(book: book, player: player, along: along, locale: locale, start: max(now - 22, 0), window: 6000)
    }

    // Listens at regular points through a downloaded book, so the whole thing lines up.
    func scanBook(book: Item, player: Player, along: ReadAlong, locale: Locale) {
        guard !busy else { return }
        guard player.book?.id == book.id else { say("Start the audiobook first, so Talehold knows its files."); return }
        guard player.tracks.allSatisfy({ Downloads.local(book.id, $0) != nil }) else { say("Download the book first, so Talehold can listen without using data."); return }
        busy = true; progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        scan = Task {
            let total = player.bookDuration
            var matched = 0, tried = 0, t = 40.0
            while t < total - 60, !Task.isCancelled {
                tried += 1
                if case .synced = await listen(book: book, player: player, along: along, locale: locale, start: t, window: 6000) { matched += 1 }
                else if tried == 1, matched == 0 { // the first listen shows whether this is going to work at all
                    let again = await listen(book: book, player: player, along: along, locale: locale, start: t + 300, window: 6000)
                    if case .synced = again { matched += 1 }
                    else if case .needsPermission = again { say(message(again)); break }
                    else if case .unavailable = again { say(message(again)); break }
                }
                progress = min(t / total, 1)
                t += 150
            }
            UIApplication.shared.isIdleTimerDisabled = false
            busy = false; progress = nil
            if !Task.isCancelled { say(matched > 0 ? "Done. Matched \(matched) of \(tried) spots through the book." : "Couldn’t match the narration to the text. This may be a different edition.") }
        }
    }
    func stopScan() { scan?.cancel(); scan = nil }
}

// Settings for listening to the narration, shown in the reading settings.
struct SyncSection: View {
    let book: Item
    let along: ReadAlong?
    let locale: Locale
    let sync: SpeechSync
    var exact = false   // a narrated book already follows the audio exactly, so only the introduction applies
    @Environment(Player.self) private var player
    @AppStorage("readAlongAuto") private var auto = true
    private var listening: Bool { player.book?.id == book.id }
    @State private var changed = 0   // ReadAlong isn't observed, so this redraws the start time

    var body: some View {
        if let along {
            Section {
                let _ = changed
                LabeledContent("Text starts at", value: SpeechSync.clock(along.introEnd) + (along.lead == 0 && along.autoLead > 0 ? " (automatic)" : ""))
                Menu {
                    let spans = player.trackSpans()
                    ForEach(Array(player.tracks.enumerated()), id: \.offset) { i, track in
                        Button("File \(i + 1): \(player.book?.folder == nil ? track.label(i + 1) : track.title)") {
                            along.setLead(spans[i].start); changed += 1
                        }
                    }
                } label: { Label("Book starts at the beginning of a file…", systemImage: "list.number") }
                    .disabled(!listening || player.tracks.count < 2)
                Button("Find where the book starts", systemImage: "ear") {
                    Task { await sync.findStart(book: book, player: player, along: along, locale: locale); changed += 1 }
                }.disabled(sync.busy || !listening)
                Button("The book starts here", systemImage: "flag") {
                    along.setLead(max((player.liveBookSeconds ?? 0) - 1, 0)); changed += 1
                }.disabled(sync.busy || !listening)
                Stepper("Nudge by 2 seconds") { along.setLead(along.lead + 2); changed += 1 } onDecrement: { along.setLead(along.lead - 2); changed += 1 }
                if along.lead != 0 { Button("Reset", role: .destructive) { along.setLead(0); changed += 1 } }
            } header: { Text("Introduction in the audio") } footer: {
                Text("If the audiobook opens with an introduction, set where the book itself begins: let Talehold listen for it, or play to the first words and tap “The book starts here”. Or pick the file where the book begins. Talehold also tries to spot an introduction file by itself. Changing this forgets spots you marked.")
            }
        }
        if !exact {
        Section {
            Toggle("Keep in sync automatically", isOn: $auto)
            if let along {
                Button { Task { await sync.syncNow(book: book, player: player, along: along, locale: locale) } } label: {
                    Label("Sync now", systemImage: "waveform")
                }.disabled(sync.busy || !listening)
                if let progress = sync.progress {
                    ProgressView(value: progress)
                    Button("Stop", role: .destructive) { sync.stopScan() }
                } else {
                    Button { sync.scanBook(book: book, player: player, along: along, locale: locale) } label: {
                        Label("Prepare the whole book", systemImage: "wand.and.stars")
                    }.disabled(sync.busy || !listening)
                }
            }
            if let status = sync.status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Listening to the narration") } footer: {
            Text("Talehold listens to a few seconds of the audiobook, on this iPhone, and finds those words in the text. Automatic sync does it every couple of minutes. “Prepare the whole book” does it all the way through a downloaded book, which takes a while, so keep Talehold open.")
        }
        }
    }
}
