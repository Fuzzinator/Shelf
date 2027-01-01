import SwiftUI

@main struct TaleholdApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // Shared with Siri and Shortcuts, which can start playback before the app has opened.
    @State private var store = Services.store
    @State private var player = Services.player
    @State private var downloads = Services.downloads
    @AppStorage("theme") private var theme = "system"
    init() {
        // Keep cover art on the phone instead of fetching it again each time a screen appears.
        URLCache.shared = URLCache(memoryCapacity: 50_000_000, diskCapacity: 300_000_000)
        // Set up here because a widget button can launch Talehold in the background, with no screens.
        MainActor.assumeIsolated { Log.start(); WidgetSync.connect() }
    }
    @AppStorage("accent") private var accent = "Plum"
    @Environment(\.scenePhase) private var scenePhase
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
            .modifier(AccessibilityStyle())
            .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
            .tint(palette[accent])
            .onAppear { applyTint(); CriticalPrompt.showIfPending(); CloudSync.shared.start() }
            .onChange(of: accent) { applyTint(); player.refresh() }
            .onChange(of: scenePhase) { Log.scene(scenePhase); CloudSync.shared.later() }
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
                    Section {
                        NavigationLink("Sign in to Audiobookshelf") { AudiobookshelfSignIn() }
                        NavigationLink("Sign in to Storyteller") { StorytellerSignIn() }
                    }
                }
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
                if plex.accountToken != nil { Button("Sign out", role: .destructive) { store.signOut() } }
            }
            .navigationTitle("Talehold")
            .task { if plex.accountToken != nil { run { servers = try await plex.servers() } } }
        }
    }
    private func run(_ work: @escaping () async throws -> Void) {
        Task {
            busy = true; error = nil
            do { try await work() } catch { Log.error(.account, "Plex setup step failed: \(Log.describe(error))"); self.error = "Couldn’t reach Plex. \(error.localizedDescription)" }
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
                CoverImage(url: FileManager.default.fileExists(atPath: Downloads.cover(book.id).path) ? Downloads.cover(book.id) : store.server.artURL(book))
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
    @AppStorage("autoRefresh") private var autoRefresh = true
    @State private var askOffline = false   // "You're offline. Turn on offline mode?"
    @State private var askOnline = false    // "You're back online. Turn it off?"
    @State private var asked = false        // asked already while this connection is down
    @State private var books: [Item] = []
    @State private var series: [Series] = []
    @State private var search = ""
    @AppStorage("accent") private var accent = "Plum"
    @State private var resets = [0, 0, 0, 0]
    @State private var tab = 0   // explicit, so rebuilding a tab can't bounce you to Home. 4 is Stats, on iPad.
    @AppStorage("simpleView") private var simple = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var phase
    @State private var sort = "Title"
    @State private var error: String?
    @State private var loading = true

    private func index(_ paths: [String: [(file: String, title: String)]]) async {
        var text = paths.mapValues { $0.first?.file ?? "" }
        var members: Set<String> = []
        var lists: [[String]] = []
        var names: [String] = []
        var keys: [String] = []
        for c in (try? await store.server.browse(store.server.collectionsPath)) ?? [] {
            var list: [String] = []
            for n in (try? await store.server.browse(c.key)) ?? [] {
                if let id = n.ratingKey { text[id, default: ""] += " " + c.title; members.insert(id); list.append(id) }
            }
            lists.append(list)
            names.append(c.title)
            keys.append(c.key)
        }
        store.searchText = text
        store.collected = members
        store.collectionBooks = lists
        store.collectionNames = names
        store.collectionKeys = keys
    }
    private var tabs: some View {
        TabView(selection: Binding(get: { tab == 4 ? 3 : tab }, set: { tab = $0 })) {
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
        if !simple {
        NavigationStack {
            BrowseView(title: "Collections", path: store.server.collectionsPath, showDownloads: true)
                .navigationDestination(for: Item.self) { BookView(book: $0) }
                .navigationDestination(for: DownloadsRoute.self) { DownloadsView(list: false, onlyCollected: $0.onlyCollected) }
                .navigationDestination(for: BrowseRoute.self) { BrowseView(title: $0.title, path: $0.path) }
        }
            .id("collections-\(store.server.libraryID)-\(resets[2])")
            .modifier(MiniPlayer())
            .tabItem { Label("Collections", systemImage: "square.stack") }
            .tag(2)
        }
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
    }
    // The same four places as a sidebar, for wide screens.
    private var sidebar: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding<Int?>(get: { tab }, set: { tab = $0 ?? 0 })) {
                Section {
                    Label("Home", systemImage: "house").tag(0)
                    Label("Library", systemImage: "books.vertical").tag(1)
                    if !simple { Label("Collections", systemImage: "square.stack").tag(2) }
                }
                Section {
                    if !simple { Label("Listening stats", systemImage: "chart.bar").tag(4) }
                    Label("Settings", systemImage: "gearshape").tag(3)
                }
            }
            .navigationTitle("Talehold")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 300)
            .safeAreaInset(edge: .bottom) { SidebarPlayer() }
        } detail: {
            switch tab {
            case 1: LibraryTab(reload: load).id(resets[1])
            case 2:
                NavigationStack {
                    BrowseView(title: "Collections", path: store.server.collectionsPath, showDownloads: true)
                        .navigationDestination(for: Item.self) { BookView(book: $0) }
                        .navigationDestination(for: DownloadsRoute.self) { DownloadsView(list: false, onlyCollected: $0.onlyCollected) }
                        .navigationDestination(for: BrowseRoute.self) { BrowseView(title: $0.title, path: $0.path) }
                }.id("collections-\(store.server.libraryID)-\(resets[2])")
            case 3:
                NavigationStack {
                    SettingsView()
                        .navigationDestination(for: Item.self) { BookView(book: $0) }
                        .navigationDestination(for: BrowseRoute.self) { BrowseView(title: $0.title, path: $0.path) }
                }.id("settings-\(resets[3])")
            case 4: NavigationStack { StatsView() }
            default: HomeView(reload: load).id(resets[0])
            }
        }
        .navigationSplitViewStyle(.balanced)
    }
    private var screens: some View {
        Group { if sizeClass == .regular { sidebar } else { tabs } }
        .id(store.sourceID)   // a different library starts every tab fresh
        // Collections and Stats aren't in Simple view, so don't stay on a tab that just went away.
        .onChange(of: simple) { if simple && (tab == 2 || tab == 4) { tab = 0 } }
        .onAppear { player.refresh() }
        .alert(player.notice ?? "", isPresented: Binding(get: { player.notice != nil }, set: { if !$0 { player.notice = nil } })) {}
        .onChange(of: store.mergeCount) { reloadSaved() }
        .task(id: store.reloadKey) { await startOver() }
    }
    private var refreshing: some View {
        screens
        .onChange(of: phase) {
            if phase == .active {
                player.refresh()
                downloads.trimIfLow(player)
                Task { await player.sync(store, books: Array(store.known.values), force: false) }
                refreshIfDue()
            }
        }
        // While Talehold stays open, look for new books now and then.
        .task(id: autoRefresh) {
            while autoRefresh && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15 * 60))
                if phase == .active { refreshIfDue() }
            }
        }
        .alert("Remove this download?", isPresented: Binding(get: { player.removal != nil }, set: { if !$0 { player.removal = nil } }), presenting: player.removal) { b in
            Button("Remove", role: .destructive) { downloads.remove(b.id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Are you sure you want to delete the download of \($0.title)? This cannot be undone.") }
        .onChange(of: store.revision) { Task { await load() } }
    }
    private var watchingNetwork: some View {
        refreshing
        .onChange(of: Net.shared.generation) {
            // A different network means a different address for your server.
            store.server.stale()
            Task { await store.server.validate() }
        }
        .onChange(of: Net.shared.online) { _, online in connectionChanged(online) }
        .onChange(of: offline) {
            if !offline { Prefs.d.set(false, forKey: "offlineFromPrompt") }
            Task { await load() }
        }
    }
    var body: some View {
        watchingNetwork
        .alert("You’re offline", isPresented: $askOffline) {
            Button("Turn On Offline Mode") { Prefs.d.set(true, forKey: "offlineFromPrompt"); offline = true }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Talehold can’t reach the internet. Offline mode shows your downloaded books and stops trying to connect. You can change it any time in Settings.")
        }
        .alert("You’re back online", isPresented: $askOnline) {
            Button("Turn Off Offline Mode") { offline = false }
            Button("Stay Offline", role: .cancel) {}
        } message: {
            Text("Turn off offline mode to see your whole library and sync your listening progress?")
        }
    }
    private func connectionChanged(_ online: Bool) {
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
    private func reloadSaved() {
        player.loadSaved()
        downloads.load()
    }
    private func startOver() async {
        ReadingList.shared.reload()
        EbookLibrary.shared.reload()
        books = []
        series = []
        loading = true
        await load()
    }
    // Settings › Automatic Library Refresh: reloads the library when it was last loaded a while ago.
    private func refreshIfDue() {
        guard autoRefresh, !offline, Net.shared.online, !loading else { return }
        guard Date().timeIntervalSince1970 - Prefs.d.double(forKey: "libraryRefreshed") > 15 * 60 else { return }
        Task { await load() }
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
            store.known = [:]; store.suggestions = []; store.searchText = [:]; store.collected = []; store.languages = [:]
            error = nil; loading = false
            return
        }
        Prefs.d.set(Date().timeIntervalSince1970, forKey: "libraryRefreshed")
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
                store.noteLanguages(books)
                error = nil; asked = false
                player.update(store.known)
            }
            publish()
            // So Siri can find books by name, even before Talehold has loaded the library.
            Catalog.save(books, source: store.sourceID)
            TaleholdShortcuts.updateAppShortcutParameters()
            downloads.resume(server: store.server)
            downloads.update(store.known, server: store.server)
            loading = false
            // The library shows first. The fresh file list comes after, and rebuilds series when it arrives.
            // Low data mode keeps the one it already has.
            if !Mode.lowData, let fresh = try? await store.freshPaths() { paths = fresh; publish() }
        } catch {
            // A load that was replaced by a newer one hasn't failed.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            // A reply the app can't read means the server and Talehold disagree about the format; that's a bug, not a bad connection.
            if error is DecodingError { Log.critical(.library, "Couldn’t read the library the server sent: \(error)") }
            else { Log.error(.library, "Loading the library failed: \(Log.describe(error))") }
            // Only say "offline" when the phone really is. Otherwise it's the server that didn't answer.
            if !offline && (Net.shared.online || !offerOffline()) { player.notice = "Can’t reach your server. Downloaded books still play." }
        }
        loading = false
        await store.server.refreshAccount()
        store.remember(title: try? await store.server.libraries().first { $0.id == store.server.libraryID }?.title)
        await index(paths)
        await player.sync(store, books: books, force: true)
        await ReadingList.shared.sync(store.server)
    }
}

struct MiniPlayer: ViewModifier {
    @State private var showPlayer = false
    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .bottom) { MiniPlayerBar { showPlayer = true } }
            .modifier(PlayerPresentation(show: $showPlayer))
    }
}
struct PlayerPresentation: ViewModifier {
    @Binding var show: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { show && sizeClass != .regular }, set: { show = $0 })) {
                NowPlayingView().presentationDragIndicator(.visible)
            }
            .fullScreenCover(isPresented: Binding(get: { show && sizeClass == .regular }, set: { show = $0 })) { NowPlayingView() }
    }
}
// On iPad the mini player lives at the bottom of the sidebar.
struct SidebarPlayer: View {
    @State private var show = false
    var body: some View { MiniPlayerBar { show = true }.padding(.bottom, 8).modifier(PlayerPresentation(show: $show)) }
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
                Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title2).buffering(player.buffering).frame(width: 44, height: 44) }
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
    @State private var chapters: [String: [Chapter]] = [:]
    @State private var error: String?

    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage("simpleView") private var simple = false
    @AppStorage("whereWasI") private var whereWasI = true
    private var current: Item { store.known[book.id] ?? book }
    @State private var sheet: String?
    // This book is the one playing right now, so the button pauses it rather than starting it.
    private var playingThis: Bool { player.book?.id == book.id && player.playing }
    private var bufferingThis: Bool { player.book?.id == book.id && player.buffering }

    private var header: some View {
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
                Button {
                    if playingThis { player.toggle() } else { player.play(current, tracks: tracks, store: store) }
                } label: {
                    // A Label inside a List lines up its icon in a column, which pushes the text off center.
                    HStack(spacing: 6) {
                        if bufferingThis {
                            ProgressView().tint(.white)
                            Text("Buffering…")
                        } else {
                            Image(systemName: playingThis ? "pause.fill" : "play.fill")
                            Text(playingThis ? "Pause" : player.marks[book.id] == nil ? "Play" : "Resume")
                        }
                    }.font(simple ? Font.title2.weight(.semibold) : Font.body).frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(simple ? .extraLarge : .large).disabled(tracks.isEmpty && !playingThis)
                // Everything below is hidden in Simple view, which keeps only the big Resume button.
                if !simple {
                    actionRow
                    if let e = downloads.error, downloads.progress[book.id] == nil, downloads.saved[book.id] == nil {
                        Text(e).font(.footnote).foregroundStyle(.red)
                    }
                }
                if let s = info?.summary ?? current.summary, !s.isEmpty { Text(rich(s)).font(.system(.callout, design: .serif)).lineSpacing(3).multilineTextAlignment(.leading) }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity).listRowSeparator(.hidden)
    }
    @ViewBuilder private var trackRows: some View {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { i, t in
                if let list = chapters[t.id], list.count > 1 {
                    ForEach(Array(list.enumerated()), id: \.offset) { n, c in
                        ChapterRow(chapter: c, number: n, length: chapterLength(list, n, in: t),
                                   current: player.book?.id == book.id && player.index == i && player.span.number == n) {
                            if player.book?.id == book.id { player.jump(to: i, at: c.start) }
                            else { player.play(current, tracks: tracks, store: store, at: i, from: c.start) }
                        }
                    }
                } else {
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
    }

    // One quiet row under Resume: things you do to the book. Book info and the tools that need a saved
    // spot or the book's text live in a single Info menu, which isn't drawn when none of them apply.
    private var actionRow: some View {
        HStack(alignment: .top, spacing: 4) {
            downloadButton
            readingListButton
            EbookButton(book: current)
            bookTextMenu
        }
        .labelStyle(StackedLabel())
        .buttonStyle(.borderless)
        .padding(.top, 4)
    }

    @ViewBuilder private var downloadButton: some View {
        if let p = downloads.progress[book.id] {
            Menu {
                Button("Cancel download", role: .destructive) { downloads.remove(book.id) }
            } label: {
                VStack(spacing: 4) {
                    ZStack {
                        if p == 0 { ProgressView() } else { ProgressView(value: p).progressViewStyle(.circular) }
                    }.frame(height: 26)
                    Text(p == 0 ? "Starting…" : "\(Int(p * 100))%").font(.caption.monospacedDigit())
                }.frame(maxWidth: .infinity)
            }
            .accessibilityLabel(p == 0 ? "Starting download" : "Downloading \(Int(p * 100)) percent")
            .accessibilityHint("Opens a menu to cancel")
        } else if downloads.saved[book.id] != nil {
            Button { player.removal = current } label: { Label("Downloaded", systemImage: "checkmark.circle.fill") }
                .accessibilityHint("Removes the download")
        } else {
            Button { downloads.start(book, tracks: tracks, server: store.server) } label: { Label("Download", systemImage: "arrow.down.circle") }
                .disabled(tracks.isEmpty)
        }
    }

    private var readingListButton: some View {
        let listed = ReadingList.shared.contains(book.id)
        return Button {
            if listed { ReadingList.shared.remove(book.id) } else { ReadingList.shared.add(current) }
        } label: {
            Label(listed ? "On list" : "Reading list", systemImage: listed ? "checkmark.circle.fill" : "text.badge.plus")
        }
        .accessibilityLabel(listed ? "On your Reading List" : "Add to Reading List")
    }

    @ViewBuilder private var bookTextMenu: some View {
        let hasText = BookText.available(for: book.id)
        let recap = whereWasI && hasText && player.marks[book.id] != nil
        let bookmarks = player.bookmarks[book.id]?.count ?? 0
        let hasInfo = book.folder == nil
        if recap || hasText || bookmarks > 0 || hasInfo {
            Menu {
                if hasInfo { Button("Book info", systemImage: "info.circle") { sheet = "info" } }
                if recap { Button("Where was I?", systemImage: "text.book.closed") { sheet = "recap" } }
                if hasText { Button("Search in book", systemImage: "text.magnifyingglass") { sheet = "search" } }
                if bookmarks > 0 { Button("Bookmarks (\(bookmarks))", systemImage: "bookmark") { sheet = "bookmarks" } }
            } label: { Label("Info", systemImage: "info.circle") }
        }
    }

    var body: some View {
        Group {
            if sizeClass == .regular {
                HStack(alignment: .top, spacing: 0) {
                    ScrollView { header.padding() }.frame(width: 400)
                    Divider()
                    List { if !simple { trackRows } }.listStyle(.plain)
                }
            } else {
                List {
                    header
                    if !simple { trackRows }
                }.listStyle(.plain)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !simple {
                Menu { BookMenu(book: current, sheet: $sheet) }
                label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More")
            }
        }
        .modifier(BookSheets(book: current, sheet: $sheet))
        .sheet(item: $inspecting) { InfoView(track: $0) }
        .task(id: store.revision) {
            if book.folder == nil {
                Task { info = try? await store.server.details(book.id) }
                Task { if let fresh = try? await store.server.tracks(book) { await player.adopt(book, tracks: fresh, server: store.server) } }
            }
            if let local = downloads.saved[book.id] { tracks = local.tracks }
            else {
                do { tracks = try await store.server.tracks(book) }
                catch { self.error = "Couldn’t load chapters. Go back and try again." }
            }
            chapters = ChapterStore.load(book.id)
            chapters = await ChapterStore.fetch(book, tracks: tracks, server: store.server,
                                                network: !Mode.offline && !Mode.lowData && !Net.shared.expensive)
            if Prefs.d.bool(forKey: "autoEbooks") { await EbookLibrary.shared.autoLink(current) }
        }
    }
}

struct NowPlayingView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var drag: Double?
    @State private var holding = false   // a finger is on the progress bar
    @State private var panel: String?
    @State private var noting: PinnedSpot?
    @AppStorage("chapterTime") private var chapterTime = true   // redraws the bar when Use Chapter Time changes
    @AppStorage("simpleView") private var simple = false
    @AppStorage("whereWasI") private var whereWasI = true

    var body: some View {
        if let book = player.book, player.tracks.indices.contains(player.index) {
            GeometryReader { geo in
                // Side by side on a wide screen: the cover on one side, everything else on the other.
                let wide = geo.size.width > geo.size.height * 1.1
                VStack(spacing: 0) {
                    topBar(book)
                    if wide {
                        HStack(spacing: 56) {
                            Cover(book: book).frame(maxWidth: min(geo.size.height * 0.65, 440))
                            controls(book).frame(maxWidth: 440)
                        }.frame(maxHeight: .infinity)
                    } else {
                        Spacer(minLength: 8)
                        Cover(book: book).frame(maxWidth: geo.size.width > 600 ? 460 : 340)
                        Spacer(minLength: 16)
                        controls(book)
                        Spacer(minLength: 8)
                    }
                }
                .padding(.horizontal, 28).padding(.bottom, 16)
            }
            .sheet(isPresented: Binding(get: { panel == "chapters" }, set: { if !$0 { panel = nil } })) { ChapterList() }
            .sheet(isPresented: Binding(get: { panel == "log" }, set: { if !$0 { panel = nil } })) { LogView() }
            .sheet(isPresented: Binding(get: { panel == "bookmarks" }, set: { if !$0 { panel = nil } })) { BookmarksView(book: book) }
            .sheet(isPresented: Binding(get: { panel == "prefs" }, set: { if !$0 { panel = nil } })) { BookPrefsView(book: book) }
            .sheet(isPresented: Binding(get: { panel == "search" }, set: { if !$0 { panel = nil } })) { BookSearchView(book: book) }
            .sheet(isPresented: Binding(get: { panel == "recap" }, set: { if !$0 { panel = nil } })) { WhereWasIView(book: book) }
            .sheet(item: $noting) { NoteEditor(spot: $0) }
            .sheet(isPresented: Binding(get: { panel == "ebook" }, set: { if !$0 { panel = nil } })) {
                EbookSetup(book: book) { _ in
                    panel = nil
                    // The sheet has to finish closing before the reader can open.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { panel = "reader" }
                }
            }
            .fullScreenCover(isPresented: Binding(get: { panel == "reader" }, set: { if !$0 { panel = nil } })) {
                if let url = EbookLibrary.shared.url(for: book.id) { ReaderView(book: book, url: url) }
            }
            .fullScreenCover(isPresented: Binding(get: { panel == "live" }, set: { if !$0 { panel = nil } })) {
                LiveTextView(book: book, locale: Hearing.locale(for: BookLanguage.normalize(book.language) ?? store.languages[book.id]))
            }
            .fullScreenCover(isPresented: Binding(get: { panel == "car" }, set: { if !$0 { panel = nil } })) { CarMode() }
            .background { Cover(book: book).scaledToFill().blur(radius: 80).opacity(0.35).ignoresSafeArea() }
        }
    }

    // Close on one side and the less-used things on the other, so the controls below stay few.
    private func topBar(_ book: Item) -> some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }
                .accessibilityLabel("Close")
            Spacer()
            if !simple {
            Menu {
                Button("Read along", systemImage: "book") { panel = LiveText.preferred(book.id) ? "live" : EbookLibrary.shared.has(book.id) ? "reader" : "ebook" }
                Button("Chapters", systemImage: "list.bullet") { panel = "chapters" }
                Button("Bookmarks", systemImage: "bookmark") { panel = "bookmarks" }
                if BookText.available(for: book.id) {
                    Button("Search in book", systemImage: "text.magnifyingglass") { panel = "search" }
                    if whereWasI { Button("Where was I?", systemImage: "text.book.closed") { panel = "recap" } }
                }
                Button("Playback settings", systemImage: "slider.horizontal.3") { panel = "prefs" }
                Button("Listening log", systemImage: "clock.arrow.circlepath") { panel = "log" }
                Button("Car mode", systemImage: "car") { panel = "car" }
            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 44, height: 44) }
                .accessibilityLabel("Options")
            }
        }.foregroundStyle(.primary)
    }

    private func commitDrag() {
        guard let d = drag else { return }
        drag = nil
        player.remember(); player.seekShown(d)
    }
    private func controls(_ book: Item) -> some View {
        // The bar covers the chapter or the whole book, as set in Settings › Playback › Use Chapter Time.
        let _ = chapterTime
        let chapter = player.span, shown = player.shownTimes
        let elapsed = drag ?? shown.elapsed
        return VStack(spacing: 26) {
            heading(book, chapter)
            VStack(spacing: 4) {
                Slider(value: Binding(get: { elapsed }, set: { drag = $0 }), in: 0...max(shown.length, 1)) { editing in
                    holding = editing
                    if !editing { commitDrag() }
                }
                // iOS doesn't always say when a drag has ended, which left the bar showing a place the audio never went to.
                // So a position that stops changing is used anyway.
                .task(id: drag) {
                    guard drag != nil else { return }
                    try? await Task.sleep(for: .seconds(holding ? 1.5 : 0.3))
                    if !Task.isCancelled { commitDrag() }
                }
                HStack {
                    Text(clock(elapsed)); Spacer(); Text("-" + clock(shown.length - elapsed))
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                // The bar covers one chapter, so say where that leaves you in the book.
                if player.usesChapterTime && player.bookDuration > 0 {
                    let done = Int(min(max((player.bookSeconds ?? 0) / player.bookDuration, 0), 1) * 100)
                    Text(timeLeftText(player.bookLeftAtSpeed) + " in book · \(done)%")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary).padding(.top, 4)
                }
            }
            transport
            extras
            if showsRoute { Label(player.output, systemImage: "hifispeaker").font(.caption).foregroundStyle(.secondary) }
        }
    }

    // The title, with the chapter below it. The arrows step between chapters and the name opens the list.
    private func heading(_ book: Item, _ chapter: ChapterSpan) -> some View {
        VStack(spacing: 8) {
            Text(book.title).font(.system(.title2, design: .serif, weight: .bold)).lineLimit(2)
            HStack(spacing: 6) {
                Button { player.previousChapter() } label: { Image(systemName: "chevron.left").frame(width: 36, height: 36).contentShape(Rectangle()) }
                    .accessibilityLabel("Previous chapter")
                Button { panel = "chapters" } label: { Text(chapter.title).lineLimit(1) }
                    .accessibilityHint("Shows all chapters")
                Button { player.nextChapter() } label: { Image(systemName: "chevron.right").frame(width: 36, height: 36).contentShape(Rectangle()) }
                    .accessibilityLabel("Next chapter")
            }.font(.subheadline).foregroundStyle(.secondary).buttonStyle(.plain)
        }.multilineTextAlignment(.center)
    }

    private var transport: some View {
        let back = player.skipBack, forward = player.skipForward
        return HStack(spacing: simple ? 36 : 48) {
            control("gobackward.\(back)", "Back \(back) seconds", size: simple ? 44 : 32) { player.skip(-Double(back)) }
            control(player.playing ? "pause.circle.fill" : "play.circle.fill", "Play or pause", size: simple ? 100 : 76, busy: player.buffering) { player.toggle() }
            control("goforward.\(forward)", "Forward \(forward) seconds", size: simple ? 44 : 32) { player.skip(Double(forward)) }
        }
    }

    private var extras: some View {
        HStack {
            if !simple {
            Menu {
                ForEach(speedChoices, id: \.self) { s in Button("\(s.formatted())×") { player.setSpeed(s) } }
            } label: {
                Text("\(player.speed.formatted())×").font(.subheadline.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 56, minHeight: 34).background(.quaternary, in: Capsule())
            }.accessibilityLabel("Speed")
            Spacer()
            }
            Menu {
                if player.sleepOn { Button(sleepSummary) {}.disabled(true) }
                ForEach([15, 30, 45, 60], id: \.self) { m in Button("\(m) minutes") { player.sleep(minutes: m) } }
                Button("End of chapter") { player.sleepAtEndOfChapter() }
                if player.sleepOn { Button("Turn off", role: .destructive) { player.sleep(minutes: 0) } }
            } label: {
                Image(systemName: player.sleepOn ? "moon.zzz.fill" : "moon.zzz").font(.title3).frame(width: 44, height: 44)
                    .foregroundStyle(player.sleepOn ? Color(UIColor.tintColor) : Color.primary)
            }.accessibilityLabel("Sleep timer")
            Spacer()
            if !simple {
            // Saves the spot the moment you tap, so typing the note doesn't move it.
            Button { noting = player.addBookmark() } label: { Image(systemName: "bookmark").font(.title3).frame(width: 44, height: 44) }
                .accessibilityLabel("Add bookmark")
            Spacer()
            } else if let b = player.book, LiveText.preferred(b.id) || EbookLibrary.shared.has(b.id) {
                // Simple view keeps Read along, but only for a book that already has its text set up.
                Button { panel = LiveText.preferred(b.id) ? "live" : "reader" } label: {
                    Label("Read along", systemImage: "book").font(.headline).padding(.horizontal, 6)
                }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                Spacer()
            }
            AirPlayButton().frame(width: 44, height: 44)
        }.foregroundStyle(.primary)
    }

    private var sleepSummary: String {
        player.sleepAtChapterEnd ? "Stops at the end of the chapter"
            : player.sleepAt.map { "Stops at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
    }
    // Only worth saying when sound isn't coming from the phone itself.
    private var showsRoute: Bool {
        let name = player.output.lowercased()
        return !name.isEmpty && !["speaker", "receiver", "iphone", "ipad"].contains { name.contains($0) }
    }
    private func control(_ icon: String, _ label: String, size: CGFloat, busy: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: size)).buffering(busy) }
            .foregroundStyle(size > 40 ? Color(UIColor.tintColor) : Color.primary)
            .accessibilityLabel(busy ? "Buffering" : label)
    }
}

// A chapter runs until the next one starts, or to the end of its file.
func chapterLength(_ list: [Chapter], _ n: Int, in track: Item) -> Double {
    let end = n + 1 < list.count ? list[n + 1].start : Double(track.duration ?? 0) / 1000
    return max(end - list[n].start, 0)
}

struct ChapterRow: View {
    let chapter: Chapter
    let number: Int
    let length: Double
    let current: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack {
                Text(chapter.title.isEmpty ? "Chapter \(number + 1)" : chapter.title)
                    .foregroundStyle(current ? Color(UIColor.tintColor) : .primary)
                Spacer()
                Text(clock(length)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless)
    }
}

// Every chapter of the book that's playing, opened from Now Playing.
struct ChapterList: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    ForEach(Array(player.tracks.enumerated()), id: \.element.id) { i, t in
                        let list = player.chapters[t.id] ?? []
                        if list.count > 1 {
                            ForEach(Array(list.enumerated()), id: \.offset) { n, c in
                                ChapterRow(chapter: c, number: n, length: chapterLength(list, n, in: t),
                                           current: player.index == i && player.span.number == n) { player.jump(to: i, at: c.start); dismiss() }
                                    .id("\(i)-\(n)")
                            }
                        } else {
                            ChapterRow(chapter: Chapter(title: player.book?.folder == nil ? t.label(i + 1) : t.title, start: 0), number: i,
                                       length: Double(t.duration ?? 0) / 1000, current: player.index == i) { player.jump(to: i, at: 0); dismiss() }
                                .id("\(i)-0")
                        }
                    }
                }
                .onAppear { scroll.scrollTo("\(player.index)-\(player.span.number)", anchor: .center) }
            }
            .navigationTitle("Chapters").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

func clock(_ s: Double) -> String {
    Duration.seconds(max(s, 0)).formatted(.time(pattern: s >= 3600 ? .hourMinuteSecond : .minuteSecond))
}

// Switches to another added library. A different server also has its own positions and downloads,
// so playback and downloads in progress stop first.
@MainActor func switchLibrary(to s: Source, store: LibraryStore, player: Player, downloads: Downloads) {
    guard s.id != store.sourceID else { return }
    if store.isMerged || store.sources.count > 1 {
        if !store.isMerged { player.stop(); downloads.stopAll() }
        store.mergeIfNeeded()
        player.loadSaved(); downloads.load()
        return
    }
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
                    Section {
                        NavigationLink("Audiobookshelf server") { AudiobookshelfSignIn { dismiss() } }
                        NavigationLink("Storyteller server") { StorytellerSignIn { dismiss() } }
                        NavigationLink("Storyteller, for ebooks only") {
                            OPDSServerEditor(server: { var s = OPDSServer(); s.kind = .storyteller; return s }())
                        }
                    } footer: {
                        Text("Choose “for ebooks only” to keep listening from another library and use Storyteller just for its read-along ebooks.")
                    }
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
            do { try await work() } catch { Log.error(.account, "Server sign-in step failed: \(Log.describe(error))"); self.error = "Couldn’t reach that server. \(error.localizedDescription)" }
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
                Text("Talehold will reconnect to your server, show your whole library and sync your listening progress.")
            }
        }
    }
}


// Icon over a short caption, so a row of four actions stays compact and readable.
struct StackedLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.title3).frame(height: 26)
            configuration.title.font(.caption).lineLimit(1).minimumScaleFactor(0.8)
        }.frame(maxWidth: .infinity)
    }
}

// A spinner over a play button while the audio is on its way. The button still works, to cancel.
extension View {
    func buffering(_ busy: Bool) -> some View {
        opacity(busy ? 0.25 : 1).overlay { if busy { ProgressView().controlSize(.large).accessibilityLabel("Buffering") } }
    }
}
