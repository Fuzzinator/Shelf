import SwiftUI

@main struct ShelfApp: App {
    @State private var plex = Plex()
    @State private var player = Player()
    @State private var downloads = Downloads()
    @AppStorage("theme") private var theme = "system"
    var body: some Scene {
        WindowGroup {
            Group {
                if plex.base != nil && plex.library != nil { LibraryView() } else { SetupView() }
            }
            .environment(plex).environment(player).environment(downloads)
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .tint(Color(red: 0.48, green: 0.36, blue: 0.78))
        }
    }
}

struct SetupView: View {
    @Environment(Plex.self) private var plex
    @Environment(\.openURL) private var openURL
    @State private var servers: [Server] = []
    @State private var libraries: [Library] = []
    @State private var busy = false
    @AppStorage("manual") private var manual = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if plex.accountToken == nil {
                    Button("Sign in with Plex") { run { try await plex.signIn { openURL($0) }; servers = try await plex.servers() } }
                } else if libraries.isEmpty {
                    Section("Optional: server address on your network") {
                        TextField("http://192.168.1.20:32400", text: $manual)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    Section("Choose a server") {
                        ForEach(servers) { s in Button(s.name) { run { try await plex.connect(s); libraries = try await plex.libraries() } } }
                        Button("Refresh") { run { servers = try await plex.servers() } }
                    }
                } else {
                    Section("Which library holds your audiobooks?") {
                        ForEach(libraries) { l in Button(l.title) { plex.choose(l) } }
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
                if plex.accountToken != nil { Button("Sign out", role: .destructive) { plex.signOut() } }
            }
            .navigationTitle("Shelf")
            .task { if plex.accountToken != nil { run { servers = try await plex.servers() } } }
        }
    }
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            busy = true; error = nil
            do { try await work() } catch { self.error = "Couldn’t reach Plex. \(error.localizedDescription)" }
            busy = false
        }
    }
}

struct Cover: View {
    @Environment(Plex.self) private var plex
    let book: Item
    var body: some View {
        Color.secondary.opacity(0.15).aspectRatio(1, contentMode: .fit)
            .overlay {
                AsyncImage(url: FileManager.default.fileExists(atPath: Downloads.cover(book.id).path) ? Downloads.cover(book.id) : plex.art(book)) { $0.resizable().scaledToFill() }
                placeholder: { Image(systemName: "book.closed").font(.title).foregroundStyle(.secondary) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 4)
    }
}

struct LibraryView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @State private var offlineOnly = false
    @State private var books: [Item] = []
    @State private var series: [Series] = []
    @State private var search = ""
    @State private var sort = "Title"
    @State private var error: String?
    @State private var loading = true

    private var shown: [Item] {
        let local = downloads.saved.values.map(\.book)
        let source = offlineOnly || books.isEmpty ? local : books
        let found = source.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.author.localizedCaseInsensitiveContains(search) }
        return found.sorted {
            switch sort {
            case "Author": return ($0.author, $0.title) < ($1.author, $1.title)
            case "Recently added": return ($0.addedAt ?? 0) > ($1.addedAt ?? 0)
            default: return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
        }
    }

    var body: some View {
        TabView {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    let recent = player.marks.values
                        .filter { books.isEmpty || plex.known[$0.book.id] != nil || $0.book.folder != nil }
                        .sorted { $0.date > $1.date }
                    if search.isEmpty && !recent.isEmpty {
                        Text("Continue listening").font(.system(.title2, design: .serif, weight: .semibold))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(alignment: .top, spacing: 16) {
                                ForEach(recent, id: \.book.id) { m in
                                    let b = books.first { $0.id == m.book.id } ?? m.book
                                    tile(b, progress: m.progress).frame(width: 160)
                                        .contextMenu {
                                            Button("Resume", systemImage: "play.fill") { start(b) }
                                            Button("Start from beginning", systemImage: "backward.end") { start(b, at: 0) }
                                            Button("Mark as listened", systemImage: "checkmark.circle") { mark(b, played: true) }
                                            Button("Mark as unlistened", systemImage: "circle") { mark(b, played: false) }
                                            Button("Remove from Continue listening", systemImage: "xmark", role: .destructive) { player.dismiss(b.id) }
                                        }
                                }
                            }.padding(.bottom, 8)
                        }
                        Text("All books").font(.system(.title2, design: .serif, weight: .semibold))
                    }
                    if loading { ProgressView().frame(maxWidth: .infinity) }
                    if let error { Text(error); Button("Try again") { Task { await load() } } }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)], spacing: 22) {
                        ForEach(shown) { tile($0) }
                    }
                }.padding()
            }
            .navigationTitle("Library")
            .navigationDestination(for: Item.self) { BookView(book: $0) }
            .searchable(text: $search, prompt: "Title or author")
            .refreshable { await load() }
            .toolbar {
                Menu {
                    Toggle("Downloaded only", isOn: $offlineOnly)
                    Picker("Sort by", selection: $sort) { ForEach(["Title", "Author", "Recently added"], id: \.self) { Text($0) } }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
            }
            .task { await load() }
        }
        .modifier(MiniPlayer())
        .tabItem { Label("Library", systemImage: "books.vertical") }
        NavigationStack { SeriesList(series: series) }
            .modifier(MiniPlayer())
            .tabItem { Label("Series", systemImage: "list.number") }
        NavigationStack { BrowseView(title: "Collections", path: "/library/sections/\(plex.library ?? "")/collections") }
            .id(plex.library)
            .modifier(MiniPlayer())
            .tabItem { Label("Collections", systemImage: "square.stack") }
        NavigationStack { BrowseView(title: "Folders", path: "/library/sections/\(plex.library ?? "")/folder") }
            .id(plex.library)
            .modifier(MiniPlayer())
            .tabItem { Label("Folders", systemImage: "folder") }
        NavigationStack { SettingsView() }
            .modifier(MiniPlayer())
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .alert(player.notice ?? "", isPresented: Binding(get: { player.notice != nil }, set: { if !$0 { player.notice = nil } })) {}
        .onChange(of: plex.revision) { Task { await load() } }
    }
    private func tracks(_ b: Item) async throws -> [Item] {
        if let local = downloads.saved[b.id] { return local.tracks }
        return try await plex.tracks(b)
    }
    private func start(_ b: Item, at index: Int? = nil) {
        Task {
            do { player.play(b, tracks: try await tracks(b), plex: plex, at: index) }
            catch { player.notice = "Couldn’t load this book." }
        }
    }
    private func mark(_ b: Item, played: Bool) {
        Task {
            do {
                if player.book?.id == b.id { player.stop() }
                for t in try await tracks(b) { try await plex.setPlayed(played, track: t) }
                player.dismiss(b.id)
            } catch { player.notice = "Couldn’t update Plex. Check your connection." }
        }
    }
    private func tile(_ b: Item, progress: Double? = nil) -> some View {
        NavigationLink(value: b) {
            VStack(alignment: .leading, spacing: 6) {
                Cover(book: b)
                if let progress { ProgressView(value: progress) }
                Text(b.title).font(.system(.subheadline, design: .serif, weight: .semibold)).lineLimit(2)
                Text(b.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let place = b.place { Text(place).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
            }.multilineTextAlignment(.leading)
        }.buttonStyle(.plain)
    }
    private func load() async {
        do {
            let raw: [Item]
            do { raw = try await plex.books() }
            catch { try await plex.reconnect(); raw = try await plex.books() }
            (books, series) = Series.applyManual(Series.build(plex.renamed(raw), paths: (try? await plex.paths()) ?? [:]))
            plex.seriesNames = series.map(\.name)
            plex.known = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            error = nil
            player.update(plex.known)
            downloads.update(plex.known, plex: plex)
        } catch { self.error = "Can’t reach your server. Downloaded books still play." }
        loading = false
        await player.sync(plex, books: books)
    }
}

struct MiniPlayer: ViewModifier {
    @Environment(Player.self) private var player
    @State private var showPlayer = false
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) {
            if let book = player.book {
                HStack(spacing: 12) {
                    Cover(book: book).frame(width: 48)
                    VStack(alignment: .leading) {
                        Text(book.title).font(.subheadline.weight(.semibold))
                        Text(book.author).font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer()
                    Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 44) }
                }
                .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal)
                .onTapGesture { showPlayer = true }
            }
        }
        .sheet(isPresented: $showPlayer) { NowPlayingView().presentationDragIndicator(.visible) }
    }
}

struct BookView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    @State private var tracks: [Item] = []
    @State private var info: Item?
    @State private var inspecting: Item?
    @State private var error: String?

    private var current: Item { plex.known[book.id] ?? book }
    @State private var sheet: String?

    var body: some View {
        List {
            VStack(spacing: 10) {
                Cover(book: current).frame(maxWidth: 240)
                Text(current.title).font(.system(.title, design: .serif, weight: .bold))
                Text(current.author).foregroundStyle(.secondary)
                if let place = current.place { Text(place).font(.subheadline) }
                if let info {
                    if !info.series.isEmpty { Text(info.series).font(.subheadline) }
                    if !info.narrators.isEmpty { Text("Narrated by \(info.narrators)").font(.subheadline) }
                    Text([info.year.map(String.init), info.studio].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                Button { player.play(current, tracks: tracks, plex: plex) } label: {
                    Label(player.marks[book.id] == nil ? "Play" : "Resume", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(tracks.isEmpty)
                if let p = downloads.progress[book.id] {
                    ProgressView(value: p) { Text("Downloading") }
                    Button("Cancel download") { downloads.remove(book.id) }.buttonStyle(.borderless)
                } else if downloads.saved[book.id] != nil {
                    Button("Remove download", role: .destructive) { downloads.remove(book.id) }.buttonStyle(.borderless)
                } else {
                    Button("Download", systemImage: "arrow.down.circle") { downloads.start(book, tracks: tracks, plex: plex) }
                        .buttonStyle(.borderless).disabled(tracks.isEmpty)
                    if let e = downloads.error { Text(e).foregroundStyle(.red) }
                }
                if let s = info?.summary ?? current.summary, !s.isEmpty { Text(s).font(.system(.callout, design: .serif)).lineSpacing(3).multilineTextAlignment(.leading) }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity).listRowSeparator(.hidden)
            ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                HStack {
                Button { player.play(current, tracks: tracks, plex: plex, at: i) } label: {
                    HStack {
                        Text(book.folder == nil ? t.label(i + 1) : t.title).foregroundStyle(player.book?.id == book.id && player.index == i ? Color.accentColor : .primary)
                        Spacer()
                        Text(clock(Double(t.duration ?? 0) / 1000)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                    Button { inspecting = t } label: { Image(systemName: "info.circle") }.accessibilityLabel("File info")
                }.buttonStyle(.borderless)
            }
        }
        .listStyle(.plain).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if book.folder == nil {
                Menu {
                    Button("Add to collection", systemImage: "square.stack") { sheet = "collection" }
                    Button("Set series", systemImage: "list.number") { sheet = "series" }
                } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More")
            }
        }
        .sheet(isPresented: Binding(get: { sheet != nil }, set: { if !$0 { sheet = nil } })) {
            if sheet == "series" { SeriesSheet(book: current, names: plex.seriesNames) }
            else { CollectionSheet(book: current) }
        }
        .sheet(item: $inspecting) { InfoView(track: $0) }
        .task(id: plex.revision) {
            if book.folder == nil {
                Task { info = try? await plex.details(book) }
                Task { if let fresh = try? await plex.tracks(book) { player.adopt(book, tracks: fresh) } }
            }
            if let local = downloads.saved[book.id] { tracks = local.tracks; return }
            do { tracks = try await plex.tracks(book) }
            catch { self.error = "Couldn’t load chapters. Go back and try again." }
        }
    }
}

struct NowPlayingView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @State private var drag: Double?
    @AppStorage("skipBack") private var back = 15
    @AppStorage("skipForward") private var forward = 30

    var body: some View {
        if let book = player.book, player.tracks.indices.contains(player.index) {
            VStack(spacing: 22) {
                Spacer()
                Cover(book: book).frame(maxWidth: 340)
                VStack(spacing: 4) {
                    Text(book.title).font(.system(.title2, design: .serif, weight: .bold))
                    Text(book.folder == nil ? player.tracks[player.index].label(player.index + 1) : player.tracks[player.index].title).foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).lineLimit(2)
                VStack {
                    Slider(value: Binding(get: { drag ?? player.time }, set: { drag = $0 }), in: 0...max(player.length, 1)) { editing in
                        if !editing, let d = drag { player.seek(d); drag = nil }
                    }
                    HStack {
                        Text(clock(drag ?? player.time)); Spacer(); Text("-" + clock(player.length - (drag ?? player.time)))
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 28) {
                    control("backward.end.fill", "Previous chapter") { player.load(player.index - 1) }
                    control("gobackward.\(back)", "Back \(back) seconds") { player.skip(-Double(back)) }
                    control(player.playing ? "pause.circle.fill" : "play.circle.fill", "Play or pause", size: 68) { player.toggle() }
                    control("goforward.\(forward)", "Forward \(forward) seconds") { player.skip(Double(forward)) }
                    control("forward.end.fill", "Next chapter") { player.load(player.index + 1) }
                }
                HStack {
                    Menu("\(player.speed.formatted())× speed") {
                        ForEach([0.8, 1, 1.15, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { s in Button("\(s.formatted())×") { player.setSpeed(s) } }
                    }
                    Spacer()
                    Menu {
                        ForEach([15, 30, 45, 60], id: \.self) { m in Button("\(m) minutes") { player.sleepAt = Date() + Double(m * 60) } }
                        Button("Off") { player.sleepAt = nil }
                    } label: {
                        Label(player.sleepAt.map { "Until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Sleep timer", systemImage: "moon.zzz")
                    }
                }
                Spacer()
            }
            .padding(28)
            .background { Cover(book: book).scaledToFill().blur(radius: 80).opacity(0.35).ignoresSafeArea() }
        }
    }
    private func control(_ icon: String, _ label: String, size: CGFloat = 26, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size)) }.accessibilityLabel(label)
    }
}

func clock(_ s: Double) -> String {
    Duration.seconds(max(s, 0)).formatted(.time(pattern: s >= 3600 ? .hourMinuteSecond : .minuteSecond))
}
