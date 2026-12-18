import SwiftUI

// Where a folder or collection leads. The links between books, collections and folders are value-based, with
// their destinations registered once at the root of each tab, rather than each link carrying its own screen.
struct BrowseRoute: Hashable { let title, path: String }

struct BrowseView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    let title, path: String
    @State private var nodes: [Node] = []
    @State private var status: String? = "Loading…"
    @State private var retry = 0
    @State private var search = ""
    var showDownloads = false
    @State private var inspecting: Item?
    @State private var reordering = false
    @State private var reordered = 0   // the order is kept in settings, which aren't observed
    @State private var pick: Pick?
    @State private var matching: Item?
    @State private var doomed: Doomed?
    @State private var renaming: Node?
    @State private var coverFor: Node?
    @State private var newName = ""
    @State private var deleting: String?
    @State private var jump: String?
    @State private var letter: String?   // shown big in the middle while scrubbing
    @AppStorage("collectionsLayout") private var layout = "grid"
    @AppStorage("coverSize") private var coverSize = 150.0
    private var collectionID: String? {
        store.server.collectionID(in: path)
    }

    // A collection's books, in series order or the order you've put them in.
    private var orderedNodes: [Node] {
        guard collectionID != nil else { return nodes }
        _ = reordered
        let books = nodes.compactMap { n in n.ratingKey.flatMap { store.known[$0] } ?? n.item }
        let order = CollectionOrder.sorted(books, at: path).map(\.id)
        let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return nodes.sorted { (place[$0.ratingKey ?? ""] ?? .max) < (place[$1.ratingKey ?? ""] ?? .max) }
    }
    private var shownNodes: [Node] {
        let found = orderedNodes.filter { search.isEmpty || $0.title.localizedStandardContains(search) || $0.fileName.localizedStandardContains(search) }
        // The Collections page is in A–Z order, so the scrubber can jump through it.
        return showDownloads ? found.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : found
    }
    // Collections and the books in a collection show as squares, like the library. Folders stay a list.
    private var tiles: Bool { !nodes.isEmpty && nodes.allSatisfy { $0.type == "album" || $0.type == "collection" } }

    var body: some View {
        Group { if tiles && layout == "grid" { grid } else { list } }
        .overlay(alignment: .trailing) {
            if showDownloads && !shownNodes.isEmpty {
                Scrubber(pick: { l in letter = l; jump = jumpTarget(l, shownNodes) { $0.title } }, end: { letter = nil; jump = nil })
            }
        }
        .overlay { ScrubLetter(letter: letter) }
        .safeAreaInset(edge: .top, spacing: 0) { if showDownloads { OfflineBanner() } }
        .animation(.easeOut(duration: 0.15), value: letter)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(showDownloads || title == "Folders" ? .large : .inline)
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search")
        .toolbar {
            if showDownloads { NavigationLink(value: DownloadsRoute(onlyCollected: true)) { DownloadBadge() } }
            if collectionID != nil && nodes.count > 1 {
                Button { reordering = true } label: { Image(systemName: "arrow.up.arrow.down") }.accessibilityLabel("Reorder")
            }
            if tiles {
                Menu { LayoutPicker(layout: $layout) } label: { Image(systemName: layout == "grid" ? "square.grid.2x2" : "list.bullet") }
                    .accessibilityLabel("View as")
            }
        }
        .alert("Rename collection", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { c in
            TextField("Name", text: $newName)
            Button("Save") { change { try await store.server.renameCollection(c.ratingKey ?? "", to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete this collection?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { id in
            Button("Delete", role: .destructive) { change { try await store.server.deleteCollection(id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Are you sure? This cannot be undone. Your books and files are not deleted.") }
        .sheet(isPresented: $reordering, onDismiss: { reordered += 1 }) {
            ReorderSheet(path: path, books: orderedNodes.compactMap { n in n.ratingKey.flatMap { store.known[$0] } ?? n.item })
        }
        .sheet(item: $coverFor) { c in
            NavigationStack {
                Form { CoverEditor(id: c.ratingKey ?? "", thumb: c.thumb) }
                    .navigationTitle(c.title).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { coverFor = nil } }
            }
        }
        .sheet(item: $doomed) { DeleteSheet(doomed: $0) }
        .sheet(item: $pick) { CollectionSheet(ids: $0.ids, suggested: $0.name) }
        .sheet(item: $matching) { MatchSheet(book: $0) }
        .sheet(item: $inspecting) { InfoView(track: $0) }
        .task(id: "\(store.revision)-\(retry)") {
            do { nodes = try await store.server.browse(path); status = nodes.isEmpty ? "Nothing here yet." : nil }
            catch { status = error is OfflineError ? "Offline mode is on. Turn it off in Settings to browse." : "Couldn’t load this." }
        }
    }

    // "Loading…", "Nothing here yet.", or a failure with a way to try again.
    @ViewBuilder private var statusRow: some View {
        if let status {
            HStack {
                Text(status).foregroundStyle(.secondary)
                if status.hasPrefix("Couldn’t") { Spacer(); Button("Try again") { retry += 1 }.buttonStyle(.borderless) }
            }
        }
    }
    private var grid: some View {
        ScrollView {
            if status != nil { statusRow.padding(.horizontal).padding(.top, 8) }
            else if shownNodes.isEmpty { Text("No matches.").foregroundStyle(.secondary).padding(.top, 80) }
            TileGrid(items: shownNodes, jump: jump) { n in tile(n) }.padding().padding(.trailing, showDownloads ? 14 : 0)
        }
    }
    @ViewBuilder private func tile(_ n: Node) -> some View {
        if n.type == "album", let book = n.ratingKey.flatMap({ store.known[$0] }) ?? n.item {
            BookTile(book: book, collection: collectionID)
        } else {
            NavigationLink(value: BrowseRoute(title: n.title, path: n.key)) {
                VStack(alignment: .leading, spacing: 6) {
                    if let item = n.item { Cover(book: item) }
                    else { Color.secondary.opacity(0.15).aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 8)) }
                    Text(n.title).font(.system(.subheadline, design: .serif, weight: .semibold)).lineLimit(2)
                    if let c = n.childCount { Text(c == 1 ? "1 book" : "\(c) books").font(.caption).foregroundStyle(.secondary) }
                }.multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .contextMenu { menu(n) }
        }
    }
    @ViewBuilder private func menu(_ n: Node) -> some View {
        if n.type == "collection" { Button("Play collection", systemImage: "play.fill") { playCollection(n) } }
        if store.isOwner, n.type == "collection", let id = n.ratingKey {
            Button("Rename", systemImage: "pencil") { newName = n.title; renaming = n }
            if store.server.hasCollectionCovers { Button("Change cover", systemImage: "photo") { coverFor = n } }
            Button("Delete collection", systemImage: "trash", role: .destructive) { deleting = id }
        }
        if n.ratingKey == nil {
            Button("Create collection from folder", systemImage: "square.stack.badge.plus") { gather(n) }
            if store.isOwner {
                Button("Delete folder contents", systemImage: "trash", role: .destructive) { doomed = Doomed(name: n.title) { try await files(in: n.key) } }
            }
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                if status != nil { statusRow }
                ForEach(shownNodes) { n in
                    if n.type == "album", let book = n.ratingKey.flatMap({ store.known[$0] }) ?? n.item {
                        NavigationLink(value: book) { row(book, book.title, n.parentTitle) }
                            .modifier(BookActions(book: book, collection: collectionID))
                    } else if n.type == "track" {
                        HStack {
                            Button { play(n) } label: { Label(n.fileName, systemImage: "play.circle").frame(maxWidth: .infinity, alignment: .leading) }
                            Button { inspecting = n.item } label: { Image(systemName: "info.circle") }.accessibilityLabel("File info")
                        }.buttonStyle(.borderless)
                        .swipeActions {
                            if store.isOwner, let file = n.item {
                                Button("Delete") { doomed = Doomed(name: n.fileName) { [file] } }.tint(.red)
                                if let id = n.parentRatingKey { Button("Collect") { pick = Pick(ids: [id], name: "") } }
                            }
                        }
                        .contextMenu {
                            if store.isOwner, let file = n.item {
                                Button("Delete file", systemImage: "trash", role: .destructive) { doomed = Doomed(name: n.fileName) { [file] } }
                            }
                            if let id = n.parentRatingKey {
                                Button("Add book to collection", systemImage: "square.stack") { pick = Pick(ids: [id], name: "") }
                                if let book = store.known[id] {
                                    Button("Find Match", systemImage: "magnifyingglass") { matching = book }
                                }
                            }
                        }
                    } else {
                        NavigationLink(value: BrowseRoute(title: n.title, path: n.key)) {
                            if let item = n.item { row(item, n.title, n.childCount.map { $0 == 1 ? "1 book" : "\($0) books" }) }
                            else { Label(n.title, systemImage: "folder") }
                        }
                        .swipeActions {
                            if store.isOwner, n.ratingKey == nil {
                                Button("Delete") { doomed = Doomed(name: n.title) { try await files(in: n.key) } }.tint(.red)
                                Button("Collect") { gather(n) }
                            }
                        }
                        .contextMenu { menu(n) }
                    }
                }
            }
            .listStyle(.plain)
            .contentMargins(.trailing, showDownloads ? 22 : 0, for: .scrollContent)
            .onChange(of: jump) { if let jump { proxy.scrollTo(jump, anchor: .top) } }
        }
    }
    private func row(_ item: Item, _ name: String, _ detail: String?) -> some View {
        HStack(spacing: 12) {
            Cover(book: item).frame(width: coverSize * 0.4)
            VStack(alignment: .leading) {
                Text(name).font(.system(.body, design: .serif, weight: .semibold))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    // Every audio file in a folder and its subfolders. Fails rather than returning a partial list.
    private func files(in key: String) async throws -> [Item] {
        var found: [Item] = []
        for n in try await store.server.browse(key) {
            if n.type == "track" { if let item = n.item { found.append(item) } }
            else if n.ratingKey == nil { found += try await files(in: n.key) }
        }
        return found
    }
    private func gather(_ folder: Node) {
        Task {
            do {
                var ids: [String] = []
                var queue = [folder.key]
                var visited = 0
                while !queue.isEmpty && visited < 200 {
                    visited += 1
                    for n in try await store.server.browse(queue.removeFirst()) {
                        if let id = n.parentRatingKey, n.type == "track" { if !ids.contains(id) { ids.append(id) } }
                        else if n.ratingKey == nil { queue.append(n.key) }
                    }
                }
                if ids.isEmpty { player.notice = "No books found in that folder." }
                else { pick = Pick(ids: ids, name: folder.title) }
            } catch { player.notice = "Couldn’t read that folder." }
        }
    }
    private func change(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work(); store.revision += 1 }
            catch { player.notice = "Couldn’t change the collection. \(error.localizedDescription)" }
        }
    }
    // Starts at the first book in progress (or the first book), then carries on in order.
    private func playCollection(_ c: Node) {
        Task {
            do {
                let books = CollectionOrder.sorted(try await store.server.browse(c.key).filter { $0.type == "album" }
                    .compactMap { n in n.ratingKey.flatMap { store.known[$0] } ?? n.item }, at: c.key)
                guard !books.isEmpty else { player.notice = "No books in this collection."; return }
                let start = books.firstIndex { player.marks[$0.id] != nil } ?? 0
                player.play(books[start], tracks: try await store.server.tracks(books[start]), store: store)
                player.queue = Array(books.dropFirst(start + 1))
            } catch { player.notice = "Couldn’t play that collection." }
        }
    }
    // Plays the files in this folder in order, starting with the one tapped.
    private func play(_ node: Node) {
        let tracks = nodes.filter { $0.type == "track" }.compactMap(\.item)
        let id = "folder" + String(path.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let book = Item(ratingKey: id, title: title, parentTitle: node.parentTitle, thumb: node.thumb, folder: path)
        player.play(book, tracks: tracks, store: store, at: tracks.firstIndex { $0.id == node.ratingKey })
    }
}
