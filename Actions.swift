import SwiftUI

struct Pick: Identifiable { let ids: [String]; let name: String; var id: String { name + ids.joined() } }

func searchName(_ tracks: [Item]) -> String {
    guard let path = tracks.first?.Media?.first?.Part.first?.file else { return "" }
    let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
    if tracks.count == 1 { return ((parts.last ?? "") as NSString).deletingPathExtension }
    return parts.dropLast().last ?? ""
}

// The same book menu for press-and-hold and the ⋯ button.
struct BookMenu: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    var recent = false
    var collection: String?
    @Binding var sheet: String?

    var body: some View {
        Button("Resume", systemImage: "play.fill") { run { player.play(book, tracks: $0, store: store) } }
        Button("Start from beginning", systemImage: "backward.end") { run { player.play(book, tracks: $0, store: store, at: 0) } }
        let listed = ReadingList.shared.contains(book.id)
        Button(listed ? "Remove from Reading List" : "Add to Reading List", systemImage: listed ? "text.badge.minus" : "text.badge.plus") {
            if listed { ReadingList.shared.remove(book.id) } else { ReadingList.shared.add(book) }
        }
        if downloads.saved[book.id] == nil {
            Button("Download", systemImage: "arrow.down.circle") { run { downloads.start(book, tracks: $0, server: store.server) } }
        } else {
            Button("Remove download", systemImage: "trash") { player.removal = book }
        }
        if book.folder == nil && store.isOwner {
            Button("Create or add to collection", systemImage: "square.stack") { sheet = "collection" }
            Button("Find Match", systemImage: "magnifyingglass") { sheet = "match" }
        }
        if book.folder == nil { Button("Book info", systemImage: "info.circle") { sheet = "info" } }
        Button("Bookmarks", systemImage: "bookmark") { sheet = "bookmarks" }
        if BookText.available(for: book.id) {
            Button("Search in book", systemImage: "text.magnifyingglass") { sheet = "search" }
            if player.marks[book.id] != nil { Button("Where was I?", systemImage: "text.book.closed") { sheet = "recap" } }
        }
        Button("Playback settings", systemImage: "slider.horizontal.3") { sheet = "prefs" }
        Button("Mark as listened", systemImage: "checkmark.circle") { mark(true) }
        Button("Mark as unlistened", systemImage: "circle") { mark(false) }
        if book.folder == nil && store.isOwner {
            Button("Delete from server", systemImage: "trash", role: .destructive) { sheet = "delete" }
        }
        if let collection, store.isOwner {
            Button("Remove from this collection", systemImage: "minus.circle", role: .destructive) {
                Task {
                    do { try await store.server.remove(book.id, fromCollection: collection); store.revision += 1 }
                    catch { player.notice = "Couldn’t remove it. \(error.localizedDescription)" }
                }
            }
        }
        if recent { Button("Remove from Continue listening", systemImage: "xmark", role: .destructive) { player.dismiss(book.id) } }
    }
    private func run(_ work: @escaping ([Item]) async throws -> Void) {
        Task {
            do {
                var tracks = downloads.saved[book.id]?.tracks ?? []
                if tracks.isEmpty { tracks = try await store.server.tracks(book) }
                try await work(tracks)
            } catch { player.notice = "Couldn’t do that. Check your connection." }
        }
    }
    private func mark(_ played: Bool) {
        run { tracks in
            if player.book?.id == book.id { player.stop() }
            // Marking a book you never played here doesn't count toward this year's stats.
            if !played { Stats.shared.unfinished(book.id) }
            else {
                if player.marks[book.id] != nil { Stats.shared.finished(book) }
                ReadingList.shared.finished(book)
            }
            player.setFinished(book.id, played)
            try await store.server.setPlayed(played, book: book, tracks: tracks)
            if played { player.dismiss(book.id) } else { player.dismiss(book.id); player.setFinished(book.id, false) }
        }
    }
}

struct BookSheets: ViewModifier {
    @Environment(LibraryStore.self) private var store
    let book: Item
    @Binding var sheet: String?
    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
            if sheet == "collection" { CollectionSheet(ids: [book.id], suggested: "") }
            else if sheet == "match" { MatchSheet(book: book) }
            else if sheet == "delete" { DeleteSheet(doomed: Doomed(name: book.title) { try await store.server.tracks(book) }) }
            else if sheet == "bookmarks" { BookmarksView(book: book) }
            else if sheet == "prefs" { BookPrefsView(book: book) }
            else if sheet == "search" { BookSearchView(book: book) }
            else if sheet == "recap" { WhereWasIView(book: book) }
            else { BookInfoView(book: book) }
        }
    }
}

struct BookActions: ViewModifier {
    let book: Item
    var recent = false
    var collection: String?
    @State private var sheet: String?
    func body(content: Content) -> some View {
        content
            .contextMenu { BookMenu(book: book, recent: recent, collection: collection, sheet: $sheet) }
            .modifier(BookSheets(book: book, sheet: $sheet))
    }
}

struct MatchSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var name: String?
    var body: some View {
        NavigationStack {
            Group {
                if let name { MatchSearch(book: book, fileName: name) {} } else { ProgressView() }
            }.toolbar { Button("Close") { dismiss() } }
        }
        .task { name = searchName((try? await store.server.tracks(book)) ?? []) }
    }
}

struct BookInfoView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var info: Item?
    @State private var tracks: [Item] = []
    @State private var failed = false
    @State private var retry = 0
    var body: some View {
        let b = store.known[book.id] ?? book
        NavigationStack {
            List {
                if failed {
                    HStack {
                        Text("Couldn’t load all the details.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Try again") { retry += 1 }.buttonStyle(.borderless)
                    }
                }
                row("Title", b.title)
                row("Author", b.author)
                row("Series", b.place ?? info?.series)
                row("Narrator", info?.narrators)
                row("Year", info?.year.map(String.init))
                row("Publisher", info?.studio)
                row("Files", tracks.isEmpty ? nil : "\(tracks.count)")
                row("Length", tracks.isEmpty ? nil : clock(Double(tracks.reduce(0) { $0 + ($1.duration ?? 0) }) / 1000))
                if store.isOwner { NavigationLink("Edit details") { EditBook(book: book) } }
                if store.isOwner { row("Location", tracks.first?.Media?.first?.Part.first?.file) }
                if let s = info?.summary, !s.isEmpty { Text(rich(s)) }
                if store.isOwner { MatchSection(bookID: book.id, fileName: searchName(tracks)) }
            }
            .navigationTitle("Book info").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task(id: "\(store.revision)-\(retry)") {
            failed = false
            do {
                info = try await store.server.details(book.id)
                tracks = try await store.server.tracks(book)
            } catch { failed = true }
        }
    }
    @ViewBuilder private func row(_ name: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            VStack(alignment: .leading) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                Text(value)
            }
        }
    }
}

// Series that Talehold detected, offered as Plex collections.
struct SuggestedView: View {
    @Environment(LibraryStore.self) private var store
    @State private var pick: Pick?
    @State private var inspecting: Item?
    @State private var made: [Set<String>]?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        // Hide a suggestion once any collection holds all of its books.
        let open = store.suggestions.filter { s in !(made ?? []).contains { Set(s.books.map(\.id)).isSubset(of: $0) } }
        List {
            if failed {
                HStack {
                    Text("Couldn’t load your collections.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Try again") { retry += 1 }.buttonStyle(.borderless)
                }
            } else if made == nil { ProgressView() }
            else if open.isEmpty { Text("No suggestions left.").foregroundStyle(.secondary) }
            ForEach(made == nil ? [] : open) { s in
                Section("\(s.name) · \(s.author)") {
                    ForEach(s.books) { e in
                        let book = store.known[e.id] ?? e.book
                        HStack(spacing: 12) {
                            Cover(book: book).frame(width: 52)
                            Text("\(e.shown). \(book.title)")
                            Spacer()
                            Button { inspecting = book } label: { Image(systemName: "info.circle") }
                                .buttonStyle(.borderless).accessibilityLabel("Book info")
                        }
                        .modifier(BookActions(book: book))
                    }
                    Button("Create collection") { pick = Pick(ids: s.books.map(\.id), name: s.name) }
                }
            }
        }
        .navigationTitle("Suggested collections")
        .sheet(item: $pick) { CollectionSheet(ids: $0.ids, suggested: $0.name) }
        .sheet(item: $inspecting) { BookInfoView(book: $0) }
        .task(id: "\(store.revision)-\(retry)") {
            // A collection that can't be read is a failure, not an empty collection: treating it as empty
            // would offer series you've already made.
            failed = false
            do {
                var sets: [Set<String>] = []
                for c in try await store.server.browse(store.server.collectionsPath) {
                    sets.append(Set(try await store.server.browse(c.key).compactMap(\.ratingKey)))
                }
                made = sets
            } catch { failed = true }
        }
    }
}
