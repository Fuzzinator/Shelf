import SwiftUI

func hex(_ v: Int) -> Color { Color(red: Double((v >> 16) & 255) / 255, green: Double((v >> 8) & 255) / 255, blue: Double(v & 255) / 255) }
let paletteOrder = ["Plum", "Blue", "Teal", "Green", "Forest", "Powder", "Orange", "Red", "Pink", "Gray"]
let palette: [String: Color] = ["Plum": hex(0x7A5CC7), "Blue": .blue, "Teal": .teal, "Green": .green, "Forest": hex(0x228B22),
                                "Powder": hex(0xBEEEEF), "Orange": .orange, "Red": .red, "Pink": .pink, "Gray": .gray]

struct ColorRow: View {
    @Binding var selection: String
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(paletteOrder, id: \.self) { name in
                    Button { selection = name } label: {
                        Circle().fill(palette[name] ?? .gray).frame(width: 34, height: 34)
                            .overlay(Circle().stroke(.primary.opacity(0.25), lineWidth: 1))
                            .overlay { if selection == name { Image(systemName: "checkmark").font(.footnote.bold()).foregroundStyle(.black.opacity(0.7)) } }
                    }.buttonStyle(.borderless).accessibilityLabel(name)
                }
            }.padding(.vertical, 4)
        }
    }
}

// The toolbar button: a progress ring while anything downloads, a red mark if something failed.
struct DownloadBadge: View {
    @Environment(Downloads.self) private var downloads
    var body: some View {
        let values = Array(downloads.progress.values)
        if !values.isEmpty {
            let overall = values.reduce(0, +) / Double(values.count)
            ZStack {
                Circle().stroke(.secondary.opacity(0.3), lineWidth: 2.5)
                Circle().trim(from: 0, to: max(overall, 0.03)).stroke(style: StrokeStyle(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold))
            }
            .frame(width: 22, height: 22).accessibilityLabel("Downloading, \(Int(overall * 100)) percent")
        } else if !downloads.failed.isEmpty {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.red).accessibilityLabel("A download failed")
        } else {
            Image(systemName: "arrow.down.circle")
        }
    }
}

// A toolbar link that carries a value, so opening a book from the list can't set it off again.
struct DownloadsRoute: Hashable { let onlyCollected: Bool }

struct DownloadsView: View {
    @Environment(Downloads.self) private var downloads
    @Environment(LibraryStore.self) private var store
    let list: Bool
    var onlyCollected = false   // from the Collections tab: just books that are in a collection

    private func shown(_ b: Item) -> Bool { !onlyCollected || store.collected.contains(b.id) }

    var body: some View {
        let books = downloads.saved.values.map(\.book).filter(shown).sorted(by: byTitle)
        let busy = downloads.active.values.filter(shown).sorted(by: byTitle)
        let failed = downloads.failed.values.filter { shown($0.book) }.sorted { byTitle($0.book, $1.book) }
        Group {
            if list {
                List {
                    status(busy, failed)
                    if !books.isEmpty {
                        Section("Downloaded") {
                            ForEach(books) { b in
                                NavigationLink(value: b) {
                                    HStack(spacing: 12) {
                                        Cover(book: b).frame(width: 56)
                                        VStack(alignment: .leading) { Text(b.title).font(.system(.body, design: .serif, weight: .semibold)); Text(b.author).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }.modifier(BookActions(book: b))
                            }
                        }
                    }
                }.listStyle(.plain)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { status(busy, failed); BookGrid(books: books) }.padding()
                }
            }
        }
        .navigationTitle("Downloads")
        .overlay {
            if books.isEmpty && busy.isEmpty && failed.isEmpty {
                Text(onlyCollected ? "No books in a collection downloaded" : "Nothing downloaded yet.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func status(_ busy: [Item], _ failed: [Failure]) -> some View {
        ForEach(busy) { b in
            let p = downloads.progress[b.id] ?? 0
            row(b) {
                ProgressView(value: p)
                HStack {
                    Text(p == 0 ? "Starting…" : "Downloading \(Int(p * 100))%").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .destructive) { downloads.remove(b.id) }
                }
            }
        }
        ForEach(failed) { f in
            row(f.book) {
                Text("Failed").font(.caption.bold()).foregroundStyle(.red)
                Text(f.message).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Retry") { downloads.start(f.book, tracks: f.tracks, server: store.server) }
                    Spacer()
                    Button("Dismiss", role: .destructive) { downloads.remove(f.book.id) }
                }
            }
        }
    }
    private func row<C: View>(_ b: Item, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Cover(book: b).frame(width: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(b.title).font(.system(.body, design: .serif, weight: .semibold)).lineLimit(2)
                content()
            }
        }.buttonStyle(.borderless)
    }
}

extension LibraryStore {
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
    let book: Item
    var recent = false
    var collection: String? = nil   // set inside a collection, for "Remove from collection"
    var body: some View {
        NavigationLink(value: book) {
            VStack(alignment: .leading, spacing: 6) {
                // Always a full square. Without this the cover shrinks to make room when the text under it is long.
                Cover(book: book).fixedSize(horizontal: false, vertical: true)
                    .overlay(alignment: .bottom) {
                        if let m = player.marks[book.id] {
                            // A dark strip behind it keeps the bar visible on any cover.
                            ProgressView(value: m.progress)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(.black.opacity(0.55), in: UnevenRoundedRectangle(bottomLeadingRadius: 8, bottomTrailingRadius: 8))
                        }
                    }
                // A space of one height for every tile, so rows line up. What there is to show starts at the top of it.
                textSpace.hidden().overlay(alignment: .topLeading) {
                    // The title gets a second line only when the rest leaves room for it. Otherwise it ends in "…".
                    ViewThatFits(in: .vertical) {
                        details(titleLines: 2)
                        details(titleLines: 1)
                    }
                }
            }.multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .modifier(BookActions(book: book, recent: recent, collection: collection))
    }

    private var titleFont: Font { .system(.subheadline, design: .serif, weight: .semibold) }

    private func details(titleLines: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(book.title).font(titleFont).lineLimit(titleLines).truncationMode(.tail)
            Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let place = book.place { Text(place).font(.caption2).foregroundStyle(.tint).lineLimit(2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    // Never seen: it only sets the height, at any text size. Room for two title lines, author and series.
    private var textSpace: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(" ").font(titleFont).lineLimit(2, reservesSpace: true)
            Text(" ").font(.caption).lineLimit(1)
            Text(" ").font(.caption2).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct BookGrid: View {
    let books: [Item]
    var collection: String? = nil
    var jump: String? = nil   // a book id to scroll to
    var body: some View {
        TileGrid(items: books, jump: jump) { BookTile(book: $0, collection: collection) }
    }
}

// The same books as rows: cover, title, author and progress. The Cover size setting scales the covers.
struct BookList: View {
    @AppStorage("coverSize") private var size = 150.0
    let books: [Item]
    var collection: String? = nil
    var jump: String? = nil
    var browse: Binding<String>? = nil   // the Books | Authors control, pinned at the top of the list
    private var rows: some View { ForEach(books) { BookRow(book: $0, collection: collection, cover: size * 0.4) } }
    var body: some View {
        ScrollViewReader { proxy in
            List {
                if let browse { Section { rows } header: { BrowseHeader(mode: browse) } } else { rows }
            }
                .listStyle(.plain)
                .onChange(of: jump) { if let jump { proxy.scrollTo(jump, anchor: .top) } }
        }
    }
}

// Books | Authors. It is a section header, so it starts under the search field and stays at the top when you scroll.
struct BrowseHeader: View {
    @Binding var mode: String
    var body: some View {
        Picker("Browse by", selection: $mode) { Text("Books").tag("books"); Text("Authors").tag("authors") }
            .pickerStyle(.segmented).padding(.vertical, 6).textCase(nil)
    }
}

// A scrolling page with the Books | Authors control pinned above its content.
struct PinnedScroll<Content: View>: View {
    var browse: Binding<String>?
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    content
                } header: {
                    if let browse {
                        BrowseHeader(mode: browse).padding(.leading).padding(.trailing, 30).background(.bar)
                    }
                }
            }
        }
    }
}

struct BookRow: View {
    @Environment(Player.self) private var player
    let book: Item
    var collection: String? = nil
    var cover = 60.0
    var body: some View {
        NavigationLink(value: book) {
            HStack(spacing: 12) {
                Cover(book: book).frame(width: cover)
                VStack(alignment: .leading, spacing: 3) {
                    Text(book.title).font(.system(.body, design: .serif, weight: .semibold)).lineLimit(2)
                    Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let place = book.place { Text(place).font(.caption2).foregroundStyle(.tint).lineLimit(1) }
                    if let m = player.marks[book.id] { ProgressView(value: m.progress).frame(maxWidth: 160) }
                }
            }
        }
        .modifier(BookActions(book: book, collection: collection))
    }
}

// Grid or list, chosen on the Library and Collections pages and remembered.
struct LayoutPicker: View {
    @Binding var layout: String
    var body: some View {
        Picker("View as", selection: $layout) {
            Label("Grid", systemImage: "square.grid.2x2").tag("grid")
            Label("List", systemImage: "list.bullet").tag("list")
        }
    }
}

// Squares in rows that fill the width; the Cover size setting decides how many fit across.
// Built from rows rather than LazyVGrid so that jumping to an item lands on it reliably.
struct TileGrid<Element: Identifiable, Tile: View>: View where Element.ID == String {
    @AppStorage("coverSize") private var size = 150.0
    let items: [Element]
    var jump: String? = nil
    @ViewBuilder let tile: (Element) -> Tile
    @State private var width = 0.0
    private let gap = 16.0

    struct Row: Identifiable { let id: String; let items: [Element] }

    var body: some View {
        let cols = max(1, Int((width + gap) / (size + gap)))
        let side = max((width - gap * Double(cols - 1)) / Double(cols), 1)
        let rows: [Row] = width <= 0 ? [] : stride(from: 0, to: items.count, by: cols).map {
            let slice = Array(items[$0 ..< min($0 + cols, items.count)])
            return Row(id: slice[0].id, items: slice)
        }
        ScrollViewReader { proxy in
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(rows) { row in
                    HStack(alignment: .top, spacing: gap) {
                        ForEach(row.items) { tile($0).frame(width: side) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Double.self) { $0.size.width } action: { width = $0 }
            .onChange(of: jump) {
                guard let jump, let i = items.firstIndex(where: { $0.id == jump }) else { return }
                proxy.scrollTo(items[i / cols * cols].id, anchor: .top)   // the row holding that item
            }
        }
    }
}

struct HomeView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("homeHidden") private var hidden = ""
    @AppStorage("simpleView") private var simple = false
    @AppStorage("offline") private var offline = false
    @AppStorage("coverSize") private var size = 150.0
    @State private var search = ""
    let reload: () async -> Void
    private let names = ["Continue listening", "Reading list", "Recently added", "Recently released", "Finished"]

    private func books(_ section: String) -> [Item] {
        let all = store.all(downloads)
        switch section {
        case "Continue listening":
            return player.marks.values.sorted { $0.date > $1.date }
                .filter { !player.finished($0.book) }
                .compactMap { store.known[$0.book.id] ?? (store.known.isEmpty || $0.book.folder != nil ? $0.book : nil) }
                .filter { !offline || downloads.saved[$0.id] != nil }
        case "Reading list": return ReadingList.shared.books(in: all)
        case "Recently added": return Array(all.sorted { ($0.addedAt ?? 0) > ($1.addedAt ?? 0) }.prefix(20))
        case "Recently released": return Array(all.sorted { ($0.originallyAvailableAt ?? "") > ($1.originallyAvailableAt ?? "") }.prefix(20))
        default: return all.filter { player.finished($0) }.sorted(by: byTitle)
        }
    }

    // Simple view: the book you were listening to, large, with one button; then a row of other books.
    @ViewBuilder private var simpleContent: some View {
        let resume = books("Continue listening")
        if let first = resume.first { SimpleResumeCard(book: first) }
        simpleRow("Keep listening", Array(resume.dropFirst()))
        simpleRow("New books", books("Recently added"))
    }
    @ViewBuilder private func simpleRow(_ title: String, _ list: [Item]) -> some View {
        if !list.isEmpty {
            Text(title).font(.system(.title2, design: .serif, weight: .semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(list) { BookTile(book: $0).frame(width: max(size, 170)) }
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !search.isEmpty {
                        BookGrid(books: store.all(downloads).filter { store.matches($0, search) }.sorted(by: byTitle))
                    } else if simple {
                        simpleContent
                    } else {
                        ForEach(names.filter { !hidden.contains($0) }, id: \.self) { name in
                            let list = books(name)
                            if !list.isEmpty {
                                Text(name).font(.system(.title2, design: .serif, weight: .semibold))
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 16) {
                                        ForEach(list) { BookTile(book: $0, recent: name == names[0]).frame(width: size) }
                                    }
                                }
                            }
                        }
                    }
                }.padding()
            }
            .safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() }
            .navigationTitle("Home")
            .navigationDestination(for: Item.self) { BookView(book: $0) }
            .navigationDestination(for: DownloadsRoute.self) { DownloadsView(list: false, onlyCollected: $0.onlyCollected) }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search books")
            .refreshable { await reload() }
            .toolbar {
                if store.sources.count > 1 && !store.isMerged {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu { SourceMenu() } label: { Image(systemName: "books.vertical.circle") }.accessibilityLabel("Switch library")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !simple {
                    NavigationLink(value: DownloadsRoute(onlyCollected: false)) { DownloadBadge() }.accessibilityLabel("Downloads")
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
}

struct LibraryTab: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("sort") private var savedSort = "Title"
    private var filters = LibraryFilters()
    @AppStorage("libraryLayout") private var savedLayout = "grid"
    @AppStorage("simpleView") private var simple = false
    @AppStorage("libraryMode") private var mode = "books"   // "books" or "authors"
    // Simple view is always an A–Z list of every book, whatever sorting and filters were saved.
    private var sort: String { simple ? "Title" : savedSort }
    private var layout: String { simple ? "list" : savedLayout }
    @AppStorage("offline") private var offline = false
    @State private var search = ""
    @State private var jump: String?
    @State private var letter: String?   // shown big in the middle while scrubbing
    let reload: () async -> Void

    private var shown: [Item] {
        ordered(store.all(downloads).filter { b in
            (search.isEmpty || store.matches(b, search)) && (simple || filters.includes(b, store: store, player: player, downloads: downloads))
        }, by: byAuthor ? "Author" : sort)
    }
    // The Authors side of the Books | Authors control shows the authors themselves, each leading to their books.
    private var byAuthor: Bool { !simple && mode == "authors" }
    // Books | Authors, pinned under the search field while the list scrolls. Simple view has none.
    private var browse: Binding<String>? { simple ? nil : $mode }
    // Passed in explicitly so `init` stays usable from other files.
    init(reload: @escaping () async -> Void) { self.reload = reload }

    var body: some View {
        NavigationStack {
            let list = shown
            let authors = byAuthor ? Author.group(list) : []
            Group {
                if byAuthor {
                    AuthorList(authors: authors, grid: layout != "list", jump: jump, browse: browse)
                } else if layout == "list" {
                    BookList(books: list, jump: jump, browse: browse).contentMargins(.trailing, 22, for: .scrollContent)
                } else {
                    PinnedScroll(browse: browse) { BookGrid(books: list, jump: jump).padding().padding(.trailing, 14) }
                }
            }
            .overlay {
                if list.isEmpty {
                    Text(offline ? "No downloaded books.\nTurn off offline mode in Settings to see your library." : "No books to show.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                }
            }
            .overlay(alignment: .trailing) {
                if sort == "Title" || byAuthor {
                    Scrubber(pick: { l in letter = l; jump = target(l, list, authors) }, end: { letter = nil; jump = nil })
                }
            }
            .overlay { ScrubLetter(letter: letter) }
            .animation(.easeOut(duration: 0.15), value: letter)
            .onAppear {
                // Progress used to be part of "Show"; move a saved choice over.
                if ["In progress", "Not started", "Unfinished", "Finished"].contains(filters.show) { filters.progress = filters.show; filters.show = "All" }
                // Authors used to be a way of sorting; it is now its own side of the control at the top.
                if savedSort == "Author" { savedSort = "Title"; mode = "authors" }
            }
            .safeAreaInset(edge: .top, spacing: 0) { OfflineBanner() }
            .navigationTitle(store.sources.count > 1 && !store.isMerged ? store.current?.libraryTitle ?? "Library" : "Library")
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: byAuthor ? "Search authors and books" : "Search books")
            .navigationDestination(for: Item.self) { BookView(book: $0) }
            .navigationDestination(for: AuthorRoute.self) { AuthorView(name: $0.name) }
            // A value link like the book links, because mixing the two kinds in one stack makes a page open twice.
            .navigationDestination(for: DownloadsRoute.self) { DownloadsView(list: false, onlyCollected: $0.onlyCollected) }
            .refreshable { await reload() }
            .toolbar {
                if !simple {
                NavigationLink(value: DownloadsRoute(onlyCollected: false)) { DownloadBadge() }.accessibilityLabel("Downloads")
                Menu {
                    if store.sources.count > 1 && !store.isMerged { Menu("Switch library", systemImage: "books.vertical.circle") { SourceMenu() } }
                    LayoutPicker(layout: $savedLayout)
                    // Authors are always A–Z, so sorting applies to books only.
                    if !byAuthor {
                        Picker("Sort by", selection: $savedSort) { ForEach(["Title", "Recently added", "Release date", "Rating"], id: \.self) { Text($0) } }
                    }
                    FilterPickers()
                } label: { Image(systemName: filters.active(store) ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") }
                }
            }
        }
    }
    private func target(_ letter: String, _ list: [Item], _ authors: [Author]) -> String? {
        byAuthor ? jumpTarget(letter, authors) { $0.name } : jumpTarget(letter, list) { $0.title }
    }
}

// The first item whose name starts at or after the tapped letter, in a list sorted by that name.
func jumpTarget<E: Identifiable>(_ letter: String, _ list: [E], name: (E) -> String) -> String? where E.ID == String {
    func initial(_ e: E) -> Character? {
        name(e).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).uppercased().first { $0.isLetter || $0.isNumber }
    }
    if letter == "#" { return (list.first { e in initial(e).map { !$0.isLetter } ?? true } ?? list.first)?.id }
    let want = Character(letter)
    return (list.first { e in initial(e).map { $0.isLetter && $0 >= want } ?? false } ?? list.last)?.id
}

// The big letter shown in the middle of the screen while scrubbing.
struct ScrubLetter: View {
    let letter: String?
    var body: some View {
        if let letter {
            Text(letter).font(.system(size: 44, weight: .bold, design: .rounded)).foregroundStyle(.tint)
                .frame(width: 84, height: 84)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
                .allowsHitTesting(false)
        }
    }
}

// Touch or drag along the letters to jump through the list.
struct Scrubber: View {
    let pick: (String) -> Void
    let end: () -> Void
    @State private var active: Int?
    private let tick = UISelectionFeedbackGenerator()
    private let letters = "#ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(letters.indices, id: \.self) { i in
                    Text(letters[i]).font(.caption2.bold())
                        .foregroundStyle(i == active ? AnyShapeStyle(TintShapeStyle.tint) : AnyShapeStyle(HierarchicalShapeStyle.primary))
                        .scaleEffect(i == active ? 1.6 : 1)
                        .frame(maxHeight: .infinity)
                }
            }
            .frame(width: 24).contentShape(Rectangle())
            .animation(.easeOut(duration: 0.1), value: active)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    let i = min(max(Int(g.location.y / (geo.size.height / Double(letters.count))), 0), letters.count - 1)
                    if i != active { active = i; Haptics.selection(tick); pick(letters[i]) }
                }
                .onEnded { _ in active = nil; end() })
        }
        .frame(width: 24).padding(.vertical, 100)
    }
}

// Notices a second tap on the tab already open, to take that tab back to its start.
struct TabTap: UIViewControllerRepresentable {
    let onTap: (Int) -> Void
    func makeUIViewController(context: Context) -> TabProbe { TabProbe(onTap: onTap) }
    func updateUIViewController(_ vc: TabProbe, context: Context) { vc.onTap = onTap }
}
final class TabProbe: UIViewController, UITabBarControllerDelegate {
    var onTap: (Int) -> Void
    static var original: UITabBarControllerDelegate?
    init(onTap: @escaping (Int) -> Void) { self.onTap = onTap; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let tabs = tabBarController, tabs.delegate !== self else { return }
        if !(tabs.delegate is TabProbe) { Self.original = tabs.delegate }
        tabs.delegate = self
    }
    func tabBarController(_ tabs: UITabBarController, shouldSelect vc: UIViewController) -> Bool {
        // Only a second tap on the tab already open resets it. Resetting the tab being switched to rebuilt it
        // mid-switch, and the tab bar fell back to Home.
        if vc === tabs.selectedViewController, let i = tabs.viewControllers?.firstIndex(of: vc) { onTap(i) }
        return Self.original?.tabBarController?(tabs, shouldSelect: vc) ?? true
    }
    override func responds(to s: Selector!) -> Bool { super.responds(to: s) || (Self.original?.responds(to: s) ?? false) }
    override func forwardingTarget(for s: Selector!) -> Any? { Self.original?.responds(to: s) == true ? Self.original : super.forwardingTarget(for: s) }
}


// Simple view's main button: the book you were listening to, with one large Resume or Pause.
struct SimpleResumeCard: View {
    @Environment(Player.self) private var player
    let book: Item
    @State private var starting = false
    private var loaded: Bool { player.book?.id == book.id }
    private var playing: Bool { loaded && player.playing }
    var body: some View {
        VStack(spacing: 14) {
            NavigationLink(value: book) {
                VStack(spacing: 10) {
                    Cover(book: book).frame(maxWidth: 220)
                    Text(book.title).font(.system(.title2, design: .serif, weight: .bold)).multilineTextAlignment(.center)
                    Text(book.author).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
            }.buttonStyle(.plain)
            if let m = player.marks[book.id] { ProgressView(value: m.progress) }
            Button {
                if loaded { player.toggle() }
                else { starting = true; Task { try? await Services.start(book); starting = false } }
            } label: {
                HStack(spacing: 8) {
                    if starting || (loaded && player.buffering) {
                        ProgressView().tint(.white)
                        Text("Buffering…")
                    } else {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                        Text(playing ? "Pause" : "Resume")
                    }
                }.font(.title2.weight(.semibold)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.extraLarge).disabled(starting)
        }
    }
}
