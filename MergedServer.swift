import Foundation

// Every added library presented as one server. Ids are prefixed with a short tag per library ("s0~123"),
// so they stay unique and each request can be sent back to where it came from.
@MainActor final class MergedServer: BookServer {
    private unowned let store: LibraryStore
    private var children: [String: any BookServer] = [:]   // tag → a private instance for that library
    init(_ store: LibraryStore) { self.store = store }

    // MARK: - Tags and routing
    static var tags: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "mergedTags") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "mergedTags") }
    }
    static func tag(for source: String) -> String {
        if let t = tags[source] { return t }
        let t = "s\(tags.count)"; tags[source] = t; return t
    }
    static func join(_ tag: String, _ id: String) -> String { tag + "~" + id }
    private func split(_ id: String) -> (tag: String, raw: String) {
        let p = id.split(separator: "~", maxSplits: 1).map(String.init)
        return p.count == 2 ? (p[0], p[1]) : ("", id)
    }
    private var all: [(tag: String, source: Source, server: any BookServer)] {
        store.sources.map { s -> (tag: String, source: Source, server: any BookServer) in
            let t = Self.tag(for: s.id)
            let child = children[t] ?? store.detached(s)
            children[t] = child
            return (t, s, child)
        }
    }
    private func child(_ tag: String) throws -> any BookServer {
        guard let c = all.first(where: { $0.tag == tag })?.server else { throw UnsupportedError() }
        return c
    }
    private func route(_ id: String) throws -> (server: any BookServer, raw: String, tag: String) {
        let (t, raw) = split(id)
        return (try child(t), raw, t)
    }
    private func tagged(_ item: Item, _ t: String) -> Item {
        var i = item
        i.ratingKey = Self.join(t, item.ratingKey)
        i.parentRatingKey = item.parentRatingKey.map { Self.join(t, $0) }
        return i
    }
    private func raw(_ item: Item) -> Item {
        var i = item
        i.ratingKey = split(item.ratingKey).raw
        i.parentRatingKey = item.parentRatingKey.map { split($0).raw }
        return i
    }
    private func tagged(_ node: Node, _ t: String) -> Node {
        var n = node
        n.key = Self.join(t, node.key)
        n.ratingKey = node.ratingKey.map { Self.join(t, $0) }
        n.parentRatingKey = node.parentRatingKey.map { Self.join(t, $0) }
        return n
    }

    // MARK: - Identity and connection
    var kind: ServerKind { all.first?.server.kind ?? .plex }
    let serverID = "all", libraryID = "all"
    var isReady: Bool { all.contains { $0.server.isReady } }
    var isOwner: Bool { all.contains { $0.server.isOwner } }
    func use(_ source: Source) {}
    func source(libraryTitle: String?, previous: Source?) -> Source? { nil }
    func libraries() async throws -> [Library] { [] }
    func refreshAccount() async { for c in all { await c.server.refreshAccount() } }
    func stale() { all.forEach { $0.server.stale() } }
    func validate(force: Bool) async { for c in all { await c.server.validate(force: force) } }
    func reconnect() async throws { for c in all { try? await c.server.reconnect() } }
    func signOut() { reset() }
    func reset() { children = [:] }   // after libraries or sign-ins change

    var canMakeSmallCopies: Bool { all.contains { $0.server.canMakeSmallCopies } }
    func canShrink(_ id: String) -> Bool { (try? route(id).server.canMakeSmallCopies) ?? false }
    var canLockDetails: Bool { all.contains { $0.server.canLockDetails } }
    var hasCollectionCovers: Bool { all.contains { $0.server.hasCollectionCovers } }
    var linkExpiry: Date? { all.compactMap { $0.server.linkExpiry }.min() }
    func renewLinks() async { for c in all { await c.server.renewLinks() } }

    // MARK: - Books
    // A server that doesn't answer keeps the books it had last time, so they don't vanish from the library.
    private func cache(_ source: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "merged-" + source.filter { $0.isLetter || $0.isNumber } + ".json")
    }
    func books() async throws -> [Item] {
        let jobs = all.map { c in (c, Task { @MainActor in try await c.server.books() }) }
        var out: [Item] = [], failure: Error?
        for (c, job) in jobs {
            do {
                let list = try await job.value
                try? JSONEncoder().encode(list).write(to: cache(c.source.id), options: .atomic)
                out += list.map { tagged($0, c.tag) }
            } catch {
                failure = error
                let old = (try? Data(contentsOf: cache(c.source.id))).flatMap { try? JSONDecoder().decode([Item].self, from: $0) } ?? []
                out += old.map { tagged($0, c.tag) }
            }
        }
        if out.isEmpty, let failure { throw failure }
        return out
    }
    func tracks(_ book: Item) async throws -> [Item] {
        let r = try route(book.id)
        return try await r.server.tracks(raw(book)).map { tagged($0, r.tag) }
    }
    func details(_ id: String) async throws -> Item? {
        let r = try route(id)
        return try await r.server.details(r.raw).map { tagged($0, r.tag) }
    }
    func paths() async throws -> [String: [(file: String, title: String)]] {
        var out: [String: [(file: String, title: String)]] = [:]
        for c in all {
            for (id, files) in (try? await c.server.paths()) ?? [:] { out[Self.join(c.tag, id)] = files }
        }
        return out
    }

    // MARK: - Browsing
    var collectionsPath: String { "merged/collections" }
    var foldersPath: String? { all.contains { $0.server.foldersPath != nil } ? "merged/folders" : nil }
    func browse(_ path: String) async throws -> [Node] {
        if path == "merged/collections" {
            var out: [Node] = []
            for c in all { out += ((try? await c.server.browse(c.server.collectionsPath)) ?? []).map { tagged($0, c.tag) } }
            return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        if path == "merged/folders" {
            return all.compactMap { c in
                c.server.foldersPath.map { Node(key: Self.join(c.tag, $0), title: c.source.serverName + " · " + c.source.libraryTitle) }
            }
        }
        let r = try route(path)
        return try await r.server.browse(r.raw).map { tagged($0, r.tag) }
    }
    func collectionID(in path: String) -> String? {
        guard let r = try? route(path), let id = r.server.collectionID(in: r.raw) else { return nil }
        return Self.join(r.tag, id)
    }

    // MARK: - Audio, pictures, downloads
    func artURL(_ book: Item) -> URL? { (try? route(book.id))?.server.artURL(raw(book)) }
    func streamURL(_ track: Item, kbps: Int) -> URL? {
        guard let r = try? route(track.id) else { return nil }
        return r.server.streamURL(raw(track), kbps: r.server.canMakeSmallCopies ? kbps : 0)
    }
    func chapters(_ book: Item, tracks: [Item]) async throws -> [String: [Chapter]] {
        let r = try route(book.id)
        let found = try await r.server.chapters(raw(book), tracks: tracks.map(raw))
        return Dictionary(uniqueKeysWithValues: found.map { (Self.join(r.tag, $0.key), $0.value) })
    }
    func prepareDownload(_ track: Item, kbps: Int) async throws {
        try await route(track.id).server.prepareDownload(raw(track), kbps: kbps)
    }
    func downloadRequest(_ track: Item, kbps: Int) throws -> URLRequest {
        try route(track.id).server.downloadRequest(raw(track), kbps: kbps)
    }
    func ebookURL(_ book: Item) -> URL? { (try? route(book.id))?.server.ebookURL(raw(book)) }

    // MARK: - Progress
    func position(of book: Item, in tracks: [Item]) async throws -> RemotePosition? {
        try await route(book.id).server.position(of: raw(book), in: tracks.map(raw))
    }
    func recentlyPlayed() async throws -> [String] {
        var out: [String] = []
        for c in all { out += ((try? await c.server.recentlyPlayed()) ?? []).map { Self.join(c.tag, $0) } }
        return out
    }
    private func raw(_ u: PlaybackUpdate) -> PlaybackUpdate {
        PlaybackUpdate(book: raw(u.book), tracks: u.tracks.map(raw), index: u.index, seconds: u.seconds, state: u.state)
    }
    func report(_ update: PlaybackUpdate) { (try? route(update.book.id))?.server.report(raw(update)) }
    func finishedPart(_ update: PlaybackUpdate) { (try? route(update.book.id))?.server.finishedPart(raw(update)) }
    func setPlayed(_ played: Bool, book: Item, tracks: [Item]) async throws {
        try await route(book.id).server.setPlayed(played, book: raw(book), tracks: tracks.map(raw))
    }

    // MARK: - Reading list
    var syncsReadingList: Bool { all.contains { $0.server.syncsReadingList } }
    func readingList() async throws -> [String] {
        var out: [String] = []
        for c in all where c.server.syncsReadingList { out += try await c.server.readingList().map { Self.join(c.tag, $0) } }
        return out
    }
    func saveReadingList(_ ids: [String]) async throws {
        for c in all where c.server.syncsReadingList {
            try await c.server.saveReadingList(ids.filter { split($0).tag == c.tag }.map { split($0).raw })
        }
    }
    func canKeepOnServer(_ id: String) -> Bool {
        guard let r = try? route(id) else { return false }
        return r.server.syncsReadingList && r.server.canKeepOnServer(r.raw)
    }

    // MARK: - Admin
    // Ids used together must come from one library.
    private func one(_ ids: [String]) throws -> (server: any BookServer, raws: [String]) {
        let tags = Set(ids.map { split($0).tag })
        guard tags.count == 1, let t = tags.first else {
            throw TitleError(errorDescription: "Those books are on different servers. A collection can only hold books from one.")
        }
        return (try child(t), ids.map { split($0).raw })
    }
    func fileInfo(_ id: String) async throws -> [(String, String)] { let r = try route(id); return try await r.server.fileInfo(r.raw) }
    func save(_ details: AudibleBook, to id: String) async throws -> String? { let r = try route(id); return try await r.server.save(details, to: r.raw) }
    func unlock(_ id: String) async throws { let r = try route(id); try await r.server.unlock(r.raw) }
    func moveBook(_ id: String, toAuthor authorID: String) async throws {
        let r = try one([id, authorID]); try await r.server.moveBook(r.raws[0], toAuthor: r.raws[1])
    }
    func moveBook(_ id: String, toNewAuthor name: String) async throws { let r = try route(id); try await r.server.moveBook(r.raw, toNewAuthor: name) }
    func createCollection(_ name: String, books: [String]) async throws { let r = try one(books); try await r.server.createCollection(name, books: r.raws) }
    func add(_ books: [String], toCollection id: String) async throws {
        let r = try one(books + [id]); try await r.server.add(Array(r.raws.dropLast()), toCollection: r.raws.last!)
    }
    func remove(_ book: String, fromCollection id: String) async throws {
        let r = try one([book, id]); try await r.server.remove(r.raws[0], fromCollection: r.raws[1])
    }
    func renameCollection(_ id: String, to name: String) async throws { let r = try route(id); try await r.server.renameCollection(r.raw, to: name) }
    func deleteCollection(_ id: String) async throws { let r = try route(id); try await r.server.deleteCollection(r.raw) }
    func setCover(_ id: String, jpeg: Data) async throws { let r = try route(id); try await r.server.setCover(r.raw, jpeg: jpeg) }
    func setCover(_ id: String, link: String) async throws { let r = try route(id); try await r.server.setCover(r.raw, link: link) }
    func delete(_ id: String) async throws { let r = try route(id); try await r.server.delete(r.raw) }
    var canScan: Bool { all.contains { $0.server.canScan && $0.server.isOwner } }
    func scanLibrary() async throws { for c in all where c.server.canScan && c.server.isOwner { try await c.server.scanLibrary() } }
    func isScanning() async -> Bool? {
        var answer: Bool?
        for c in all where c.server.canScan && c.server.isOwner {
            if let busy = await c.server.isScanning() { answer = (answer ?? false) || busy }
        }
        return answer
    }
}
