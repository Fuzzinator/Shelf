import SwiftUI

// A place you chose to keep, with an optional note. (`Bookmark` in Player.swift is the automatic saved position.)
struct PinnedSpot: Codable, Identifiable, Hashable {
    var id = UUID()
    var track: Int
    var trackID: String?
    var seconds: Double
    var date = Date()
    var note = ""
    var quote: String? = nil   // the last sentences before the spot, when the book's text is known

    // Finds the file by the server's id first, in case the list has changed since the bookmark was made.
    func index(in tracks: [Item]) -> Int {
        tracks.firstIndex { $0.ratingKey == trackID } ?? min(track, max(tracks.count - 1, 0))
    }
}

// What a book does differently from Settings. nil means "use the default".
struct BookPrefs: Codable, Equatable {
    var speed: Float?
    var skipBack: Int?
    var skipForward: Int?
    var rewind: Int?
    var boost: Double?
    var level: Bool?
    var spatial: Bool?
}

let speedChoices: [Float] = [0.8, 1, 1.15, 1.25, 1.5, 1.75, 2]

// MARK: - Player

extension Player {
    nonisolated static func stored<T: Decodable>(_ key: String) -> [String: T] {
        Prefs.d.data(forKey: Scope.key(key)).flatMap { try? JSONDecoder().decode([String: T].self, from: $0) } ?? [:]
    }
    func persistBookData() {
        Prefs.d.set(try? JSONEncoder().encode(bookmarks), forKey: Scope.key("bookmarks"))
        Prefs.d.set(try? JSONEncoder().encode(bookPrefs), forKey: Scope.key("bookPrefs"))
    }

    // In listening order.
    func spots(for id: String) -> [PinnedSpot] {
        (bookmarks[id] ?? []).sorted { ($0.track, $0.seconds) < ($1.track, $1.seconds) }
    }
    // Bookmarks where you are now. Tapping twice in the same place gives back the same bookmark.
    func addBookmark() -> PinnedSpot? {
        guard let id = book?.id, tracks.indices.contains(index) else { return nil }
        if let same = bookmarks[id]?.first(where: { $0.index(in: tracks) == index && abs($0.seconds - time) < 2 }) {
            if same.quote == nil { captureQuote(for: same) }
            return same
        }
        let spot = PinnedSpot(track: index, trackID: tracks[index].ratingKey, seconds: time)
        bookmarks[id, default: []].append(spot)
        persistBookData()
        captureQuote(for: spot)   // the words arrive a moment later, if the book has text
        return spot
    }
    // Found by the bookmark's own id, so a note still lands if the queue moves to another book while you type.
    func setNote(_ note: String, on spot: UUID) {
        guard let id = bookmarks.first(where: { $0.value.contains { $0.id == spot } })?.key,
              let i = bookmarks[id]?.firstIndex(where: { $0.id == spot }) else { return }
        bookmarks[id]?[i].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        persistBookData()
    }
    func removeBookmark(_ spot: UUID) {
        for (id, spots) in bookmarks where spots.contains(where: { $0.id == spot }) {
            let rest = spots.filter { $0.id != spot }
            bookmarks[id] = rest.isEmpty ? nil : rest
        }
        persistBookData()
    }
    // Plays from a bookmark. Where you were goes in the listening log, so you can get back.
    func jump(to spot: PinnedSpot, in b: Item, tracks t: [Item], store: LibraryStore) {
        guard !t.isEmpty else { return }
        if book?.id == b.id {
            remember()
            load(spot.index(in: tracks), at: spot.seconds)
            resume()
        } else {
            if let mark = marks[b.id] { record(Spot(track: mark.track, seconds: mark.seconds, date: Date()), for: b.id) }
            play(b, tracks: t, store: store, at: spot.index(in: t), from: spot.seconds)
        }
    }

    // Saves a book's own settings, and applies them right away if it's the one loaded.
    func setPrefs(_ new: BookPrefs, for id: String) {
        let old = bookPrefs[id] ?? BookPrefs()
        bookPrefs[id] = new == BookPrefs() ? nil : new
        persistBookData()
        guard id == book?.id else { return }
        // Sound settings are built into the audio item, so it has to be loaded again.
        if old.boost != new.boost || old.level != new.level || old.spatial != new.spatial { reload() }
        applySpeed()
    }
}

// MARK: - Bookmarks

struct BookmarksView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var tracks: [Item] = []
    @State private var editing: PinnedSpot?
    @State private var failed = false

    var body: some View {
        let spots = player.spots(for: book.id)
        NavigationStack {
            List {
                if failed { Text("Couldn’t load this book’s chapters, so you can read and edit notes but not jump to them.").foregroundStyle(.secondary) }
                ForEach(spots) { spot in
                    HStack(spacing: 12) {
                        Button {
                            player.jump(to: spot, in: book, tracks: tracks, store: store)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(chapter(spot)) · \(clock(spot.seconds))").foregroundStyle(.primary)
                                if let quote = spot.quote, !quote.isEmpty {
                                    Text("“\(quote)”").font(.system(.subheadline, design: .serif)).italic().foregroundStyle(.secondary).lineLimit(4)
                                }
                                if !spot.note.isEmpty { Text(spot.note).font(.subheadline).foregroundStyle(.primary) }
                                Text(spot.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.disabled(tracks.isEmpty)
                        if let quote = spot.quote, !quote.isEmpty {
                            ShareLink(item: shareText(quote)) { Image(systemName: "square.and.arrow.up") }.accessibilityLabel("Share quote")
                        }
                        Button { editing = spot } label: { Image(systemName: "square.and.pencil") }.accessibilityLabel("Edit note")
                    }
                    .buttonStyle(.borderless)
                    .swipeActions { Button("Delete", role: .destructive) { player.removeBookmark(spot.id) } }
                }
            }
            .overlay {
                if spots.isEmpty {
                    ContentUnavailableView("No bookmarks yet", systemImage: "bookmark",
                                           description: Text("Tap Bookmark in the player to save your place."))
                }
            }
            .navigationTitle("Bookmarks").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .sheet(item: $editing) { NoteEditor(spot: $0) }
            .task {
                if let local = downloads.saved[book.id]?.tracks { tracks = local }
                else { do { tracks = try await store.server.tracks(book) } catch { failed = true } }
                await fillQuotes()
            }
        }
    }
    // Bookmarks made before the book had text, or before this existed, get their words now.
    private func fillQuotes() async {
        let missing = player.spots(for: book.id).filter { $0.quote == nil }
        guard !missing.isEmpty, !tracks.isEmpty, BookText.available(for: book.id),
              let index = await BookText.shared.index(for: book, tracks: tracks) else { return }
        for spot in missing {
            let t = BookClock.bookSeconds(track: spot.index(in: tracks), seconds: spot.seconds, tracks: tracks)
            let quote = BookText.words(before: t, in: index.sentences)
            if !quote.isEmpty { player.setQuote(quote, on: spot.id) }
        }
    }
    private func shareText(_ quote: String) -> String {
        "“\(quote)”\n— " + (book.author.isEmpty ? "" : book.author + ", ") + book.title
    }
    private func chapter(_ spot: PinnedSpot) -> String {
        guard !tracks.isEmpty else { return "Part \(spot.track + 1)" }
        let i = spot.index(in: tracks)
        return book.folder == nil ? tracks[i].label(i + 1) : tracks[i].title
    }
}

// The note is saved however the sheet is closed, including by swiping it away.
struct NoteEditor: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let spot: PinnedSpot
    @State private var text = ""
    @State private var quoteText = ""
    @State private var quoteEdited = false
    @FocusState private var typing: Bool
    // The words can turn up a moment after the editor opens, so they're read from the bookmark itself.
    private var savedQuote: String? { player.bookmarks.values.joined().first { $0.id == spot.id }?.quote }

    var body: some View {
        NavigationStack {
            Form {
                Section("Note at \(clock(spot.seconds))") {
                    TextField("What do you want to remember?", text: $text, axis: .vertical)
                        .lineLimit(3...10).focused($typing)
                }
                if savedQuote != nil || quoteEdited {
                    Section {
                        TextField("The words", text: Binding(get: { quoteEdited ? quoteText : savedQuote ?? "" },
                                                            set: { quoteText = $0; quoteEdited = true }), axis: .vertical)
                            .font(.system(.body, design: .serif)).lineLimit(2...8)
                    } header: { Text("The words") } footer: { Text("The last sentences before this spot, from the book’s text. Trim them to just the line you want.") }
                }
                Button("Delete bookmark", role: .destructive) {
                    player.removeBookmark(spot.id)
                    dismiss()
                }
            }
            .navigationTitle("Bookmark").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onAppear { text = spot.note; typing = true }
            .onDisappear {
                player.setNote(text, on: spot.id)
                if quoteEdited { player.setQuote(quoteText, on: spot.id) }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Per-book playback settings

struct BookPrefsView: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    let book: Item

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    row("Speed", \.speed, speedChoices, usual: player.defaultSpeed) { "\($0.formatted())×" }
                    row("Skip back", \.skipBack, [10, 15, 30, 45, 60], usual: Prefs.d.integer(forKey: "skipBack")) { "\($0) s" }
                    row("Skip forward", \.skipForward, [10, 15, 30, 45, 60], usual: Prefs.d.integer(forKey: "skipForward")) { "\($0) s" }
                    row("Rewind after pausing", \.rewind, [0, 5, 10, 30], usual: Prefs.d.bool(forKey: "autoRewindResume") ? -1 : 0) {
                        $0 < 0 ? "Automatic" : $0 == 0 ? "Off" : "\($0) s"
                    }
                } header: { Text(book.title) }
                Section("Sound") {
                    row("Volume boost", \.boost, [1, 1.5, 2, 3], usual: max(Prefs.d.double(forKey: "boost"), 1)) {
                        [1: "Off", 1.5: "Low", 2: "Medium", 3: "High"][$0] ?? "\($0)"
                    }
                    row("Even out volume", \.level, [true, false], usual: Prefs.d.bool(forKey: "level")) { $0 ? "On" : "Off" }
                    row("Spatial audio", \.spatial, [true, false], usual: Prefs.d.bool(forKey: "spatial")) { $0 ? "On" : "Off" }
                }
                Section {
                    Button("Reset to defaults") { player.setPrefs(BookPrefs(), for: book.id) }
                        .disabled(player.bookPrefs[book.id] == nil)
                } footer: { Text("These apply to this book only. Change the defaults in Settings.") }
            }
            .navigationTitle("Playback settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
    private func row<V: Hashable>(_ title: String, _ key: WritableKeyPath<BookPrefs, V?>, _ choices: [V], usual: V,
                                  name: @escaping (V) -> String) -> some View {
        Picker(title, selection: Binding<V?>(
            get: { player.bookPrefs[book.id]?[keyPath: key] },
            set: { value in
                var p = player.bookPrefs[book.id] ?? BookPrefs()
                p[keyPath: key] = value
                player.setPrefs(p, for: book.id)
            })) {
            Text("Default (\(name(usual)))").tag(V?.none)
            ForEach(choices, id: \.self) { Text(name($0)).tag(V?.some($0)) }
        }.accentRefresh()
    }
}
