import SwiftUI

struct Pick: Identifiable { let ids: [String]; let name: String; var id: String { name + ids.joined() } }

func searchName(_ tracks: [Item]) -> String {
    guard let path = tracks.first?.Media?.first?.Part.first?.file else { return "" }
    let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
    if tracks.count == 1 { return ((parts.last ?? "") as NSString).deletingPathExtension }
    return parts.dropLast().last ?? ""
}

// The press-and-hold menu for a book, used everywhere a book appears.
struct BookActions: ViewModifier {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    var recent = false
    @State private var sheet: String?

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button("Resume", systemImage: "play.fill") { run { player.play(book, tracks: $0, plex: plex) } }
                Button("Start from beginning", systemImage: "backward.end") { run { player.play(book, tracks: $0, plex: plex, at: 0) } }
                Button("Download", systemImage: "arrow.down.circle") { run { downloads.start(book, tracks: $0, plex: plex) } }
                if book.folder == nil {
                    Button("Add to collection", systemImage: "square.stack") { sheet = "collection" }
                    Button("Match with Audible", systemImage: "magnifyingglass") { sheet = "match" }
                    Button("Book info", systemImage: "info.circle") { sheet = "info" }
                }
                Button("Mark as listened", systemImage: "checkmark.circle") { mark(true) }
                Button("Mark as unlistened", systemImage: "circle") { mark(false) }
                if recent { Button("Remove from Continue listening", systemImage: "xmark", role: .destructive) { player.dismiss(book.id) } }
            }
            .sheet(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
                if sheet == "collection" { CollectionSheet(ids: [book.id], suggested: "") }
                else if sheet == "match" { MatchSheet(book: book) }
                else { BookInfoView(book: book) }
            }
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
            for t in tracks { try await plex.setPlayed(played, track: t) }
            player.dismiss(book.id)
        }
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
    var body: some View {
        let b = plex.known[book.id] ?? book
        NavigationStack {
            List {
                row("Title", b.title)
                row("Author", b.author)
                row("Series", b.place ?? info?.series)
                row("Narrator", info?.narrators)
                row("Year", info?.year.map(String.init))
                row("Publisher", info?.studio)
                row("Files", tracks.isEmpty ? nil : "\(tracks.count)")
                row("Length", tracks.isEmpty ? nil : clock(Double(tracks.reduce(0) { $0 + ($1.duration ?? 0) }) / 1000))
                row("Location", tracks.first?.Media?.first?.Part.first?.file)
                row("Summary", info?.summary)
                MatchSection(bookID: book.id, fileName: searchName(tracks))
            }
            .navigationTitle("Book info").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task(id: plex.revision) {
            info = try? await plex.details(book)
            tracks = (try? await plex.tracks(book)) ?? []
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
    var body: some View {
        List {
            if plex.suggestions.isEmpty { Text("No suggestions yet.").foregroundStyle(.secondary) }
            ForEach(plex.suggestions) { s in
                Section("\(s.name) · \(s.author)") {
                    ForEach(s.books) { e in
                        Text("\(e.number). \((plex.known[e.id] ?? e.book).title)").modifier(BookActions(book: plex.known[e.id] ?? e.book))
                    }
                    Button("Create collection") { pick = Pick(ids: s.books.map(\.id), name: s.name) }
                }
            }
        }
        .navigationTitle("Suggested collections")
        .sheet(item: $pick) { CollectionSheet(ids: $0.ids, suggested: $0.name) }
    }
}
