import SwiftUI

let palette: [String: Color] = ["Plum": Color(red: 0.48, green: 0.36, blue: 0.78), "Blue": .blue, "Teal": .teal,
                                "Green": .green, "Orange": .orange, "Red": .red, "Pink": .pink, "Gray": .gray]

extension Plex {
    func all(_ downloads: Downloads) -> [Item] { known.isEmpty ? downloads.saved.values.map(\.book) : Array(known.values) }
    func matches(_ b: Item, _ search: String) -> Bool {
        let text = "\(b.title) \(b.author) \(b.place ?? "") \(b.summary ?? "") \(searchText[b.id] ?? "")"
        let words = search.split(separator: " ").map(String.init)
        let key = words.filter { !["the", "of", "a", "and"].contains($0.lowercased()) }
        return (key.isEmpty ? words : key).allSatisfy { text.localizedStandardContains($0) }
    }
}
func isFinished(_ b: Item) -> Bool { (b.leafCount ?? 0) > 0 && (b.viewedLeafCount ?? 0) >= (b.leafCount ?? 0) }
func byTitle(_ a: Item, _ b: Item) -> Bool { a.title.localizedStandardCompare(b.title) == .orderedAscending }

struct BookTile: View {
    @Environment(Player.self) private var player
    @AppStorage("highlight") private var highlight = "Orange"
    let book: Item
    var recent = false
    var body: some View {
        NavigationLink(value: book) {
            VStack(alignment: .leading, spacing: 6) {
                Cover(book: book)
                if let m = player.marks[book.id] { ProgressView(value: m.progress).tint(palette[highlight]) }
                Text(book.title).font(.system(.subheadline, design: .serif, weight: .semibold)).lineLimit(2)
                Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let place = book.place { Text(place).font(.caption2).foregroundStyle(palette[highlight] ?? .secondary).lineLimit(2) }
            }.multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .modifier(BookActions(book: book, recent: recent))
    }
}

struct BookGrid: View {
    @AppStorage("coverSize") private var size = 150.0
    let books: [Item]
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: size), spacing: 16, alignment: .top)], spacing: 22) {
            ForEach(books) { BookTile(book: $0).id($0.id) }
        }
    }
}

struct HomeView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("homeHidden") private var hidden = ""
    @State private var search = ""
    let settings: () -> Void
    let reload: () async -> Void
    private let names = ["Continue listening", "Recently added", "Recently released", "Finished"]

    private func books(_ section: String) -> [Item] {
        let all = plex.all(downloads)
        switch section {
        case "Continue listening":
            return player.marks.values.sorted { $0.date > $1.date }
                .compactMap { plex.known[$0.book.id] ?? (plex.known.isEmpty || $0.book.folder != nil ? $0.book : nil) }
        case "Recently added": return Array(all.sorted { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }.prefix(20))
        case "Recently released": return Array(all.sorted { ($0.originallyAvailableAt ?? "") > ($1.originallyAvailableAt ?? "") }.prefix(20))
        default: return all.filter(isFinished).sorted(by: byTitle)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !search.isEmpty {
                        BookGrid(books: plex.all(downloads).filter { plex.matches($0, search) }.sorted(by: byTitle))
                    } else {
                        ForEach(names.filter { !hidden.contains($0) }, id: \.self) { name in
                            let list = books(name)
                            if !list.isEmpty {
                                Text(name).font(.system(.title2, design: .serif, weight: .semibold))
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 16) {
                                        ForEach(list) { BookTile(book: $0, recent: name == names[0]).frame(width: 150) }
                                    }
                                }
                            }
                        }
                    }
                }.padding()
            }
            .navigationTitle("Home")
            .navigationDestination(for: Item.self) { BookView(book: $0) }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search books")
            .refreshable { await reload() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(action: settings) { Image(systemName: "gearshape") } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink {
                        ScrollView { BookGrid(books: downloads.saved.values.map(\.book).sorted(by: byTitle)).padding() }
                            .navigationTitle("Downloads")
                    } label: { Image(systemName: "arrow.down.circle") }.accessibilityLabel("Downloads")
                    Menu {
                        ForEach(names, id: \.self) { n in
                            Toggle(n, isOn: Binding(get: { !hidden.contains(n) },
                                                    set: { hidden = $0 ? hidden.replacingOccurrences(of: n + ";", with: "") : hidden + n + ";" }))
                        }
                    } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("Customize Home")
                }
            }
        }
    }
}

struct LibraryTab: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("sort") private var sort = "Title"
    @AppStorage("filter") private var filter = "All"
    @State private var search = ""
    @State private var showSearch = true
    let reload: () async -> Void

    private var shown: [Item] {
        plex.all(downloads).filter { b in
            if !search.isEmpty && !plex.matches(b, search) { return false }
            switch filter {
            case "In progress": return player.marks[b.id] != nil
            case "Not started": return player.marks[b.id] == nil && (b.viewedLeafCount ?? 0) == 0
            case "Unfinished": return !isFinished(b)
            case "Finished": return isFinished(b)
            case "Downloaded": return downloads.saved[b.id] != nil
            case "Not in a collection": return !plex.collected.contains(b.id)
            default: return true
            }
        }.sorted {
            switch sort {
            case "Author": return ($0.author, $0.title) < ($1.author, $1.title)
            case "Recently added": return ($0.addedAt ?? 0) > ($1.addedAt ?? 0)
            case "Release date": return ($0.originallyAvailableAt ?? "") > ($1.originallyAvailableAt ?? "")
            case "Rating": return ($0.userRating ?? $0.rating ?? 0) > ($1.userRating ?? $1.rating ?? 0)
            default: return byTitle($0, $1)
            }
        }
    }

    var body: some View {
        NavigationStack {
            let list = shown
            ScrollViewReader { proxy in
                ScrollView {
                    if list.isEmpty { Text("No books to show.").foregroundStyle(.secondary).padding(.top, 80) }
                    BookGrid(books: list).padding().padding(.top, 44).padding(.trailing, 10)
                }
                .simultaneousGesture(DragGesture().onChanged { g in
                    if abs(g.translation.height) > 20 { withAnimation { showSearch = g.translation.height > 0 } }
                })
                .overlay(alignment: .top) {
                    if showSearch || !search.isEmpty {
                        TextField("Search books", text: $search).textFieldStyle(.roundedBorder).padding(8).background(.bar)
                    }
                }
                .overlay(alignment: .trailing) {
                    if sort == "Title" || sort == "Author" {
                        VStack(spacing: 0) {
                            ForEach("#ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init), id: \.self) { letter in
                                Button {
                                    let hit = list.first { letter == "#" || (sort == "Author" ? $0.author : $0.title).uppercased() >= letter }
                                    if let hit { proxy.scrollTo(hit.id, anchor: .top) }
                                } label: { Text(letter).font(.caption2.bold()).frame(width: 18) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Library").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Item.self) { BookView(book: $0) }
            .refreshable { await reload() }
            .toolbar {
                Menu {
                    Picker("Sort by", selection: $sort) { ForEach(["Title", "Author", "Recently added", "Release date", "Rating"], id: \.self) { Text($0) } }
                    Picker("Show", selection: $filter) { ForEach(["All", "In progress", "Not started", "Unfinished", "Finished", "Downloaded", "Not in a collection"], id: \.self) { Text($0) } }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            }
        }
    }
}
