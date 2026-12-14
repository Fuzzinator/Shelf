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
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    var recent = false
    var collection: String?
    @Binding var sheet: String?

    var body: some View {
        Button("Resume", systemImage: "play.fill") { run { player.play(book, tracks: $0, plex: plex) } }
        Button("Start from beginning", systemImage: "backward.end") { run { player.play(book, tracks: $0, plex: plex, at: 0) } }
        if downloads.saved[book.id] == nil {
            Button("Download", systemImage: "arrow.down.circle") { run { downloads.start(book, tracks: $0, plex: plex) } }
        } else {
            Button("Remove download", systemImage: "trash") { player.removal = book }
        }
        if book.folder == nil && plex.isOwner {
            Button("Create or add to collection", systemImage: "square.stack") { sheet = "collection" }
            Button("Find Match", systemImage: "magnifyingglass") { sheet = "match" }
        }
        if book.folder == nil { Button("Book info", systemImage: "info.circle") { sheet = "info" } }
        Button("Bookmarks", systemImage: "bookmark") { sheet = "bookmarks" }
        Button("Playback settings", systemImage: "slider.horizontal.3") { sheet = "prefs" }
        Button("Mark as listened", systemImage: "checkmark.circle") { mark(true) }
        Button("Mark as unlistened", systemImage: "circle") { mark(false) }
        if book.folder == nil && plex.isOwner {
            Button("Delete from server", systemImage: "trash", role: .destructive) { sheet = "delete" }
        }
        if let collection, plex.isOwner {
            Button("Remove from this collection", systemImage: "minus.circle", role: .destructive) {
                Task {
                    do { try await plex.remove(book.id, fromCollection: collection); plex.revision += 1 }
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
                if tracks.isEmpty { tracks = try await plex.tracks(book) }
                try await work(tracks)
            } catch { player.notice = "Couldn’t do that. Check your connection." }
        }
    }
    private func mark(_ played: Bool) {
        run { tracks in
            if player.book?.id == book.id { player.stop() }
            player.setFinished(book.id, played)
            for t in tracks { try await plex.setPlayed(played, track: t) }
            if played { player.dismiss(book.id) } else { player.dismiss(book.id); player.setFinished(book.id, false) }
        }
    }
}

struct BookSheets: ViewModifier {
    @Environment(Plex.self) private var plex
    let book: Item
    @Binding var sheet: String?
    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
            if sheet == "collection" { CollectionSheet(ids: [book.id], suggested: "") }
            else if sheet == "match" { MatchSheet(book: book) }
            else if sheet == "delete" { DeleteSheet(doomed: Doomed(name: book.title) { try await plex.tracks(book) }) }
            else if sheet == "bookmarks" { BookmarksView(book: book) }
            else if sheet == "prefs" { BookPrefsView(book: book) }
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
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var name: String?
    var body: some View {
        NavigationStack {
            Group {
                if let name { MatchSearch(book: book, fileName: name) {} } else { ProgressView() }
            }.toolbar { Button("Close") { dismiss() } }
        }
        .task { name = searchName((try? await plex.tracks(book)) ?? []) }
    }
}

struct BookInfoView: View {
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var info: Item?
    @State private var tracks: [Item] = []
    @State private var failed = false
    @State private var retry = 0
    var body: some View {
        let b = plex.known[book.id] ?? book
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
                if plex.isOwner { NavigationLink("Edit details") { EditBook(book: book) } }
                if plex.isOwner { row("Location", tracks.first?.Media?.first?.Part.first?.file) }
                if let s = info?.summary, !s.isEmpty { Text(rich(s)) }
                if plex.isOwner { MatchSection(bookID: book.id, fileName: searchName(tracks)) }
            }
            .navigationTitle("Book info").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task(id: "\(plex.revision)-\(retry)") {
            failed = false
            do {
                info = try await plex.details(book)
                tracks = try await plex.tracks(book)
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

// Series that Shelf detected, offered as Plex collections.
struct SuggestedView: View {
    @Environment(Plex.self) private var plex
    @State private var pick: Pick?
    @State private var inspecting: Item?
    @State private var made: [Set<String>]?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        // Hide a suggestion once any collection holds all of its books.
        let open = plex.suggestions.filter { s in !(made ?? []).contains { Set(s.books.map(\.id)).isSubset(of: $0) } }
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
                        let book = plex.known[e.id] ?? e.book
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
        .task(id: "\(plex.revision)-\(retry)") {
            // A collection that can't be read is a failure, not an empty collection: treating it as empty
            // would offer series you've already made.
            failed = false
            do {
                var sets: [Set<String>] = []
                for c in try await plex.browse("/library/sections/\(plex.library ?? "")/collections") {
                    sets.append(Set(try await plex.browse(c.key).compactMap(\.ratingKey)))
                }
                made = sets
            } catch { failed = true }
        }
    }
}
