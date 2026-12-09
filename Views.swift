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
    @State private var showSettings = false
    @State private var sort = "Title"
    @State private var error: String?
    @State private var loading = true

    private func matches(_ b: Item) -> Bool {
        let text = "\(b.title) \(b.author) \(b.place ?? "") \(b.summary ?? "") \(plex.searchText[b.id] ?? "")"
        let words = search.split(separator: " ").map(String.init)
        let key = words.filter { !["the", "of", "a", "and"].contains($0.lowercased()) }
        return (key.isEmpty ? words : key).allSatisfy { text.localizedStandardContains($0) }
    }
    private func index() async {
        var text = ((try? await plex.paths()) ?? [:]).mapValues { $0.first?.file ?? "" }
        for c in (try? await plex.browse("/library/sections/\(plex.library ?? "")/collections")) ?? [] {
            for n in (try? await plex.browse(c.key)) ?? [] {
                if let id = n.ratingKey { text[id, default: ""] += " " + c.title }
            }
        }
        plex.searchText = text
    }
    private var shown: [Item] {
        let local = downloads.saved.values.map(\.book)
        let source = offlineOnly || books.isEmpty ? local : books
        let found = source.filter { search.isEmpty || matches($0) }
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
                                    tile(b, progress: m.progress, recent: true).frame(width: 160)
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
            .sheet(isPresented: $showSettings) {
                NavigationStack { SettingsView().toolbar { Button("Done") { showSettings = false } } }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Downloaded only", isOn: $offlineOnly)
                    Picker("Sort by", selection: $sort) { ForEach(["Title", "Author", "Recently added"], id: \.self) { Text($0) } }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                }
            }
            .task { await load() }
        }
        .modifier(MiniPlayer())
        .tabItem { Label("Library", systemImage: "books.vertical") }
        NavigationStack { BrowseView(title: "Collections", path: "/library/sections/\(plex.library ?? "")/collections") }
            .id("collections-" + (plex.library ?? ""))
            .modifier(MiniPlayer())
            .tabItem { Label("Collections", systemImage: "square.stack") }
        if plex.isOwner {
        NavigationStack { BrowseView(title: "Folders", path: "/library/sections/\(plex.library ?? "")/folder") }
            .id("folders-" + (plex.library ?? ""))
            .modifier(MiniPlayer())
            .tabItem { Label("Folders", systemImage: "folder") }
        }
        }
        .alert(player.notice ?? "", isPresented: Binding(get: { player.notice != nil }, set: { if !$0 { player.notice = nil } })) {}
        .onChange(of: plex.revision) { Task { await load() } }
    }
    private func tile(_ b: Item, progress: Double? = nil, recent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: b) { Cover(book: b) }
            NavigationLink(value: b) {
                VStack(alignment: .leading, spacing: 6) {
                    if let progress { ProgressView(value: progress) }
                    Text(b.title).font(.system(.subheadline, design: .serif, weight: .semibold)).lineLimit(2)
                    Text(b.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let place = b.place { Text(place).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                }.multilineTextAlignment(.leading)
            }
        }
        .buttonStyle(.plain)
        .modifier(BookActions(book: b, recent: recent))
    }
    private func load() async {
        do {
            let raw: [Item]
            do { raw = try await plex.books() }
            catch { try await plex.reconnect(); raw = try await plex.books() }
            (books, series) = Series.build(plex.renamed(raw), paths: (try? await plex.paths()) ?? [:])
            plex.suggestions = series
            plex.known = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            error = nil
            player.update(plex.known)
            downloads.update(plex.known, plex: plex)
        } catch { self.error = "Can’t reach your server. Downloaded books still play." }
        loading = false
        if let id = UserDefaults.standard.string(forKey: "server"), let s = try? await plex.servers().first(where: { $0.id == id }) {
            plex.isOwner = s.owned == true
            UserDefaults.standard.set(plex.isOwner, forKey: "owner")
        }
        await index()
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
    @State private var inspecting: Item?
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    @State private var tracks: [Item] = []
    @State private var info: Item?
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
                if let s = info?.summary ?? current.summary, !s.isEmpty { Text(rich(s)).font(.system(.callout, design: .serif)).lineSpacing(3).multilineTextAlignment(.leading) }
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
                    if plex.isOwner { Button { inspecting = t } label: { Image(systemName: "info.circle") }.accessibilityLabel("File info") }
                }.buttonStyle(.borderless)
            }
        }
        .listStyle(.plain).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu { BookMenu(book: current, sheet: $sheet) }
            label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More")
        }
        .modifier(BookSheets(book: current, sheet: $sheet))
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
    @State private var panel: String?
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
                        if !editing, let d = drag { player.remember(); player.seek(d); drag = nil }
                    }
                    HStack {
                        Text(clock(drag ?? player.time)); Spacer(); Text("-" + clock(player.length - (drag ?? player.time)))
                    }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                HStack(spacing: 28) {
                    control("backward.end.fill", "Previous chapter") { player.remember(); player.load(player.index - 1) }
                    control("gobackward.\(back)", "Back \(back) seconds") { player.skip(-Double(back)) }
                    control(player.playing ? "pause.circle.fill" : "play.circle.fill", "Play or pause", size: 68) { player.toggle() }
                    control("goforward.\(forward)", "Forward \(forward) seconds") { player.skip(Double(forward)) }
                    control("forward.end.fill", "Next chapter") { player.remember(); player.load(player.index + 1) }
                }
                HStack {
                    Menu("\(player.speed.formatted())× speed") {
                        ForEach([0.8, 1, 1.15, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { s in Button("\(s.formatted())×") { player.setSpeed(s) } }
                    }
                    Spacer()
                    AirPlayButton().frame(width: 40, height: 40)
                    Menu {
                        Button("Listening log", systemImage: "clock.arrow.circlepath") { panel = "log" }
                        Button("Car mode", systemImage: "car") { panel = "car" }
                    } label: { Image(systemName: "ellipsis.circle").font(.title2) }.accessibilityLabel("Options")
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
            .overlay(alignment: .bottom) { Label(player.output, systemImage: "hifispeaker").font(.caption).foregroundStyle(.secondary).padding(.bottom, 8) }
            .padding(28)
            .sheet(isPresented: Binding(get: { panel == "log" }, set: { if !$0 { panel = nil } })) { LogView() }
            .fullScreenCover(isPresented: Binding(get: { panel == "car" }, set: { if !$0 { panel = nil } })) { CarMode() }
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
