import SwiftUI

// The library's filters. The library, the authors list and each author's page all read the same saved choices.
struct LibraryFilters: DynamicProperty {
    @AppStorage("filter") var show = "All"
    @AppStorage("progressFilter") var progress = "All"
    @AppStorage("matchFilter") var match = "All"
    @AppStorage("languageFilter") var language = "All"

    // Each group narrows the list on its own, so they combine: finished books that are downloaded, and so on.
    @MainActor func includes(_ b: Item, store: LibraryStore, player: Player, downloads: Downloads) -> Bool {
        switch progress {
        case "In progress": if !(player.marks[b.id] != nil && !player.finished(b)) { return false }
        case "Not started": if !(player.marks[b.id] == nil && (b.viewedLeafCount ?? 0) == 0 && !player.finished(b)) { return false }
        case "Unfinished": if player.finished(b) { return false }
        case "Finished": if !player.finished(b) { return false }
        default: break
        }
        switch show {
        case "Downloaded": if downloads.saved[b.id] == nil { return false }
        case "Not in a collection": if store.collected.contains(b.id) { return false }
        case "Reading list": if !ReadingList.shared.contains(b.id) { return false }
        default: break
        }
        // A language that isn't in this library (after switching, say) filters nothing, rather than hiding every book.
        if language != "All", store.languages.values.contains(language), store.languages[b.id] != language { return false }
        // Matching is only offered to the server's owner, since only they can fix it.
        if store.isOwner {
            switch match {
            case "Matched": if !b.isMatched { return false }
            case "Unmatched": if b.isMatched { return false }
            default: break
            }
        }
        return true
    }
    @MainActor func active(_ store: LibraryStore) -> Bool {
        progress != "All" || show != "All" || (store.isOwner && match != "All") || (language != "All" && store.languages.values.contains(language))
    }
}

struct FilterPickers: View {
    @Environment(LibraryStore.self) private var store
    private var filters = LibraryFilters()
    var body: some View {
        Picker("Progress", selection: filters.$progress) { ForEach(["All", "In progress", "Not started", "Unfinished", "Finished"], id: \.self) { Text($0) } }
        Picker("Show", selection: filters.$show) { ForEach(["All", "Reading list", "Downloaded", "Not in a collection"], id: \.self) { Text($0) } }
        if store.languageChoices.count > 1 {
            Picker("Language", selection: filters.$language) {
                Text("All").tag("All")
                ForEach(store.languageChoices, id: \.self) { Text(BookLanguage.name($0)).tag($0) }
            }
        }
        if store.isOwner {
            Picker("Match", selection: filters.$match) { ForEach(["All", "Matched", "Unmatched"], id: \.self) { Text($0) } }
        }
    }
}

func ordered(_ books: [Item], by sort: String) -> [Item] {
    books.sorted {
        switch sort {
        case "Recently added": return ($0.addedAt ?? 0) > ($1.addedAt ?? 0)
        case "Release date": return ($0.originallyAvailableAt ?? "") > ($1.originallyAvailableAt ?? "")
        case "Rating": return ($0.userRating ?? $0.rating ?? 0) > ($1.userRating ?? $1.rating ?? 0)
        default: return byTitle($0, $1)
        }
    }
}

struct AuthorRoute: Hashable { let name: String }

struct Author: Identifiable {
    let name: String
    let books: [Item]   // A–Z
    var id: String { name }
    var count: String { books.count == 1 ? "1 book" : "\(books.count) books" }

    static func group(_ books: [Item]) -> [Author] {
        Dictionary(grouping: books, by: \.author)
            .map { Author(name: $0.key, books: $0.value.sorted(by: byTitle)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// Authors as squares or rows, the way collections look.
struct AuthorList: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("coverSize") private var size = 150.0
    let authors: [Author]
    let grid: Bool
    var jump: String? = nil
    var browse: Binding<String>? = nil   // the Books | Authors control, pinned at the top

    private var rows: some View {
        ForEach(authors) { author in
            NavigationLink(value: AuthorRoute(name: author.name)) {
                HStack(spacing: 12) {
                    if let first = author.books.first { Cover(book: first).frame(width: size * 0.4) }
                    VStack(alignment: .leading) {
                        Text(author.name).font(.system(.body, design: .serif, weight: .semibold))
                        Text(author.count).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .contextMenu { menu(author) }
        }
    }

    var body: some View {
        if grid {
            PinnedScroll(browse: browse) {
                TileGrid(items: authors, jump: jump) { author in
                    NavigationLink(value: AuthorRoute(name: author.name)) {
                        VStack(alignment: .leading, spacing: 6) {
                            if let first = author.books.first { Cover(book: first) }
                            Text(author.name).font(.system(.subheadline, design: .serif, weight: .semibold)).lineLimit(2)
                            Text(author.count).font(.caption).foregroundStyle(.secondary)
                        }.multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { menu(author) }
                }.padding().padding(.trailing, 14)
            }
        } else {
            ScrollViewReader { proxy in
                List {
                    if let browse { Section { rows } header: { BrowseHeader(mode: browse) } } else { rows }
                }
                .listStyle(.plain)
                .contentMargins(.trailing, 22, for: .scrollContent)
                .onChange(of: jump) { if let jump { proxy.scrollTo(jump, anchor: .top) } }
            }
        }
    }
    private func menu(_ author: Author) -> some View {
        Button("Play all", systemImage: "play.fill") { play(author) }
    }
    // Starts at the first book in progress (or the first book), then carries on in order, like a collection.
    private func play(_ author: Author) {
        Task {
            let books = author.books
            let start = books.firstIndex { player.marks[$0.id] != nil } ?? 0
            guard books.indices.contains(start) else { return }
            do {
                let tracks: [Item]
                if let local = downloads.saved[books[start].id]?.tracks { tracks = local }
                else { tracks = try await store.server.tracks(books[start]) }
                await player.catchUp(books[start], store: store, wait: 3)
                player.play(books[start], tracks: tracks, store: store)
                player.queue = Array(books.dropFirst(start + 1))
            } catch { player.notice = "Couldn’t play that author’s books." }
        }
    }
}

// One author's books, with the same layout and filters as the library.
struct AuthorView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("libraryLayout") private var layout = "grid"
    @AppStorage("authorSort") private var sort = "Title"
    private var filters = LibraryFilters()
    @State private var search = ""
    let name: String

    init(name: String) { self.name = name }

    var body: some View {
        let books = ordered(store.all(downloads).filter { b in
            b.author == name && (search.isEmpty || store.matches(b, search))
                && filters.includes(b, store: store, player: player, downloads: downloads)
        }, by: sort)
        Group {
            if layout == "list" { BookList(books: books) }
            else { ScrollView { BookGrid(books: books).padding() } }
        }
        .overlay { if books.isEmpty { Text("No books to show.").foregroundStyle(.secondary) } }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .toolbar {
            Menu {
                LayoutPicker(layout: $layout)
                Picker("Sort by", selection: $sort) { ForEach(["Title", "Recently added", "Release date", "Rating"], id: \.self) { Text($0) } }
                FilterPickers()
            } label: { Image(systemName: filters.active(store) ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
        }
    }
}
