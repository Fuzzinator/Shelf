import SwiftUI

@main struct ShelfApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // Shared with Siri and Shortcuts, which can start playback before the app has opened.
    @State private var store = Services.store
    @State private var player = Services.player
    @State private var downloads = Services.downloads
    @AppStorage("theme") private var theme = "system"
    init() {
        // Keep cover art on the phone instead of fetching it again each time a screen appears.
        URLCache.shared = URLCache(memoryCapacity: 50_000_000, diskCapacity: 300_000_000)
        // Set up here because a widget button can launch Shelf in the background, with no screens.
        MainActor.assumeIsolated { WidgetSync.connect() }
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
                if store.server.isReady { LibraryView() } else { SetupView() }
            }
            .environment(store).environment(player).environment(downloads)
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .tint(palette[accent])
            .onAppear { applyTint() }
            .onChange(of: accent) { applyTint(); player.refresh() }
        }
    }
}

struct SetupView: View {
    @Environment(LibraryStore.self) private var store
    private var plex: PlexServer { store.plex }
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
                        ForEach(libraries) { l in Button(l.title) { store.choose(l) } }
                    }
                }
                if libraries.isEmpty {
                    Section { NavigationLink("Sign in to Audiobookshelf") { AudiobookshelfSignIn() } }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
                if plex.accountToken != nil { Button("Sign out", role: .destructive) { store.signOut() } }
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
    @Environment(LibraryStore.self) private var store
    let book: Item
    var body: some View {
        Color.secondary.opacity(0.15).aspectRatio(1, contentMode: .fit)
            .overlay {
                AsyncImage(url: FileManager.default.fileExists(atPath: Downloads.cover(book.id).path) ? Downloads.cover(book.id) : store.server.artURL(book)) { $0.resizable().scaledToFill() }
                placeholder: { Image(systemName: "book.closed").font(.title).foregroundStyle(.secondary) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .shadow(color: .black.opacity(0.2), radius: 6, y: 4)
    }
}

struct LibraryView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("offline") private var offline = false
    @State private var askOffline = false   // "You're offline. Turn on offline mode?"
    @State private var askOnline = false    // "You're back online. Turn it off?"
    @State private var asked = false        // asked already while this connection is down
    @State private var books: [Item] = []
    @State private var series: [Series] = []
    @State private var search = ""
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
        var lists: [[String]] = []
        for c in (try? await store.server.browse(store.server.collectionsPath)) ?? [] {
            var list: [String] = []
            for n in (try? await store.server.browse(c.key)) ?? [] {
                if let id = n.ratingKey { text[id, default: ""] += " " + c.title; members.insert(id); list.append(id) }
            }
            lists.append(list)
        }
        store.searchText = text
        store.collected = members
        store.collectionBooks = lists
    }
    var body: some View {
        TabView(selection: $tab) {
        HomeView(reload: load)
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
            BrowseView(title: "Collections", path: store.server.collectionsPath, showDownloads: true)
                .navigationDestination(for: Item.self) { BookView(book: $0) }
                .navigationDestination(for: BrowseRoute.self) { BrowseView(title: $0.title, path: $0.path) }
        }
            .id("collections-\(store.server.libraryID)-\(resets[2])")
            .modifier(MiniPlayer())
            .tabItem { Label("Collections", systemImage: "square.stack") }
            .tag(2)
        NavigationStack {
            SettingsView()
                .navigationDestination(for: Item.self) { BookView(book: $0) }
                .navigationDestination(for: BrowseRoute.self) { BrowseView(title: $0.title, path: $0.path) }
        }
            .id("settings-\(resets[3])")
            .modifier(MiniPlayer())
            .tabItem { Label("Settings", systemImage: "gearshape") }
            .tag(3)
        }
        .id(store.sourceID)   // a different library starts every tab fresh
        .onAppear { player.refresh() }
        .alert(player.notice ?? "", isPresented: Binding(get: { player.notice != nil }, set: { if !$0 { player.notice = nil } })) {}
        .task(id: store.sourceID) { books = []; series = []; loading = true; await load() }
        .onChange(of: phase) {
            if phase == .active {
                player.refresh()
                downloads.trimIfLow(player)
                Task { await player.sync(store, books: Array(store.known.values), force: false) }
            }
        }
        .alert("Remove this download?", isPresented: Binding(get: { player.removal != nil }, set: { if !$0 { player.removal = nil } }), presenting: player.removal) { b in
            Button("Remove", role: .destructive) { downloads.remove(b.id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Are you sure you want to delete the download of \($0.title)? This cannot be undone.") }
        .onChange(of: store.revision) { Task { await load() } }
        .onChange(of: Net.shared.generation) {
            // A different network means a different address for your server.
            store.server.stale()
            Task { await store.server.validate() }
        }
        .onChange(of: Net.shared.online) { _, online in
            if online {
                asked = false
                if offline && Prefs.d.bool(forKey: "offlineFromPrompt") { askOnline = true }
                else if !offline && store.known.isEmpty { Task { await load() } }
            } else {
                // Wait a moment, so a brief blip while switching networks doesn't ask.
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if !Net.shared.online { offerOffline() }
                }
            }
        }
        .onChange(of: offline) {
            if !offline { Prefs.d.set(false, forKey: "offlineFromPrompt") }
            Task { await load() }
        }
        .alert("You’re offline", isPresented: $askOffline) {
            Button("Turn On Offline Mode") { Prefs.d.set(true, forKey: "offlineFromPrompt"); offline = true }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Shelf can’t reach the internet or your server. Offline mode shows your downloaded books and stops trying to connect. You can change it any time in Settings.")
        }
        .alert("You’re back online", isPresented: $askOnline) {
            Button("Turn Off Offline Mode") { offline = false }
            Button("Stay Offline", role: .cancel) {}
        } message: {
            Text("Turn off offline mode to see your whole library and sync your listening progress?")
        }
    }
    // Asks once per lost connection. Returns false if it didn't ask.
    @discardableResult private func offerOffline() -> Bool {
        guard !offline, !asked else { return false }
        asked = true
        askOffline = true
        return true
    }
    private func load() async {
        if offline {
            // Only what's on the phone: downloaded books, and no requests to the server.
            books = downloads.saved.values.map(\.book); series = []
            store.known = [:]; store.suggestions = []; store.searchText = [:]; store.collected = []
            error = nil; loading = false
            return
        }
        // Every track's file path, kept from last time and refreshed below (it can be several megabytes).
        var paths = store.cachedPaths()
        do {
            let raw = try await store.server.books()
            store.authorNames = Dictionary(raw.compactMap { b in b.parentRatingKey.flatMap { id in b.parentTitle.map { (id, $0) } } },
                                          uniquingKeysWith: { a, _ in a })
            func publish() {
                (books, series) = Series.build(store.renamed(raw), paths: paths)
                store.suggestions = series
                store.known = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                error = nil; asked = false
                player.update(store.known)
            }
            publish()
            // So Siri can find books by name, even before Shelf has loaded the library.
            Catalog.save(books, source: store.sourceID)
            ShelfShortcuts.updateAppShortcutParameters()
            downloads.resume(server: store.server)
            downloads.update(store.known, server: store.server)
            loading = false
            // The library shows first. The fresh file list comes after, and rebuilds series when it arrives.
            // Low data mode keeps the one it already has.
            if !Mode.lowData, let fresh = try? await store.freshPaths() { paths = fresh; publish() }
        } catch { if !offline && !offerOffline() { player.notice = "Can’t reach your server. Downloaded books still play." } }
        loading = false
        await store.server.refreshAccount()
        store.remember(title: try? await store.server.libraries().first { $0.id == store.server.libraryID }?.title)
        await index(paths)
        await player.sync(store, books: books, force: true)
    }
}

struct MiniPlayer: ViewModifier {
    @State private var showPlayer = false
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) { MiniPlayerBar { showPlayer = true } }
        .sheet(isPresented: $showPlayer) { NowPlayingView().presentationDragIndicator(.visible) }
    }
}

// Its own view, so it redraws whenever playback changes, however playback was started.
struct MiniPlayerBar: View {
    @Environment(Player.self) private var player
    let open: () -> Void
    var body: some View {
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
            .onTapGesture { open() }
        }
    }
}

struct BookView: View {
    @State private var inspecting: Item?
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    let book: Item
    @State private var tracks: [Item] = []
    @State private var info: Item?
    @State private var error: String?

    private var current: Item { store.known[book.id] ?? book }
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
                Button { player.play(current, tracks: tracks, store: store) } label: {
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
                    Button("Download", systemImage: "arrow.down.circle") { downloads.start(book, tracks: tracks, server: store.server) }
                        .buttonStyle(.borderless).disabled(tracks.isEmpty)
                    if let e = downloads.error { Text(e).foregroundStyle(.red) }
                }
                if let count = player.bookmarks[book.id]?.count {
                    Button("Bookmarks (\(count))", systemImage: "bookmark") { sheet = "bookmarks" }.buttonStyle(.borderless)
                }
                if let s = info?.summary ?? current.summary, !s.isEmpty { Text(rich(s)).font(.system(.callout, design: .serif)).lineSpacing(3).multilineTextAlignment(.leading) }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity).listRowSeparator(.hidden)
            ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                HStack {
                Button { player.play(current, tracks: tracks, store: store, at: i) } label: {
                    HStack {
                        Text(book.folder == nil ? t.label(i + 1) : t.title).foregroundStyle(player.book?.id == book.id && player.index == i ? Color(UIColor.tintColor) : .primary)
                        Spacer()
                        Text(clock(Double(t.duration ?? 0) / 1000)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                    if store.isOwner { Button { inspecting = t } label: { Image(systemName: "info.circle") }.accessibilityLabel("File info") }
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
        .task(id: store.revision) {
            if book.folder == nil {
                Task { info = try? await store.server.details(book.id) }
                Task { if let fresh = try? await store.server.tracks(book) { await player.adopt(book, tracks: fresh, server: store.server) } }
            }
            if let local = downloads.saved[book.id] { tracks = local.tracks; return }
            do { tracks = try await store.server.tracks(book) }
            catch { self.error = "Couldn’t load chapters. Go back and try again." }
        }
    }
}

struct NowPlayingView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @State private var drag: Double?
    @State private var panel: String?
    @State private var noting: PinnedSpot?

    var body: some View {
        if let book = player.book, player.tracks.indices.contains(player.index) {
            let back = player.skipBack, forward = player.skipForward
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
                // Saves the spot the moment you tap, so typing the note doesn't move it.
                Button("Bookmark", systemImage: "bookmark") { noting = player.addBookmark() }.buttonStyle(.bordered)
                HStack {
                    Menu("\(player.speed.formatted())× speed") {
                        ForEach(speedChoices, id: \.self) { s in Button("\(s.formatted())×") { player.setSpeed(s) } }
                    }
                    Spacer()
                    AirPlayButton().frame(width: 40, height: 40)
                    Menu {
                        Button("Bookmarks", systemImage: "bookmark") { panel = "bookmarks" }
                        Button("Playback settings", systemImage: "slider.horizontal.3") { panel = "prefs" }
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
            .sheet(isPresented: Binding(get: { panel == "bookmarks" }, set: { if !$0 { panel = nil } })) { BookmarksView(book: book) }
            .sheet(isPresented: Binding(get: { panel == "prefs" }, set: { if !$0 { panel = nil } })) { BookPrefsView(book: book) }
            .sheet(item: $noting) { NoteEditor(spot: $0) }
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
@MainActor func switchLibrary(to s: Source, store: LibraryStore, player: Player, downloads: Downloads) {
    guard s.id != store.sourceID else { return }
    let newServer = s.server != store.server.serverID
    if newServer { player.stop(); downloads.stopAll() }
    store.use(s)
    if newServer { player.loadSaved(); downloads.load() }
}

// The added libraries, grouped by server, for a menu.
struct SourceMenu: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    var body: some View {
        ForEach(store.serverGroups, id: \.self) { server in
            Section(store.sources.first { $0.server == server }?.serverName ?? "") {
                ForEach(store.sources.filter { $0.server == server }) { s in
                    Button { switchLibrary(to: s, store: store, player: player, downloads: downloads) } label: {
                        if s.id == store.sourceID { Label(s.libraryTitle, systemImage: "checkmark") } else { Text(s.libraryTitle) }
                    }
                }
            }
        }
    }
}

// Adds a library from any server you can reach, then switches to it.
struct AddSourceView: View {
    @Environment(LibraryStore.self) private var store
    private var plex: PlexServer { store.plex }
    @Environment(\.openURL) private var openURL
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
                if picked == nil {
                    Section { NavigationLink("Audiobookshelf server") { AudiobookshelfSignIn { dismiss() } } }
                }
                if let picked {
                    Section("Libraries on \(picked.name)") {
                        if libraries.isEmpty && !busy { Text("No music libraries on this server.").foregroundStyle(.secondary) }
                        ForEach(libraries) { l in
                            let added = store.sources.contains { $0.server == picked.id && $0.library == l.id }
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
                    Section("Plex servers") {
                        if plex.accountToken == nil {
                            Button("Sign in with Plex") { run { try await plex.signIn { openURL($0) }; servers = try await plex.servers() } }
                        }
                        ForEach(servers) { s in
                            Button { open(s) } label: {
                                HStack {
                                    Text(s.name).foregroundStyle(.primary); Spacer()
                                    if s.id == store.server.serverID { Text("Current").font(.caption).foregroundStyle(.secondary) }
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        if servers.isEmpty && !busy && plex.accountToken != nil { Text("No servers found on your Plex account.").foregroundStyle(.secondary) }
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Add a library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .task { if plex.accountToken != nil { run { servers = try await plex.servers() } } }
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
        store.sources.append(source)
        switchLibrary(to: source, store: store, player: player, downloads: downloads)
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

// Shown at the top of Home, Library and Collections while offline mode is on, in the accent color so it's
// hard to miss. Tapping it offers to turn offline mode off.
struct OfflineBanner: View {
    @AppStorage("offline") private var offline = false
    @State private var asking = false
    var body: some View {
        if offline {
            Button { asking = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "icloud.slash.fill").font(.body.weight(.semibold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Offline mode is on").font(.subheadline.weight(.semibold))
                        Text("Showing downloaded books · Tap to turn off").font(.caption).opacity(0.9)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.weight(.bold)).opacity(0.8)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.tint, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Offers to turn off offline mode")
            .padding(.horizontal).padding(.vertical, 6)
            .background(.background)
            .confirmationDialog("Turn off offline mode?", isPresented: $asking, titleVisibility: .visible) {
                Button("Turn Off Offline Mode") { offline = false }
                Button("Stay Offline", role: .cancel) {}
            } message: {
                Text("Shelf will reconnect to your server, show your whole library and sync your listening progress.")
            }
        }
    }
}
