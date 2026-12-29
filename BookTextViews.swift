import SwiftUI

// MARK: - Search inside a book

// Type a half-remembered line and play from there. Works on the book's text, so it needs an ebook, or text made from the audio.
struct BookSearchView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var tracks: [Item] = []
    @State private var chapters: [(title: String, start: Double)] = []
    @State private var index: BookTextIndex?
    @State private var loading = true
    @State private var query = ""
    @State private var hits: [TextHit] = []
    @State private var searched = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(hits) { hit in
                    if let s = index?.sentences[safe: hit.index] { row(s) }
                }
                if let index, !hits.isEmpty, (!index.exact || index.partial) {
                    VStack(alignment: .leading, spacing: 4) {
                        if index.partial { Text("Only the part of the book Talehold has written out so far can be searched.") }
                        if !index.exact { Text("Where it plays from is worked out from the ebook, so it can land a little early or late.") }
                    }.font(.footnote).foregroundStyle(.secondary).listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .overlay {
                if loading { ProgressView("Reading the book…") }
                else if index == nil {
                    ContentUnavailableView("Nothing to search yet", systemImage: "text.magnifyingglass",
                                           description: Text("Searching needs the book’s text: an ebook, or text made from the audio. Choose Read along in the player to set one up."))
                } else if query.trimmingCharacters(in: .whitespaces).count < 3 {
                    ContentUnavailableView("Search the book", systemImage: "text.magnifyingglass",
                                           description: Text("Type a line you remember, even if you only remember some of the words."))
                } else if searched && hits.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "A line you remember")
            .navigationTitle("Search in book").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await load() }
            .task(id: query) { await run() }
        }
    }

    private func row(_ s: TextSentence) -> some View {
        Button { play(from: s) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text([BookClock.chapterName(at: s.start, in: chapters), clock(s.start)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                Text(TextSearch.highlighted(s.text, query: query)).font(.system(.body, design: .serif)).lineLimit(5)
                    .foregroundStyle(.primary)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func load() async {
        if let local = downloads.saved[book.id]?.tracks { tracks = local }
        else if let t = try? await store.server.tracks(book) { tracks = t }
        chapters = Transcriber.chapterList(book: book, tracks: tracks)
        index = await BookText.shared.index(for: book, tracks: tracks)
        loading = false
    }
    private func run() async {
        guard let index else { return }
        let q = query
        guard q.trimmingCharacters(in: .whitespaces).count >= 3 else { hits = []; searched = false; return }
        try? await Task.sleep(for: .milliseconds(250))   // not on every keystroke
        guard !Task.isCancelled else { return }
        let list = index.sentences
        let found = await Task.detached(priority: .userInitiated) { TextSearch.search(q, in: list) }.value
        guard !Task.isCancelled else { return }
        hits = found; searched = true
    }
    // A little before the sentence, so it starts in the lead-up. More if its place is only an estimate.
    private func play(from s: TextSentence) {
        let lead = (index?.exact ?? false) ? 1.0 : 5.0
        guard let spot = BookClock.spot(atBookSeconds: max(0, s.start - lead), tracks: tracks) else { return }
        player.jump(to: spot, in: book, tracks: tracks, store: store)
        dismiss()
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: - Where was I?

// After time away: the last few paragraphs before you stopped, and when this iPhone can, a short recap of them.
struct WhereWasIView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var tracks: [Item] = []
    @State private var chapters: [(title: String, start: Double)] = []
    @State private var index: BookTextIndex?
    @State private var at: Double?           // where you were when this opened
    @State private var loading = true
    @State private var recap: RecapState = .idle
    enum RecapState { case idle, writing, done(String), failed }

    private var playingNow: Bool { player.book?.id == book.id && player.playing }

    var body: some View {
        NavigationStack {
            List {
                if let at, let index {
                    let passage = BookText.passage(before: at, in: index.sentences)
                    if !passage.isEmpty {
                        Section {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(BookClock.chapterName(at: at, in: chapters) ?? book.title).font(.headline)
                                Text(whenLine(at)).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        if Recap.available { recapSection }
                        Section {
                            ForEach(passage) { p in
                                Button { play(from: p.start) } label: {
                                    Text(p.text).font(.system(.body, design: .serif)).lineSpacing(4).foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                            Label("You stopped here", systemImage: "bookmark.fill").font(.caption.bold()).foregroundStyle(.tint)
                        } header: { Text("The last few paragraphs") } footer: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Tap a paragraph to listen from its start.")
                                if !index.exact { Text("Your place is worked out from the ebook, so it can be a little out.") }
                                if index.partial { Text("Talehold has only written out part of this book so far.") }
                            }
                        }
                    }
                }
            }
            .overlay {
                if loading { ProgressView("Finding your place…") }
                else if at == nil || index == nil {
                    ContentUnavailableView("Can’t show where you were", systemImage: "text.book.closed",
                                           description: Text("This needs the book’s text, and a place you stopped at."))
                } else if let at, let index, BookText.passage(before: at, in: index.sentences).isEmpty {
                    ContentUnavailableView("Nothing written out here yet", systemImage: "text.book.closed",
                                           description: Text("Talehold hasn’t written out the text for the part you stopped at."))
                }
            }
            .navigationTitle("Where was I?").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .safeAreaInset(edge: .bottom) {
                if !loading {
                    Button { resume() } label: {
                        Label(playingNow ? "Back to the book" : "Resume", systemImage: playingNow ? "checkmark" : "play.fill")
                            .font(.title3.weight(.semibold)).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large).padding().background(.bar)
                }
            }
            .task { await load() }
        }
    }

    @ViewBuilder private var recapSection: some View {
        Section {
            switch recap {
            case .idle, .writing:
                HStack(spacing: 10) { ProgressView(); Text("Writing a recap…").foregroundStyle(.secondary) }
            case .done(let text):
                Text(text).font(.system(.body, design: .serif)).lineSpacing(4)
            case .failed:
                Text("Couldn’t write a recap for this part.").foregroundStyle(.secondary)
            }
        } header: { Text("Recap") } footer: {
            Text("Written on this iPhone from the text up to where you stopped, so it can’t give away what comes next. It covers the last few minutes of the story and can make mistakes.")
        }
    }

    private func whenLine(_ at: Double) -> String {
        var parts = [clock(at)]
        if !playingNow, let date = player.marks[book.id]?.date { parts.append("last listened " + BookClock.ago(date)) }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        if let local = downloads.saved[book.id]?.tracks { tracks = local }
        else if let t = try? await store.server.tracks(book) { tracks = t }
        chapters = Transcriber.chapterList(book: book, tracks: tracks)
        if player.book?.id == book.id, let now = player.bookSeconds { at = now }
        else if let m = player.marks[book.id] { at = BookClock.bookSeconds(track: m.track, seconds: m.seconds, tracks: tracks) }
        index = await BookText.shared.index(for: book, tracks: tracks)
        loading = false
        await writeRecap()
    }

    private func writeRecap() async {
        guard Recap.available, let at, let index else { return }
        let text = BookText.recent(before: at, in: index.sentences, maxChars: 4500)
        guard text.count > 300 else { recap = .failed; return }
        let key = "\(book.id)-\(Int(at / 30))"
        if let kept = Recap.cache[key] { recap = .done(kept); return }
        recap = .writing
        do {
            let written = try await Recap.write(from: text)
            Recap.cache[key] = written
            recap = .done(written)
        } catch { recap = .failed }
    }

    private func play(from seconds: Double) {
        guard let spot = BookClock.spot(atBookSeconds: seconds, tracks: tracks) else { return }
        player.jump(to: spot, in: book, tracks: tracks, store: store)
        dismiss()
    }
    private func resume() {
        if player.book?.id == book.id { if !player.playing { player.toggle() } }
        else { player.play(book, tracks: tracks, store: store) }
        dismiss()
    }
}
