import SwiftUI

// One row of a collection or folder listing. Folders have no ratingKey.
struct Node: Decodable, Identifiable {
    let key, title: String
    var ratingKey, type, parentTitle, parentRatingKey, thumb: String?
    var duration: Int?
    var Media: [Item.Medium]?
    var id: String { key }
    var item: Item? {
        ratingKey.map { Item(ratingKey: $0, title: type == "album" ? Series.split(title).title : title, parentTitle: parentTitle, thumb: thumb, duration: duration, Media: Media) }
    }
    var fileName: String { Media?.first?.Part.first?.file.map { ($0 as NSString).lastPathComponent } ?? title }
}

struct BrowseView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    let title, path: String
    @State private var nodes: [Node] = []
    @State private var status: String? = "Loading…"
    @State private var inspecting: Item?
    @State private var pick: Pick?
    @State private var matching: Item?

    var body: some View {
        List {
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(nodes) { n in
                if n.type == "album", let book = n.ratingKey.flatMap({ plex.known[$0] }) ?? n.item {
                    NavigationLink { BookView(book: book) } label: { row(book, book.title, n.parentTitle) }
                        .modifier(BookActions(book: book))
                } else if n.type == "track" {
                    HStack {
                        Button { play(n) } label: { Label(n.fileName, systemImage: "play.circle").frame(maxWidth: .infinity, alignment: .leading) }
                        Button { inspecting = n.item } label: { Image(systemName: "info.circle") }.accessibilityLabel("File info")
                    }.buttonStyle(.borderless)
                    .contextMenu {
                        if let id = n.parentRatingKey {
                            Button("Add book to collection", systemImage: "square.stack") { pick = Pick(ids: [id], name: "") }
                            if let book = plex.known[id] {
                                Button("Match with Audible", systemImage: "magnifyingglass") { matching = book }
                            }
                        }
                    }
                } else {
                    NavigationLink { BrowseView(title: n.title, path: n.key) } label: {
                        if let item = n.item { row(item, n.title, nil) }
                        else { Label(n.title, systemImage: "folder") }
                    }
                    .contextMenu {
                        if n.ratingKey == nil {
                            Button("Create collection from folder", systemImage: "square.stack.badge.plus") { gather(n) }
                        }
                    }
                }
            }
        }
        .listStyle(.plain).navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .sheet(item: $pick) { CollectionSheet(ids: $0.ids, suggested: $0.name) }
        .sheet(item: $matching) { MatchSheet(book: $0) }
        .sheet(item: $inspecting) { InfoView(track: $0) }
        .task(id: plex.revision) {
            do { nodes = try await plex.browse(path); status = nodes.isEmpty ? "Nothing here yet." : nil }
            catch { status = "Couldn’t load this. Go back and try again." }
        }
    }
    private func row(_ item: Item, _ name: String, _ detail: String?) -> some View {
        HStack(spacing: 12) {
            Cover(book: item).frame(width: 56)
            VStack(alignment: .leading) {
                Text(name).font(.system(.body, design: .serif, weight: .semibold))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    private func gather(_ folder: Node) {
        Task {
            do {
                var ids: [String] = []
                var queue = [folder.key]
                var visited = 0
                while !queue.isEmpty && visited < 200 {
                    visited += 1
                    for n in try await plex.browse(queue.removeFirst()) {
                        if let id = n.parentRatingKey, n.type == "track" { if !ids.contains(id) { ids.append(id) } }
                        else if n.ratingKey == nil { queue.append(n.key) }
                    }
                }
                if ids.isEmpty { player.notice = "No books found in that folder." }
                else { pick = Pick(ids: ids, name: folder.title) }
            } catch { player.notice = "Couldn’t read that folder." }
        }
    }
    // Plays the files in this folder in order, starting with the one tapped.
    private func play(_ node: Node) {
        let tracks = nodes.filter { $0.type == "track" }.compactMap(\.item)
        let id = "folder" + String(path.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        let book = Item(ratingKey: id, title: title, parentTitle: node.parentTitle, thumb: node.thumb, folder: path)
        player.play(book, tracks: tracks, plex: plex, at: tracks.firstIndex { $0.id == node.ratingKey })
    }
}
