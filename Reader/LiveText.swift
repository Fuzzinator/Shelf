import SwiftUI

// Text of the audiobook, written as it plays. Shelf listens a few minutes ahead of you and keeps what it has heard,
// so it works while streaming, with nothing downloaded, and the text is there already when you get to it.
@MainActor @Observable final class LiveText {
    struct Paragraph: Identifiable { let id: Int; let range: Range<Int>; let text: String }   // id is its first sentence

    static let shared = LiveText()
    private(set) var bookID: String?
    private(set) var sentences: [TranscriptFile.Sentence] = []
    private(set) var paragraphs: [Paragraph] = []
    private(set) var status: String?
    private(set) var ahead = 0.0              // seconds of text ready beyond where you are
    private(set) var fromDownload: Bool?      // whether the last stretch was read from the downloaded file
    @ObservationIgnored private var words: [TWord] = []
    @ObservationIgnored private var covered: [[Double]] = []   // stretches of the book already heard, as [start, end]
    @ObservationIgnored private var working = false
    @ObservationIgnored private var modern: Bool?
    @ObservationIgnored private var failures = 0

    private struct Saved: Codable { var words: [TWord]; var covered: [[Double]] }
    private func file(_ id: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "live/" + (Scope.server + "-" + id).filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json")
    }

    func open(_ book: Item) {
        guard bookID != book.id else { return }
        bookID = book.id; status = nil; failures = 0; fromDownload = nil
        let saved = (try? Data(contentsOf: file(book.id))).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        words = saved?.words ?? []; covered = saved?.covered ?? []
        rebuild()
    }
    // Throws away what's been written out for a book.
    func clear(_ book: Item) {
        try? FileManager.default.removeItem(at: file(book.id))
        if bookID == book.id { words = []; covered = []; failures = 0; rebuild() }
    }
    static func hasSaved(_ id: String) -> Bool { FileManager.default.fileExists(atPath: shared.file(id).path) }
    // What has been written out for a book so far, read from the saved file without opening the live view.
    static func savedSentences(_ id: String) -> [TranscriptFile.Sentence] {
        guard let data = try? Data(contentsOf: shared.file(id)), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return Transcription.sentences(saved.words.sorted { $0.s < $1.s })
    }
    var hasText: Bool { !sentences.isEmpty }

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

    private func rebuild() {
        sentences = Transcription.sentences(words)
        var list: [Paragraph] = []
        var start = 0
        for i in 1...max(sentences.count, 1) where i == sentences.count || (i < sentences.count && sentences[i].newParagraph) {
            if i > start { list.append(Paragraph(id: start, range: start..<i, text: sentences[start..<i].map(\.text).joined(separator: " "))) }
            start = i
        }
        paragraphs = list
    }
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
        try? FileManager.default.createDirectory(at: file(id).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Saved(words: words, covered: covered)).write(to: file(id), options: .atomic)
    }

    // The sentence being said at this point of the book, if it's been written out.
    // `lead` moves the mark on slightly early, which reads as on time.
    func sentence(at seconds: Double, lead: Double = 0) -> Int? {
        guard !sentences.isEmpty else { return nil }
        var low = 0, high = sentences.count - 1, best = -1
        while low <= high {
            let mid = (low + high) / 2
            if sentences[mid].start <= seconds + lead { best = mid; low = mid + 1 } else { high = mid - 1 }
        }
        guard best >= 0, seconds <= sentences[best].end + 3 else { return nil }
        // Once the last word is said, go to the next sentence without waiting for its first word.
        if best + 1 < sentences.count, seconds + lead >= sentences[best].end, sentences[best + 1].start - seconds < 1.5 { return best + 1 }
        return best
    }
    func paragraph(containing sentence: Int) -> Int? {
        paragraphs.last { $0.range.lowerBound <= sentence }?.id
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
        if modern == false, !(await Hearing.authorized()) { status = "Allow Speech Recognition for Shelf in iOS Settings to use this."; return }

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
        failures = 0; status = nil
        for u in utterances { words += Transcription.words(from: u, offset: t) }
        words.sort { $0.s < $1.s }
        markCovered(t, t + length)
        rebuild()
        persist(book.id)
        ahead = max(t + length - now, 0)
    }
}

struct LiveTextView: View {
    let book: Item
    let locale: Locale
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @AppStorage("readerSize") private var size = 20.0
    @AppStorage("readerTheme") private var theme = "system"
    @AppStorage("readerFont") private var font = "publisher"
    @State private var following = true
    @State private var current: Int?
    @State private var confirmClear = false
    @AppStorage("liveLead") private var lead = 0.35
    private let live = LiveText.shared
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    private let fetchTick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    private var look: ReaderLook { ReaderLook(size: size, theme: theme, font: font, dark: scheme == .dark) }
    private var listening: Bool { player.book?.id == book.id }
    private var design: Font.Design { font == "sans" ? .default : .serif }
    private var aheadText: String {
        live.ahead >= 60 ? "\(Int(live.ahead / 60)) min" : "\(Int(live.ahead)) sec"
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if live.paragraphs.isEmpty {
                            Text(listening ? "Listening ahead. The text turns up in a moment." : "Start the audiobook, and the text is written out just ahead of where you are.")
                                .foregroundStyle(look.foreground.opacity(0.6)).padding(.top, 40)
                        }
                        ForEach(live.paragraphs) { p in
                            paragraph(p).id(p.id)
                                .onTapGesture { player.jump(toBookSeconds: live.sentences[p.range.lowerBound].start); following = true }
                        }
                    }
                    .font(.system(size: size, design: design))
                    .foregroundStyle(look.foreground)
                    .padding(.horizontal, 22).padding(.vertical, 24)
                }
                .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { _ in following = false })
                .onChange(of: current) { scrollToCurrent(proxy, animated: true) }
                // The button and a tap set following without the sentence changing, so scroll then too.
                .onChange(of: following) { if following { scrollToCurrent(proxy, animated: true) } }
                // The first scroll, once the text has been written out and laid out.
                .onChange(of: live.paragraphs.isEmpty) { scrollToCurrent(proxy, animated: false, after: 0.1) }
                .onAppear { scrollToCurrent(proxy, animated: false, after: 0.1) }
            }
            .background(look.background.ignoresSafeArea())
            .navigationTitle(book.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Larger text", systemImage: "textformat.size.larger") { size = min(size + 2, 34) }
                        Button("Smaller text", systemImage: "textformat.size.smaller") { size = max(size - 2, 14) }
                        Picker("Theme", selection: $theme) {
                            Text("Match system").tag("system"); Text("Light").tag("light"); Text("Sepia").tag("sepia"); Text("Dark").tag("dark")
                        }
                        Picker("Highlight moves", selection: $lead) {
                            Text("Later").tag(0.0); Text("Normal").tag(0.35); Text("Earlier").tag(0.8)
                        }.pickerStyle(.menu)
                        Button("Clear the text", systemImage: "trash", role: .destructive) { confirmClear = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .safeAreaInset(edge: .bottom) { bar }
        }
        .task { live.open(book); LiveText.setPreferred(true, book.id) }
        .onReceive(tick) { _ in
            guard listening else { return }
            current = player.liveBookSeconds.flatMap { live.sentence(at: $0, lead: lead) }
        }
        .onReceive(fetchTick) { _ in
            guard listening else { return }
            Task { await live.keepAhead(book: book, player: player, locale: locale) }
        }
        .confirmationDialog("Clear the text", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear the text", role: .destructive) { live.clear(book) }
        } message: { Text("It will be written out again as you listen.") }
    }

    // Brings the sentence being said to the middle of the screen, when following.
    private func scrollToCurrent(_ proxy: ScrollViewProxy, animated: Bool, after delay: Double = 0) {
        func go() {
            guard following, let c = current ?? player.liveBookSeconds.flatMap({ live.sentence(at: $0, lead: lead) }),
                  let p = live.paragraph(containing: c) else { return }
            if animated { withAnimation { proxy.scrollTo(p, anchor: .center) } } else { proxy.scrollTo(p, anchor: .center) }
        }
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { go() } } else { go() }
    }

    // The sentence being said is marked within its paragraph.
    @ViewBuilder private func paragraph(_ p: LiveText.Paragraph) -> some View {
        if let c = current, p.range.contains(c) {
            let parts = p.range.map { i -> AttributedString in
                var s = AttributedString(live.sentences[i].text + " ")
                if i == c { s.backgroundColor = look.highlight }
                return s
            }
            Text(parts.reduce(AttributedString()) { $0 + $1 })
        } else {
            Text(p.text)
        }
    }

    private var bar: some View {
        VStack(spacing: 4) {
            if let status = live.status { Text(status).font(.caption).foregroundStyle(.secondary) }
            else if listening, live.ahead >= 5 { Text("Text ready for the next \(aheadText)" + (live.fromDownload.map { $0 ? " · from the download" : " · from the stream" } ?? "")).font(.caption).foregroundStyle(.secondary) }
            HStack(spacing: 12) {
                if listening {
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title3).frame(width: 36, height: 36) }
                        .accessibilityLabel(player.playing ? "Pause" : "Play")
                    Text(player.span.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    if !following { Button("Follow audio") { following = true }.buttonStyle(.borderedProminent) }
                } else {
                    Button { Task { try? await Services.start(book) } } label: { Label("Listen to this book", systemImage: "headphones") }.buttonStyle(.bordered)
                    Spacer()
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }
}
