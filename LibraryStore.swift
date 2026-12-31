import Foundation
import Observation

// The app's view of your library: which server is in use, and what Talehold has learned about its books.
// None of this depends on the kind of server.
@MainActor @Observable final class LibraryStore {
    // Plex's own sign-in and server picking, for the setup screens.
    let plex: PlexServer
    let audiobookshelf = AudiobookshelfServer()
    let storyteller = StorytellerServer()
    // Whatever's serving the current library. Every request for books, audio or progress goes through this.
    private(set) var server: any BookServer

    var sources: [Source] = UserDefaults.standard.data(forKey: "sources").flatMap { try? JSONDecoder().decode([Source].self, from: $0) } ?? [] {
        didSet {
            UserDefaults.standard.set(try? JSONEncoder().encode(sources), forKey: "sources")
            let on = Set(sources.map(\.id))
            if offSources.contains(where: { on.contains($0.id) }) { offSources.removeAll { on.contains($0.id) } }
        }
    }
    // Libraries you know about but have turned off. Nothing is loaded from these.
    var offSources: [Source] = UserDefaults.standard.data(forKey: "offSources").flatMap { try? JSONDecoder().decode([Source].self, from: $0) } ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(offSources), forKey: "offSources") }
    }
    // Remembers a library found on a server, leaving it off.
    func discovered(_ s: Source) {
        if sources.contains(where: { $0.id == s.id }) { return }
        if let i = offSources.firstIndex(where: { $0.id == s.id }) { offSources[i] = s } else { offSources.append(s) }
    }
    // Turns libraries on or off. At least one always stays on.
    func setEnabled(_ list: [Source], _ on: Bool) {
        let ids = Set(list.map(\.id))
        if on {
            let have = Set(sources.map(\.id))
            sources += list.filter { !have.contains($0.id) }
        } else {
            let removed = sources.filter { ids.contains($0.id) }
            let kept = sources.filter { !ids.contains($0.id) }
            if removed.isEmpty || kept.isEmpty { return }
            sources = kept
            offSources += removed
        }
        mergeIfNeeded()
    }
    var sourceID: String { server.serverID + "/" + server.libraryID }
    var serverGroups: [String] { sources.map(\.server).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    var current: Source? { sources.first { $0.id == sourceID } }
    var isOwner: Bool { server.isOwner }

    var suggestions: [Series] = []
    var searchText: [String: String] = [:]
    var collected: Set<String> = []
    var collectionBooks: [[String]] = []   // each collection's books, in the collection's order
    var collectionNames: [String] = []     // in the same order
    var collectionKeys: [String] = []      // likewise, for looking up an order you've set
    var revision = 0   // bumped after an edit so screens reload
    var known: [String: Item] = [:]   // books with their cleaned titles
    var languages: [String: String] = [:]   // each book's language code, where it's known
    // Books skipped in Fix matches, kept per server. Held here, not in the screen, so every visit sees the same list.
    var skippedMatches: [String] = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
    func setSkipped(_ ids: [String]) {
        skippedMatches = ids
        UserDefaults.standard.set(ids, forKey: Scope.key("skippedMatches"))
    }

    init() {
        let plex = PlexServer()
        self.plex = plex
        server = plex
        plex.addressChanged = { [weak self] id, base, token in self?.moved(id, to: base, token: token) }
        let saved = UserDefaults.standard.string(forKey: "serverKind").flatMap(ServerKind.init) ?? .plex
        server = implementation(for: saved)
        mergeIfNeeded()
    }
    // With more than one library, everything goes through MergedServer. Once on, it stays on,
    // because progress and downloads now live there.
    var isMerged: Bool { server is MergedServer }
    private(set) var mergeCount = 0   // goes up when the set of merged libraries changes
    var reloadKey: String { sourceID + "-" + String(mergeCount) }   // screens start over when this changes
    func mergeIfNeeded() {
        guard sources.count > 1 || UserDefaults.standard.bool(forKey: "merged") else { return }
        UserDefaults.standard.set(true, forKey: "merged")
        MergedMigration.run(sources)
        UserDefaults.standard.set("all", forKey: "activeServer")
        Scope.server = "all"
        if let merged = server as? MergedServer { merged.reset() } else { server = MergedServer(self) }
        skippedMatches = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
        mergeCount += 1
        revision += 1
    }
    // Libraries switched on or off on another device.
    func adopt(_ on: [Source], off: [Source]) {
        offSources = off
        sources = on
        if !isMerged, let first = on.first, !on.contains(where: { $0.id == current?.id }) { use(first) } else { mergeIfNeeded() }
        revision += 1
    }
    func cloudRefresh(reload: Bool) {
        skippedMatches = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
        if reload { revision += 1 }
    }
    // A server instance for one library that leaves the app-wide settings alone.
    func detached(_ s: Source) -> any BookServer {
        switch s.kind ?? .plex {
        case .plex:
            let p = PlexServer()
            p.detached = true
            p.use(s)
            p.addressChanged = { [weak self] id, base, token in self?.moved(id, to: base, token: token) }
            return p
        case .audiobookshelf:
            let a = AudiobookshelfServer(); a.detached = true; a.use(s); return a
        case .storyteller:
            let t = StorytellerServer(); t.detached = true; t.use(s); return t
        }
    }
    // The one place that decides which API to use.
    private func implementation(for kind: ServerKind) -> any BookServer {
        switch kind {
        case .plex: return plex
        case .audiobookshelf: return audiobookshelf
        case .storyteller: return storyteller
        }
    }
    private func moved(_ serverID: String, to base: URL, token: String) {
        for i in sources.indices where sources[i].server == serverID && (sources[i].base != base || sources[i].token != token) {
            sources[i].base = base; sources[i].token = token
        }
    }

    func choose(_ l: Library) {
        Log.info(.library, "Chose a Plex library")
        plex.choose(l)
        server = plex
        UserDefaults.standard.set(server.kind.rawValue, forKey: "serverKind")
        UserDefaults.standard.set(server.serverID, forKey: "activeServer")
        remember(title: l.title)
        mergeIfNeeded()
    }
    // Saves (or refreshes) the library in use in the list of added libraries.
    func remember(title: String? = nil) {
        guard let s = server.source(libraryTitle: title, previous: current) else { return }
        if let i = sources.firstIndex(where: { $0.id == s.id }) { if sources[i] != s { sources[i] = s } } else { sources.append(s) }
    }
    // Switches to an added library. The app reloads when sourceID changes.
    func use(_ s: Source) {
        let kind = s.kind ?? .plex
        server = implementation(for: kind)
        UserDefaults.standard.set(kind.rawValue, forKey: "serverKind")
        server.use(s)
        UserDefaults.standard.set(s.server, forKey: "activeServer")
        skippedMatches = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
        known = [:]; searchText = [:]; collected = []; collectionBooks = []; collectionNames = []; collectionKeys = []; suggestions = []; authorNames = [:]; languages = [:]
        mergeIfNeeded()
    }
    // Adds (or refreshes) an Audiobookshelf library after signing in. The caller switches to it.
    func add(_ library: Library, onAudiobookshelf id: String) -> Source? {
        guard let s = audiobookshelf.source(library, on: id) else { return nil }
        if let i = sources.firstIndex(where: { $0.id == s.id }) { sources[i] = s } else { sources.append(s) }
        return s
    }
    // The same for Storyteller.
    func add(_ library: Library, onStoryteller id: String) -> Source? {
        guard let s = storyteller.source(library, on: id) else { return nil }
        if let i = sources.firstIndex(where: { $0.id == s.id }) { sources[i] = s } else { sources.append(s) }
        return s
    }
    func signOut() {
        plex.signOut()
        audiobookshelf.signOut()
        storyteller.signOut()
        server = plex
        sources = []
        offSources = []
        ["serverKind", "activeServer", "merged", "mergedTags", "mergedDone"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    // Authors as the server has them (before any changes made only in Talehold), by name.
    var authorNames: [String: String] = [:]   // author's id on the server → name
    var authors: [(name: String, id: String)] {
        authorNames.map { (name: $0.value, id: $0.key) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    func renamed(_ books: [Item]) -> [Item] { LocalEdits.apply(to: books) }
    func setAuthor(_ id: String, _ name: String) { LocalEdits.setAuthor(id, name) }

    // Every book's files, from the server, also kept on the phone so series can be found right away next time.
    func freshPaths() async throws -> [String: [(file: String, title: String)]] {
        let file = pathsFile   // the library could be switched while this loads
        let found = try await server.paths()
        let stored = found.mapValues { $0.map { [$0.file, $0.title] } }
        try? JSONEncoder().encode(stored).write(to: file, options: .atomic)
        return found
    }
    private var pathsFile: URL { URL.cachesDirectory.appending(path: "paths-" + sourceID.filter { $0.isLetter || $0.isNumber } + ".json") }
    func cachedPaths() -> [String: [(file: String, title: String)]] {
        guard let d = try? Data(contentsOf: pathsFile), let stored = try? JSONDecoder().decode([String: [[String]]].self, from: d) else { return [:] }
        return stored.mapValues { $0.compactMap { $0.count == 2 ? (file: $0[0], title: $0[1]) : nil } }
    }

    // The next book to read after this one, from a collection it's in, in the order the collection is shown.
    // Books `skip` says no to (finished ones) are passed over.
    func nextInCollection(after id: String, skip: (Item) -> Bool) -> Item? {
        for (i, list) in collectionBooks.enumerated() where list.contains(id) {
            var books = list.compactMap { known[$0] }
            if collectionKeys.indices.contains(i) { books = CollectionOrder.sorted(books, at: collectionKeys[i]) }
            guard books.contains(where: { $0.id == id }) else { continue }
            let after = Array(books.drop { $0.id != id }.dropFirst())
            if let next = after.first(where: { !skip($0) }) { return next }
        }
        return nil
    }
}
