import SwiftUI

// The one reader for live text, generated text and ebooks. With no file, it shows text written as you listen.
// While the audiobook plays, it follows along. Highlight words to mark where the audio is, or to bookmark them.
struct TextReaderView: View {
    let book: Item
    let url: URL?
    var language: Locale? = nil
    var originalPages: (() -> Void)? = nil   // for a PDF
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @AppStorage("readerSize") private var size = 20.0
    @AppStorage("readerTheme") private var theme = "system"
    @AppStorage("readerFont") private var font = "publisher"
    @AppStorage(HighlightTiming.key) private var offset = HighlightTiming.standard

    private enum Kind { case live, transcript, ebook }
    @State private var chapters: [ReaderChapter] = []
    @State private var chapter = 0
    @State private var kind = Kind.live
    @State private var loaded = false
    @State private var failed = false
    @State private var epub: Epub?
    @State private var along: ReadAlong?
    @State private var alignment: HeardAlignment?
    @State private var marks: [SentenceClock.Mark] = []
    @State private var heardCount = -1
    @State private var lastLook: [Double] = []   // what the highlight was last worked out from
    @State private var aligning = false       // matching is running in the background
    @State private var alignmentVersion = 0   // goes up when marked spots or heard text change, so older results are dropped
    @State private var signature = ""
    @State private var current: Int?
    @State private var following = true
    @State private var target: Int?          // a paragraph to scroll to
    @State private var targetY = 0.5
    @State private var scrollRequest = 0
    @State private var visible: Set<Int> = []
    @State private var panel: String?
    @State private var confirmClear = false
    @State private var notice: String?      // what came of the last thing chosen from the text menu
    @State private var finding = false
    @State private var hasPins = false
    private let live = LiveText.shared
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    private let slowTick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var look: ReaderLook { ReaderLook(theme: theme, dark: scheme == .dark) }
    private var listening: Bool { player.book?.id == book.id }
    private var design: Font.Design { font == "sans" ? .default : .serif }
    private var locale: Locale { language ?? Hearing.locale(for: BookLanguage.normalize(book.language) ?? BookLanguage.normalize(epub?.language)) }
    // Whether the text needs times from listening: live text, or an ebook without its own.
    private var needsHearing: Bool { kind == .live || (kind == .ebook && along?.exact != true) }
    private var shown: ReaderChapter? { chapters.indices.contains(chapter) ? chapters[chapter] : nil }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) { page }
                        .font(.system(size: size, design: design))
                        .foregroundStyle(look.foreground)
                        .padding(.horizontal, 22).padding(.vertical, 24)
                        .frame(maxWidth: 700).frame(maxWidth: .infinity)
                }
                .id(chapter)
                .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { _ in following = false })
                .onChange(of: scrollRequest) { scroll(proxy) }
                .onAppear { scroll(proxy) }
            }
            .background(look.background.ignoresSafeArea())
            .navigationTitle(shown.map(\.title).flatMap { $0.isEmpty ? nil : $0 } ?? book.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { savePosition(); dismiss() } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let originalPages {
                        Button { originalPages() } label: { Image(systemName: "doc.richtext") }.accessibilityLabel("Original pages")
                    }
                    if kind != .live {
                        Button { panel = "toc" } label: { Image(systemName: "list.bullet") }.accessibilityLabel("Contents")
                    }
                    Button { panel = "look" } label: { Image(systemName: "textformat.size") }.accessibilityLabel("Reading settings")
                }
            }
            .safeAreaInset(edge: .bottom) { bar }
        }
        .task { await start() }
        .onReceive(tick) { _ in follow() }
        .onReceive(slowTick) { _ in
            guard loaded, listening, needsHearing else { return }
            Task { await live.keepAhead(book: book, player: player, locale: locale) }
        }
        .onDisappear { savePosition() }
        .sheet(isPresented: Binding(get: { panel == "toc" }, set: { if !$0 { panel = nil } })) { contents }
        .sheet(isPresented: Binding(get: { panel == "look" }, set: { if !$0 { panel = nil } })) { settings.presentationDetents([.medium, .large]) }
    }

    // MARK: Page

    @ViewBuilder private var page: some View {
        if failed {
            ContentUnavailableView("Couldn’t open this ebook", systemImage: "book.closed",
                                   description: Text("It may be damaged. Try adding it again."))
        } else if !loaded {
            ProgressView().frame(maxWidth: .infinity)
        } else if let shown {
            if chapter > 0 { Button("Previous chapter") { turn(to: chapter - 1) }.buttonStyle(.bordered).frame(maxWidth: .infinity) }
            if kind == .transcript && !shown.title.isEmpty { Text(shown.title).font(.system(size: size * 1.3, weight: .bold, design: design)) }
            ForEach(shown.paragraphs) { p in
                SelectableParagraph(paragraph: p,
                                    current: p.sentences.contains { $0.id == current } ? current : nil,
                                    size: size, serif: font != "sans", color: look.foreground, highlight: look.highlight,
                                    hereTitle: needsMatching ? "Audiobook is here" : "Play from here",
                                    tap: { play(sentence: $0.id) },
                                    here: { sentence, into, text in
                                        if needsMatching { Task { await audioIsHere(sentence, into: into, selected: text) } }
                                        else { play(sentence: sentence.id) }
                                    },
                                    bookmark: { sentence, into, text in addBookmark(sentence, into: into, quote: text) },
                                    selecting: { following = false })
                    .id(p.id)
                    .onAppear { visible.insert(p.id) }
                    .onDisappear { visible.remove(p.id) }
            }
            if chapter + 1 < chapters.count { Button("Next chapter") { turn(to: chapter + 1) }.buttonStyle(.bordered).frame(maxWidth: .infinity) }
        } else {
            Text(listening ? "Listening ahead. The text turns up in a moment." : "Start the audiobook, and the text is written out just ahead of where you are.")
                .foregroundStyle(look.foreground.opacity(0.6)).padding(.top, 40)
        }
    }

    // MARK: Opening

    private func start() async {
        guard !loaded else { return }
        if font == "serif" { font = "publisher" }   // both are the serif face now
        if let url, url.pathExtension.lowercased() == "taleholdtranscript" {
            kind = .transcript
            let found = await Task.detached(priority: .userInitiated) {
                (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(TranscriptFile.self, from: $0) }
            }.value
            guard let found else { failed = true; return }
            chapters = ReaderDocument.transcript(found)
            marks = chapters.flatMap { $0.paragraphs.flatMap(\.sentences) }
                .compactMap { s in s.start.map { SentenceClock.Mark(id: s.id, start: $0, end: s.end ?? $0) } }
                .sorted { $0.start < $1.start }
        } else if let url {
            kind = .ebook
            let opened = await Task.detached(priority: .userInitiated) { BookOpener.open(url) }.value
            guard let epub = opened else { failed = true; return }
            let along = ReadAlong(source: .epub(epub), bookID: book.id)
            await along.prepare()
            self.epub = epub; self.along = along
            chapters = await ReaderDocument.ebook(epub, url: url, along: along)
            guard !chapters.isEmpty else { failed = true; return }
            let text = chapters
            var built = await Task.detached(priority: .userInitiated) {
                HeardAlignment(book: text.flatMap { $0.paragraphs.flatMap(\.sentences) }.flatMap { HeardAlignment.tokens($0.text) })
            }.value
            built.pins = savedPins()
            hasPins = !built.pins.isEmpty
            alignment = built
            live.open(book)
        } else {
            kind = .live
            live.open(book); LiveText.setPreferred(true, book.id)
        }
        loaded = true
        if kind == .live { refreshTimes() }   // shows what was written before, even with nothing playing
        restorePosition()
    }

    // MARK: Following the narration

    private func follow() {
        guard loaded, listening, let seconds = player.liveBookSeconds else { return }
        // While paused nothing moves, so there's nothing to work out unless something else has changed.
        let look = [seconds, offset, Double(live.words.count), Double(player.tracks.count), Double(player.chapters.count),
                    Double(player.bookDuration), Double(heardCount), Double(alignmentVersion)]
        guard look != lastLook else { return }
        lastLook = look
        refreshTimes()
        let now = SentenceClock.current(at: seconds - offset, in: marks)
        if now != current {
            current = now
            if following { reveal() }
        } else if now == nil, following {
            revealEstimate(seconds)
        }
    }

    // Works the sentence times out again when there's something new to go on.
    private func refreshTimes() {
        switch kind {
        case .transcript: break
        case .live:
            guard live.sentences.count != heardCount else { return }
            heardCount = live.sentences.count
            chapters = ReaderDocument.live(live.sentences)
            marks = live.sentences.enumerated().map { SentenceClock.Mark(id: $0.offset, start: $0.element.start, end: $0.element.end) }
        case .ebook:
            guard let along else { return }
            let sig = "\(player.tracks.count)-\(player.chapters.count)-\(Int(player.bookDuration))"
            let changed = sig != signature
            if changed {
                along.rebuild(audio: player.audioChapters(), duration: player.bookDuration, tracks: player.trackSpans())
                signature = sig
            }
            if along.exact {
                // A narrated ebook carries its own timing.
                guard changed else { return }
                let list = allSentences.map { (id: $0.id, start: along.seconds(atWord: $0.place)) }
                marks = list.indices.map { SentenceClock.Mark(id: list[$0].id, start: list[$0].start,
                                                              end: $0 + 1 < list.count ? list[$0 + 1].start : list[$0].start + 10) }
            } else if !aligning, live.words.count != heardCount, let alignment {
                heardCount = live.words.count
                match(alignment)
            }
        }
    }

    // Matching a long book takes long enough to stutter the page, so it's done off the main thread.
    private func match(_ base: HeardAlignment) {
        aligning = true
        let words = live.words, book = chapters, version = alignmentVersion
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> (HeardAlignment, [SentenceClock.Mark]) in
                var next = base
                next.listen(words)
                return (next, next.marks(book.flatMap { $0.paragraphs.flatMap(\.sentences) }))
            }.value
            aligning = false
            // Something changed while it ran: go again.
            guard version == alignmentVersion else { heardCount = -1; return }
            alignment = result.0
            marks = result.1
            lastLook = []
        }
    }

    private var allSentences: [ReaderSentence] { chapters.flatMap { $0.paragraphs.flatMap(\.sentences) } }

    // Brings the sentence being said onto the screen.
    private func reveal() {
        guard let current else { return }
        for (i, c) in chapters.enumerated() {
            for p in c.paragraphs where p.sentences.contains(where: { $0.id == current }) {
                // A long paragraph is scrolled to the part of it being read, not just its middle.
                let lengths = p.sentences.map { Double($0.text.count) }
                let before = zip(p.sentences, lengths).prefix { $0.0.id != current }.reduce(0) { $0 + $1.1 }
                chapter = i
                show(p.id, at: before / max(lengths.reduce(0, +), 1))
                return
            }
        }
    }
    // Before the words have been heard, go to roughly the right place, without marking a sentence that may be wrong.
    private func revealEstimate(_ seconds: Double) {
        guard kind == .ebook, let along, !signature.isEmpty else { return }
        let word = along.word(at: seconds)
        for (i, c) in chapters.enumerated().reversed() {
            if let p = c.paragraphs.last(where: { ($0.sentences.first?.place ?? .infinity) <= word }) {
                chapter = i
                show(p.id, at: 0.4)
                return
            }
        }
    }
    private func show(_ paragraph: Int, at y: Double) {
        let y = min(max(y, 0), 1)
        guard target != paragraph || abs(targetY - y) > 0.001 else { return }
        target = paragraph; targetY = y; scrollRequest += 1
    }
    private func scroll(_ proxy: ScrollViewProxy) {
        guard let id = target else { return }
        // After the page has been laid out, which matters just after a chapter changes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation { proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: targetY)) }
        }
    }

    private func turn(to i: Int, paragraph: Int? = nil) {
        guard chapters.indices.contains(i) else { return }
        following = false; visible = []
        chapter = i
        target = nil
        if let id = paragraph ?? chapters[i].paragraphs.first?.id {
            DispatchQueue.main.async { show(id, at: 0) }
        }
    }

    // Tapping a sentence plays from it.
    private func play(sentence id: Int) {
        guard listening else { return }
        let found = marks.first { $0.id == id }?.start
        var estimate: Double?
        if found == nil, let along, let s = allSentences.first(where: { $0.id == id }) { estimate = along.seconds(atWord: s.place) }
        guard let t = found ?? estimate else { return }
        player.jump(toBookSeconds: t)
        following = true
    }

    // MARK: Highlighted text

    // Only an ebook without its own timing has anything to correct. The other text is timed from the audio already.
    private var needsMatching: Bool { kind == .ebook && along?.exact != true }

    private func say(_ text: String) {
        notice = text
        Task { try? await Task.sleep(for: .seconds(6)); if notice == text { notice = nil } }
    }

    // Looks for the highlighted words in the audio near where you are, and lines the text up with what it finds.
    private func audioIsHere(_ sentence: ReaderSentence, into: Int, selected: String) async {
        guard listening, let now = player.bookSeconds else { say("Start the audiobook first."); return }
        guard !finding else { return }
        finding = true; defer { finding = false }
        notice = "Listening for those words…"
        let words = allSentences.flatMap { HeardAlignment.tokens($0.text) }
        let word = min(sentence.word + into, max(words.count - 1, 0))
        // A word or two could be anywhere, so the words on either side are matched too.
        let low = max(word - 10, 0), high = min(word + max(HeardAlignment.tokens(selected).count, 1) + 10, words.count)
        guard low < high else { return }
        let phrase = Array(words[low..<high]), focus = word - low
        let known = live.words.filter { abs($0.s - now) < 600 }
        var found = await Task.detached { HeardAlignment.find(phrase, focus: focus, in: known, near: now) }.value
        if found == nil {
            let fresh = await HeardAlignment.listenAround(now, player: player, locale: locale)
            found = await Task.detached { HeardAlignment.find(phrase, focus: focus, in: fresh, near: now) }.value
        }
        guard listening else { return }
        // Not recognized: take your word for it that this is being said now.
        let pin = (w: word, t: max(found ?? now, 0))
        var pins = savedPins().filter { !HeardAlignment.conflicts($0, pin) }
        pins.append(pin)
        savePins(pins)
        alignment?.pins = pins
        alignmentVersion += 1
        if let along { along.mark(seconds: pin.t, word: sentence.place) }
        heardCount = -1; current = nil; following = true; target = nil
        say(found != nil ? "Matched. The text is lined up." : "Couldn’t hear those words, so they’re marked as being said now.")
    }

    private func savedPins() -> [(w: Int, t: Double)] {
        let all = Prefs.d.dictionary(forKey: Scope.key("readerPins")) as? [String: [[Double]]] ?? [:]
        return (all[book.id] ?? []).filter { $0.count == 2 }.map { (w: Int($0[0]), t: $0[1]) }
    }
    private func savePins(_ pins: [(w: Int, t: Double)]) {
        var all = Prefs.d.dictionary(forKey: Scope.key("readerPins")) as? [String: [[Double]]] ?? [:]
        all[book.id] = pins.isEmpty ? nil : pins.map { [Double($0.w), $0.t] }
        Prefs.d.set(all, forKey: Scope.key("readerPins"))
        hasPins = !pins.isEmpty
    }
    private func forgetPins() {
        savePins([])
        alignment?.pins = []
        alignmentVersion += 1
        along?.resetMarks()
        heardCount = -1; current = nil
    }

    // Bookmarks the highlighted words at the moment they're said, with the words kept on the bookmark.
    private func addBookmark(_ sentence: ReaderSentence, into: Int, quote: String) {
        guard listening, let id = player.book?.id else { say("Start the audiobook first, so the bookmark has a time."); return }
        let start = marks.first { $0.id == sentence.id }?.start ?? along.map { $0.seconds(atWord: sentence.place) }
        guard let start, let spot = player.trackTime(atBookSeconds: start + Double(into) / 2.7),
              player.tracks.indices.contains(spot.index) else { say("Couldn’t tell when that’s said."); return }
        var pinned = PinnedSpot(track: spot.index, trackID: player.tracks[spot.index].ratingKey, seconds: spot.time)
        pinned.quote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        player.bookmarks[id, default: []].append(pinned)
        player.persistBookData()
        say("Bookmarked.")
    }

    // MARK: Your place

    private func restorePosition() {
        let all = Prefs.d.dictionary(forKey: Scope.key("readerPosition")) as? [String: [Double]] ?? [:]
        guard kind != .live, let p = all[book.id], p.count == 2, let i = chapters.firstIndex(where: { $0.page >= Int(p[0]) }) else { return }
        chapter = i
        let list = chapters[i].paragraphs
        if !list.isEmpty { show(list[min(max(Int(p[1] * Double(list.count)), 0), list.count - 1)].id, at: 0) }
    }
    private func savePosition() {
        guard kind != .live, loaded, let shown,
              let i = shown.paragraphs.firstIndex(where: { visible.contains($0.id) }) else { return }
        var all = Prefs.d.dictionary(forKey: Scope.key("readerPosition")) as? [String: [Double]] ?? [:]
        all[book.id] = [Double(shown.page), Double(i) / Double(shown.paragraphs.count)]
        Prefs.d.set(all, forKey: Scope.key("readerPosition"))
    }

    // MARK: Sheets and bar

    private var contents: some View {
        NavigationStack {
            List {
                if kind == .ebook, let epub {
                    ForEach(epub.toc) { entry in
                        Button { open(entry, in: epub); panel = nil } label: {
                            Text(entry.title).padding(.leading, CGFloat(entry.level) * 16).foregroundStyle(.primary)
                        }
                    }
                } else {
                    ForEach(chapters.indices, id: \.self) { i in
                        Button { turn(to: i); panel = nil } label: { Text(chapters[i].title).foregroundStyle(.primary) }
                    }
                }
            }
            .navigationTitle("Contents").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { panel = nil } }
        }
    }
    private func open(_ entry: TocEntry, in epub: Epub) {
        guard let page = epub.index(of: entry.path), let i = chapters.firstIndex(where: { $0.page >= page }) else { return }
        // Several chapters can share one file, so find the spot within it.
        var paragraph: Int?
        if chapters[i].page == page, let fragment = entry.fragment, let html = epub.html(page),
           let first = chapters[i].paragraphs.first?.sentences.first?.word {
            let want = first + ReadAlong.offset(of: fragment, in: html)
            paragraph = chapters[i].paragraphs.last { ($0.sentences.first?.word ?? .max) <= want }?.id
        }
        turn(to: i, paragraph: paragraph)
    }

    private var settings: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("Text size: \(Int(size))", value: $size, in: 14...34, step: 1)
                    Picker("Theme", selection: $theme) {
                        Text("Match system").tag("system"); Text("Light").tag("light"); Text("Sepia").tag("sepia"); Text("Dark").tag("dark")
                    }
                    Picker("Font", selection: $font) {
                        Text("Serif").tag("publisher"); Text("Sans-serif").tag("sans")
                    }
                }
                Section { HighlightDelayRow() } header: { Text("Highlight timing") } footer: {
                    Text("If the highlight runs ahead of the narrator, make it later. If it lags, make it earlier.")
                }
                if hasPins {
                    Section { Button("Forget the spots I marked", role: .destructive) { forgetPins(); panel = nil } }
                }
                if kind == .live {
                    Section { Button("Clear the text", role: .destructive) { confirmClear = true } }
                }
            }
            .navigationTitle("Reading").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { panel = nil } }
            .confirmationDialog("Clear the text", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear the text", role: .destructive) { live.clear(book); alignmentVersion += 1; heardCount = -1; current = nil; refreshTimes(); panel = nil }
            } message: { Text("It will be written out again as you listen.") }
        }
    }

    private var statusText: String? {
        if let notice { return notice }
        guard listening, needsHearing else { return nil }
        if let status = live.status { return status }
        if kind == .ebook, loaded, current == nil {
            return live.ahead < 30 ? "Listening to find your place…" : "Couldn’t match this part to the ebook."
        }
        if kind == .live, live.ahead >= 5 {
            let ahead = live.ahead >= 60 ? "\(Int(live.ahead / 60)) min" : "\(Int(live.ahead)) sec"
            return "Text ready for the next \(ahead)" + (live.fromDownload.map { $0 ? " · from the download" : " · from the stream" } ?? "")
        }
        return nil
    }

    private var bar: some View {
        ReadAlongBar(book: book, hasTap: false,
                     following: Binding(get: { following }, set: { following = $0; if $0 { target = nil; lastLook = []; reveal() } }),
                     playFrom: {}, mark: {}, dismissTap: {}, syncStatus: statusText, canCorrect: false)
    }
}

// Text written as you listen, in the same reader.
struct LiveTextView: View {
    let book: Item
    let locale: Locale
    var body: some View { TextReaderView(book: book, url: nil, language: locale) }
}

// The strip along the bottom of either reader: play and pause, following the audio, and what to do with a tapped spot.
struct ReadAlongBar: View {
    let book: Item
    let hasTap: Bool
    @Binding var following: Bool
    let playFrom: () -> Void
    let mark: () -> Void
    let dismissTap: () -> Void
    var syncing = false
    var syncStatus: String?
    var canCorrect = true
    var sync: (() -> Void)?
    @Environment(Player.self) private var player
    private var listening: Bool { player.book?.id == book.id }

    var body: some View {
        VStack(spacing: 4) {
        if let syncStatus { Text(syncStatus).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        HStack(spacing: 12) {
            if hasTap {
                if listening {
                    Button(action: playFrom) { Label("Play from here", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
                    if canCorrect { Button(action: mark) { Label("Narrator is here", systemImage: "mappin") }.buttonStyle(.bordered) }
                } else {
                    Text("Start the audiobook to jump to a spot.").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: dismissTap) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Dismiss")
            } else if listening {
                Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title3).buffering(player.buffering).frame(width: 36, height: 36) }
                    .accessibilityLabel(player.playing ? "Pause" : "Play")
                Text(player.span.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !following { Button("Follow audio") { following = true }.buttonStyle(.borderedProminent) }
                if let sync, canCorrect {
                    Button(action: sync) { if syncing { ProgressView() } else { Image(systemName: "waveform").frame(width: 32, height: 32) } }
                        .disabled(syncing).accessibilityLabel("Sync to the narration")
                }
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

// The highlight's timing in seconds, shared by every reader.
struct HighlightDelayRow: View {
    @AppStorage(HighlightTiming.key) private var offset = HighlightTiming.standard

    var body: some View {
        VStack(spacing: 10) {
            Text(HighlightTiming.label(offset)).font(.headline).monospacedDigit()
            HStack {
                step("−1 s", -1); step("−0.1 s", -0.1)
                step("+0.1 s", 0.1); step("+1 s", 1)
            }
            Button("Reset") { offset = HighlightTiming.standard }.font(.footnote)
        }
        .buttonStyle(.bordered)   // also keeps a tap on the row from pressing every button
        .frame(maxWidth: .infinity)
    }
    private func step(_ title: String, _ by: Double) -> some View {
        Button(title) { offset = (min(max(offset + by, -10), 10) * 100).rounded() / 100 }.frame(maxWidth: .infinity)
    }
}
