import SwiftUI

// Books you want to listen to next. Kept on the phone, and also on the server as a playlist of your own,
// so it's the same on every device. Plex's watchlist is for movies and shows, so it isn't used.
@MainActor @Observable final class ReadingList {
    static let shared = ReadingList()
    private(set) var ids: [String] = []
    private(set) var syncError: String?
    @ObservationIgnored private var dirty = false       // changed here, not yet sent to the server
    @ObservationIgnored private var edits = 0           // counts changes, so a slow server reply can't undo a newer one
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var again = false

    private init() { reload() }

    // The list belongs to a library, so switching libraries loads another one.
    func reload() {
        ids = Prefs.d.stringArray(forKey: Scope.key("readingList")) ?? []
        dirty = Prefs.d.bool(forKey: Scope.key("readingDirty"))
        syncError = nil
    }
    func contains(_ id: String) -> Bool { ids.contains(id) }
    // In the order they were added; `all` is everything the library can show right now.
    func books(in all: [Item]) -> [Item] {
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byID[$0] }
    }

    func add(_ book: Item) { if !contains(book.id) { change { $0.append(book.id) } } }
    func remove(_ id: String) { if contains(id) { change { $0.removeAll { $0 == id } } } }
    func remove(at offsets: IndexSet, of shown: [Item]) {
        let gone = Set(offsets.map { shown[$0].id })
        change { $0.removeAll { gone.contains($0) } }
    }
    func move(from source: IndexSet, to destination: Int, of shown: [Item]) {
        var order = shown.map(\.id)
        order.move(fromOffsets: source, toOffset: destination)
        // Anything not showing (not in this library view) keeps its place at the end.
        change { $0 = order + $0.filter { !order.contains($0) } }
    }
    func clear() { change { $0 = [] } }
    // Signing out: the list on the phone goes, and the one on the server stays.
    func reset() {
        ids = []; dirty = false
        Prefs.d.removeObject(forKey: Scope.key("readingList")); Prefs.d.removeObject(forKey: Scope.key("readingDirty"))
    }

    // Listening can take a book off the list, depending on the setting.
    func started(_ book: Item) { if Prefs.d.string(forKey: "readingListRemove") ?? "start" == "start" { remove(book.id) } }
    func finished(_ book: Item) { if ["start", "finish"].contains(Prefs.d.string(forKey: "readingListRemove") ?? "start") { remove(book.id) } }

    private func change(_ edit: (inout [String]) -> Void) {
        edit(&ids)
        edits += 1; dirty = true
        Prefs.d.set(ids, forKey: Scope.key("readingList")); Prefs.d.set(true, forKey: Scope.key("readingDirty"))
        Task { await sync(Services.store.server) }
    }

    // Sends changes, then takes the server's list. Quietly does nothing for a server that can't keep one.
    func sync(_ server: any BookServer) async {
        guard server.syncsReadingList, !Mode.offline else { return }
        if syncing { again = true; return }
        syncing = true
        defer { syncing = false }
        repeat { again = false; await once(server) } while again
    }
    private func once(_ server: any BookServer) async {
        let listKey = Scope.key("readingList"), dirtyKey = Scope.key("readingDirty")
        do {
            if dirty {
                let sent = edits
                try await server.saveReadingList(ids)
                if edits == sent { dirty = false; Prefs.d.set(false, forKey: dirtyKey) } else { again = true; return }
            }
            let start = edits
            let remote = try await server.readingList()
            // Skip it if something changed while waiting.
            if edits == start, !dirty {
                // Books the server can't hold, like a folder, stay on this phone.
                let merged = remote + ids.filter { !server.canKeepOnServer($0) && !remote.contains($0) }
                if merged != ids { ids = merged; Prefs.d.set(merged, forKey: listKey) }
            }
            syncError = nil
        } catch {
            Log.warn(.sync, "Reading list sync failed: \(Log.describe(error))")
            syncError = "Couldn’t reach \(server.kind.name). Changes are kept here and sent when it can."
        }
    }
}

struct ReadingListSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Downloads.self) private var downloads
    @AppStorage("readingListRemove") private var remove = "start"
    @State private var confirm = false
    private let list = ReadingList.shared

    var body: some View {
        let books = list.books(in: store.all(downloads))
        Form {
            Section {
                if books.isEmpty {
                    Text("Nothing here yet. Add a book from its ⋯ menu, or press and hold a book anywhere in Talehold.").foregroundStyle(.secondary)
                }
                ForEach(books) { book in
                    NavigationLink(value: book) {
                        HStack(spacing: 12) {
                            Cover(book: book).frame(width: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(book.title).lineLimit(2)
                                Text(book.author).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if downloads.saved[book.id] != nil { Image(systemName: "arrow.down.circle.fill").foregroundStyle(.secondary).accessibilityLabel("Downloaded") }
                        }
                    }
                }
                .onDelete { list.remove(at: $0, of: books) }
                .onMove { list.move(from: $0, to: $1, of: books) }
            } header: { Text(books.isEmpty ? "Books" : "\(books.count) \(books.count == 1 ? "book" : "books")") } footer: {
                Text(store.server.kind == .plex
                     ? "Kept on Plex as a playlist starting with “Reading List”, holding one file from each book, so it’s the same on every device you sign in on. Folders you play stay on this \(UIDevice.current.model)."
                     : store.server.syncsReadingList
                     ? "Kept on Audiobooktalehold as a playlist called Reading List, so it’s the same on every device you sign in on."
                     : "Kept on this \(UIDevice.current.model).")
                + Text(list.syncError.map { " " + $0 } ?? "")
            }
            Section {
                Picker("Take a book off", selection: $remove) {
                    Text("When I start it").tag("start")
                    Text("When I finish it").tag("finish")
                    Text("Never").tag("never")
                }.accentRefresh()
            } footer: {
                Text("A book you’ve started shows under Continue listening, so by default it leaves the list when you start it.")
            }
            Section {
                Button("Download all") { downloadAll(books) }.disabled(books.allSatisfy { downloads.saved[$0.id] != nil } || Mode.offline)
                Button("Clear reading list", role: .destructive) { confirm = true }.disabled(books.isEmpty)
            }
        }
        .navigationTitle("Reading list").navigationBarTitleDisplayMode(.inline)
        .toolbar { if !books.isEmpty { EditButton() } }
        .confirmationDialog("Clear reading list", isPresented: $confirm, titleVisibility: .visible) {
            Button("Clear reading list", role: .destructive) { list.clear() }
        } message: { Text("The books stay in your library. Only the list is emptied.") }
    }
    private func downloadAll(_ books: [Item]) {
        let server = store.server
        Task {
            for book in books where downloads.saved[book.id] == nil && downloads.progress[book.id] == nil {
                if let tracks = try? await server.tracks(book) { downloads.start(book, tracks: tracks, server: server) }
            }
        }
    }
}
