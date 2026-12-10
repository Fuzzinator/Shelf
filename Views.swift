import SwiftUI

@main struct ShelfApp: App {
    @State private var plex = Plex()
    @State private var player = Player()
    @State private var downloads = Downloads()
    @AppStorage("theme") private var theme = "system"
    init() {
        // Keep cover art on the phone instead of fetching it again each time a screen appears.
        URLCache.shared = URLCache(memoryCapacity: 50_000_000, diskCapacity: 300_000_000)
    }
    @AppStorage("accent") private var accent = "Plum"
    // Also recolors the tab bar and toolbar buttons that are already on screen.
    private func applyTint() {
        let color = UIColor(palette[accent] ?? .blue)
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).forEach { $0.tintColor = color }
    }
    var body: some Scene {
        WindowGroup {
            Group {
                if plex.base != nil && plex.library != nil { LibraryView() } else { SetupView() }
            }
            .environment(plex).environment(player).environment(downloads)
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .tint(palette[accent])
            .onAppear { applyTint() }
            .onChange(of: accent) { applyTint() }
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
    @AppStorage("accent") private var accent = "Plum"
    @State private var resets = [0, 0, 0, 0]
    @State private var tab = 0   // explicit, so rebuilding a tab can't bounce you to Home
    @Environment(\.scenePhase) private var phase
    @State private var sort = "Title"
    @State private var error: String?
    @State private var loading = true

    private func index(_ paths: [String: [(file: String, title: String)]]) async {
        var text = paths.mapValues { $0.first?.file ?? "" }
        var members: Set<String> = []
        for c in (try? await plex.browse("/library/sections/\(plex.library ?? "")/collections")) ?? [] {
            for n in (try? await plex.browse(c.key)) ?? [] {
                if let id = n.ratingKey { text[id, default: ""] += " " + c.title; members.insert(id) }
            }
        }
        plex.searchText = text
        plex.collected = members
    }
    var body: some View {
        TabView(selection: $tab) {
        HomeView(settings: { showSettings = true }, reload: load)
            .id(resets[0])
            .background(TabTap { resets[$0] += 1 })
            .modifier(MiniPlayer())
            .tabItem { Label("Home", systemImage: "house") }
            .tag(0)
        LibraryTab(reload: load)
            .id(resets[1])
            .modifier(MiniPlayer())
            .tabItem { Label("Library", systemImage: "books.vertical") }
            .tag(1)
        NavigationStack {
            BrowseView(title: "Collections", path: "/library/sections/\(plex.library ?? "")/collections", showDownloads: true)
                .navigationDestination(for: Item.self) { BookView(book: $0) }
        }
            .id("collections-\(plex.library ?? "")-\(resets[2])")
            .modifier(MiniPlayer())
            .tabItem { Label("Collections", systemImage: "square.stack") }
            .tag(2)
        if plex.isOwner {
        NavigationStack {
            BrowseView(title: "Folders", path: "/library/sections/\(plex.library ?? "")/folder")
                .navigationDestination(for: Item.self) { BookView(book: $0) }
        }
            .id("folders-\(plex.library ?? "")-\(resets[3])")
            .modifier(MiniPlayer())
            .tabItem { Label("Folders", systemImage: "folder") }
            .tag(3)
        }
        }
        .id(plex.sourceID)   // a different library starts every tab fresh
        .alert(player.notice ?? "", isPresented: Binding(get: { player.notice != nil }, set: { if !$0 { player.notice = nil } })) {}
        .task(id: plex.sourceID) { books = []; series = []; loading = true; await load() }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView().toolbar { Button("Done") { showSettings = false } } }.tint(palette[accent])
        }
        .onChange(of: phase) { if phase == .active { Task { await player.sync(plex, books: Array(plex.known.values), force: false) } } }
        .alert("Remove this download?", isPresented: Binding(get: { player.removal != nil }, set: { if !$0 { player.removal = nil } }), presenting: player.removal) { b in
            Button("Remove", role: .destructive) { downloads.remove(b.id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Are you sure you want to delete the download of \($0.title)? This cannot be undone.") }
        .onChange(of: plex.revision) { Task { await load() } }
    }
    private func load() async {
        // Every track in the library, fetched once here and shared (it can be several megabytes).
        var paths: [String: [(file: String, title: String)]] = [:]
        do {
            let raw: [Item]
            do { raw = try await plex.books() }
            catch { try await plex.reconnect(); raw = try await plex.books() }
            paths = (try? await plex.paths()) ?? [:]
            (books, series) = Series.build(plex.renamed(raw), paths: paths)
            plex.suggestions = series
            plex.known = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            error = nil
            player.update(plex.known)
            downloads.update(plex.known, plex: plex)
        } catch { player.notice = "Can’t reach your server. Downloaded books still play." }
        loading = false
        if let s = try? await plex.servers().first(where: { $0.id == plex.server }) {
            plex.isOwner = s.owned == true
            UserDefaults.standard.set(plex.isOwner, forKey: "owner")
            UserDefaults.standard.set(s.name, forKey: "serverName")
        }
        plex.remember(title: try? await plex.libraries().first { $0.id == plex.library }?.title)
        await index(paths)
        await player.sync(plex, books: books, force: true)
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
                    // A Label inside a List lines up its icon in a column, which pushes the text off center.
                    HStack(spacing: 6) {
                        Image(systemName: "play.fill")
                        Text(player.marks[book.id] == nil ? "Play" : "Resume")
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(tracks.isEmpty)
                if let p = downloads.progress[book.id] {
                    ProgressView(value: p) { Text(p == 0 ? "Starting download…" : "Downloading \(Int(p * 100))%") }
                    Button("Cancel download") { downloads.remove(book.id) }.buttonStyle(.borderless)
                } else if downloads.saved[book.id] != nil {
                    Button("Remove download", role: .destructive) { player.removal = current }.buttonStyle(.borderless)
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
                        Text(book.folder == nil ? t.label(i + 1) : t.title).foregroundStyle(player.book?.id == book.id && player.index == i ? Color(UIColor.tintColor) : .primary)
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

// Switches to another added library. A different server also has its own positions and downloads,
// so playback and downloads in progress stop first.
@MainActor func switchLibrary(to s: Source, plex: Plex, player: Player, downloads: Downloads) {
    guard s.id != plex.sourceID else { return }
    let newServer = s.server != plex.server
    if newServer { player.stop(); downloads.stopAll() }
    plex.use(s)
    if newServer { player.loadSaved(); downloads.load() }
}

// The added libraries, grouped by server, for a menu.
struct SourceMenu: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    var body: some View {
        ForEach(plex.serverGroups, id: \.self) { server in
            Section(plex.sources.first { $0.server == server }?.serverName ?? "") {
                ForEach(plex.sources.filter { $0.server == server }) { s in
                    Button { switchLibrary(to: s, plex: plex, player: player, downloads: downloads) } label: {
                        if s.id == plex.sourceID { Label(s.libraryTitle, systemImage: "checkmark") } else { Text(s.libraryTitle) }
                    }
                }
            }
        }
    }
}

// Adds a library from any server you can reach, then switches to it.
struct AddSourceView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    @State private var servers: [Server] = []
    @State private var picked: Server?
    @State private var address: (URL, String)?
    @State private var libraries: [Library] = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if let picked {
                    Section("Libraries on \(picked.name)") {
                        if libraries.isEmpty && !busy { Text("No music libraries on this server.").foregroundStyle(.secondary) }
                        ForEach(libraries) { l in
                            let added = plex.sources.contains { $0.server == picked.id && $0.library == l.id }
                            Button { add(l, on: picked) } label: {
                                HStack {
                                    Text(l.title).foregroundStyle(added ? .secondary : .primary); Spacer()
                                    if added { Text("Added").font(.caption).foregroundStyle(.secondary) }
                                }
                            }.disabled(added)
                        }
                    }
                    Button("Choose another server") { self.picked = nil; libraries = []; address = nil }
                } else {
                    Section("Choose a server") {
                        ForEach(servers) { s in
                            Button { open(s) } label: {
                                HStack {
                                    Text(s.name).foregroundStyle(.primary); Spacer()
                                    if s.id == plex.server { Text("Current").font(.caption).foregroundStyle(.secondary) }
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        if servers.isEmpty && !busy { Text("No servers found on your Plex account.").foregroundStyle(.secondary) }
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Add a library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .task { run { servers = try await plex.servers() } }
        }
    }
    private func open(_ s: Server) {
        run {
            let found = try await plex.reach(s)
            libraries = try await plex.libraries(at: found.0, token: found.1)
            address = found; picked = s
        }
    }
    private func add(_ l: Library, on s: Server) {
        guard let address else { return }
        let source = Source(server: s.id, serverName: s.name, library: l.id, libraryTitle: l.title,
                            base: address.0, token: address.1, owned: s.owned == true)
        plex.sources.append(source)
        switchLibrary(to: source, plex: plex, player: player, downloads: downloads)
        dismiss()
    }
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            busy = true; error = nil
            do { try await work() } catch { self.error = "Couldn’t reach that server. \(error.localizedDescription)" }
            busy = false
        }
    }
}
