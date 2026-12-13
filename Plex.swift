import SwiftUI

struct Item: Codable, Identifiable, Hashable {
    let ratingKey: String
    var title: String
    var parentTitle, thumb, summary: String?
    var parentRatingKey: String?   // the author's entry in Plex
    var duration, addedAt, year: Int?
    var Media: [Medium]?
    var studio: String?
    var Style, Mood: [Tag]?
    var folder: String?
    var place: String?
    var guid: String?
    var originallyAvailableAt: String?
    var rating, userRating: Double?
    var leafCount, viewedLeafCount: Int?
    var viewOffset, viewCount, lastViewedAt: Int?
    struct Tag: Codable, Hashable { let tag: String }
    // Audiobook agents store narrators as styles and series as "Series: …" moods.
    var narrators: String { (Style ?? []).map(\.tag).joined(separator: ", ") }
    var series: String { (Mood ?? []).map(\.tag).filter { $0.hasPrefix("Series:") }.joined(separator: "\n") }
    // Unmatched tracks are often titled after their file; show a part number instead.
    func label(_ n: Int) -> String {
        let name = Media?.first?.Part.first?.file.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        return title == name ? "Part \(n)" : title
    }
    var id: String { ratingKey }
    var author: String { parentTitle ?? "Unknown author" }
    struct Medium: Codable, Hashable { let Part: [FilePart] }
    struct FilePart: Codable, Hashable { let key: String; var file: String?; var size: Int64? }
}
private struct Box<T: Decodable>: Decodable { let MediaContainer: T }
private struct Items: Decodable { var Metadata: [Item]? }
private struct Sections: Decodable {
    struct Section: Decodable { let key, title, type: String }
    var Directory: [Section]?
}
struct Server: Decodable, Identifiable {
    struct Link: Decodable { let uri: String; let local, relay: Bool; var address: String?; var port: Int? }
    let name, provides, clientIdentifier: String
    var accessToken: String?
    var owned: Bool?
    var connections: [Link]
    var id: String { clientIdentifier }
}
struct Library: Identifiable, Hashable { let id, title: String }
// A library you've added: which server it's on, how to reach it, and which section holds the books.
struct Source: Codable, Identifiable, Hashable {
    var server, serverName, library, libraryTitle: String
    var base: URL
    var token: String
    var owned: Bool
    var id: String { server + "/" + library }
}
struct TitleError: LocalizedError { var errorDescription: String? }
struct PlexError: LocalizedError {
    let status: Int
    var errorDescription: String? { "Plex returned error \(status)." }
}

@MainActor @Observable final class Plex {
    var accountToken = UserDefaults.standard.string(forKey: "account")
    var base = UserDefaults.standard.url(forKey: "base")
    var token = UserDefaults.standard.string(forKey: "token") ?? ""
    var library = UserDefaults.standard.string(forKey: "library")
    var server = UserDefaults.standard.string(forKey: "server")
    var sources: [Source] = UserDefaults.standard.data(forKey: "sources").flatMap { try? JSONDecoder().decode([Source].self, from: $0) } ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(sources), forKey: "sources") }
    }
    var sourceID: String { (server ?? "") + "/" + (library ?? "") }
    var serverGroups: [String] { sources.map(\.server).reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
    var current: Source? { sources.first { $0.id == sourceID } }
    let clientID: String = {
        if let id = UserDefaults.standard.string(forKey: "client") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "client")
        return id
    }()
    // Tokens are kept in UserDefaults for simplicity; use Keychain before sharing the app.

    func url(_ root: URL, _ path: String, _ query: [String: String] = [:], token t: String? = nil) -> URL {
        var c = URLComponents(url: root, resolvingAgainstBaseURL: false)!
        c.path = path
        var q = query
        q["X-Plex-Token"] = t
        c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) }
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
    func media(_ path: String) -> URL { url(base!, path, token: token) }
    func art(_ item: Item) -> URL? {
        guard !Mode.offline, let base, let thumb = item.thumb else { return nil }
        let side = Mode.lowData ? "300" : "600"
        return url(base, "/photo/:/transcode", ["url": thumb, "width": side, "height": side, "minSize": "1"], token: token)
    }
    // One request, as is.
    private nonisolated func raw(_ u: URL, method: String = "GET", timeout: Double = 30, jpeg: Data? = nil) async throws -> Data {
        var r = URLRequest(url: u, timeoutInterval: timeout)
        r.httpMethod = method
        if let jpeg { r.httpBody = jpeg; r.setValue("image/jpeg", forHTTPHeaderField: "Content-Type") }
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        r.setValue("Shelf", forHTTPHeaderField: "X-Plex-Product")
        let (d, res) = try await URLSession.shared.data(for: r)
        guard let h = res as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= h.statusCode else { throw PlexError(status: h.statusCode) }
        return d
    }

    // Requests to the server fix their own address. The one saved from last time is often wrong from where
    // you are now (your home address doesn't work away from home), so it's checked before the first request
    // and whenever the network changes, and a request that can't connect finds a working address and tries
    // again. Everything that asks at once waits for the same search.
    private var lastGood = Date.distantPast
    private var finding: Task<Void, Never>?
    private static let unreachable: Set<URLError.Code> = [.timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                                                          .networkConnectionLost, .secureConnectionFailed, .serverCertificateUntrusted]
    // Call when the network changes: the address has to be checked again.
    func stale() { lastGood = .distantPast }
    func validate(force: Bool = false) async {
        if let finding { return await finding.value }
        let task = Task { @MainActor in
            if !force, let base = self.base, (try? await self.raw(self.url(base, "/identity"), timeout: 4)) != nil { self.lastGood = Date(); return }
            if (try? await self.reconnect()) != nil { self.lastGood = Date() }
        }
        finding = task
        await task.value
        finding = nil
    }
    // Points a request built with an older address at the current one.
    private func moved(_ u: URL) -> URL {
        guard let base, var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return u }
        c.scheme = base.scheme; c.host = base.host; c.port = base.port
        if let old = c.queryItems?.first(where: { $0.name == "X-Plex-Token" })?.value, old != token, !token.isEmpty {
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "X-Plex-Token=\(old)", with: "X-Plex-Token=\(token)")
        }
        return c.url ?? u
    }
    private func data(_ u: URL, method: String = "GET", timeout: Double = 30, jpeg: Data? = nil) async throws -> Data {
        if Mode.offline { throw OfflineError() }
        guard u.host != tv.host else { return try await raw(u, method: method, timeout: timeout, jpeg: jpeg) }
        if Date().timeIntervalSince(lastGood) > 90 { await validate() }
        do {
            let d = try await raw(moved(u), method: method, timeout: timeout, jpeg: jpeg)
            lastGood = Date()
            return d
        } catch let e as URLError where Self.unreachable.contains(e.code) {
            await validate(force: true)
            guard Date().timeIntervalSince(lastGood) < 5 else { throw e }   // nothing answered
            let d = try await raw(moved(u), method: method, timeout: timeout, jpeg: jpeg)
            lastGood = Date()
            return d
        }
    }
    private func get<T: Decodable>(_ u: URL, timeout: Double = 30) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await data(u, timeout: timeout))
    }
    private let tv = URL(string: "https://plex.tv")!

    func signIn(open: (URL) -> Void) async throws {
        struct Pin: Decodable { let id: Int; let code: String; var authToken: String? }
        let pin = try JSONDecoder().decode(Pin.self, from: try await data(url(tv, "/api/v2/pins", ["strong": "true"]), method: "POST"))
        open(URL(string: "https://app.plex.tv/auth#?clientID=\(clientID)&code=\(pin.code)&context%5Bdevice%5D%5Bproduct%5D=Shelf")!)
        for _ in 0..<150 {
            try await Task.sleep(for: .seconds(2))
            let p: Pin? = try? await get(url(tv, "/api/v2/pins/\(pin.id)"))
            if let t = p?.authToken {
                accountToken = t
                UserDefaults.standard.set(t, forKey: "account")
                return
            }
        }
        throw URLError(.timedOut)
    }
    func servers() async throws -> [Server] {
        let all: [Server] = try await get(url(tv, "/api/v2/resources", ["includeHttps": "1", "includeRelay": "1"], token: accountToken))
        return all.filter { $0.provides.contains("server") }
    }
    func connect(_ s: Server) async throws {
        let (u, t) = try await reach(s)
        base = u; token = t; server = s.id
        UserDefaults.standard.set(s.id, forKey: "server")
        UserDefaults.standard.set(s.name, forKey: "serverName")
        isOwner = s.owned == true
        UserDefaults.standard.set(isOwner, forKey: "owner")
        UserDefaults.standard.set(u, forKey: "base")
        UserDefaults.standard.set(t, forKey: "token")
        Scope.server = Scope.name(for: s.id)
        // Keep saved addresses current, since the server's address differs at home and away.
        for j in sources.indices where sources[j].server == s.id && (sources[j].base != u || sources[j].token != t) {
            sources[j].base = u; sources[j].token = t
        }
    }
    // Finds an address that answers, without switching to the server.
    func reach(_ s: Server) async throws -> (URL, String) {
        let t = s.accessToken ?? accountToken ?? ""
        let local = s.connections.filter { $0.local && !$0.relay }
        // Typed address (only for the first server, which it was entered for), then local HTTPS,
        // local HTTP (for routers that block plex.direct), remote, relay.
        let first = UserDefaults.standard.string(forKey: "firstServer")
        var near = (first == nil || first == s.id ? [UserDefaults.standard.string(forKey: "manual")] : []).compactMap { $0 }
        near += local.map(\.uri)
        near += local.compactMap { l in l.address.map { "http://\($0):\(l.port ?? 32400)" } }
        let remote = s.connections.filter { !$0.local && !$0.relay }.map(\.uri)
        let relay = s.connections.filter(\.relay).map(\.uri)
        // Each kind is tried all at once, nearest first, so being away from home doesn't mean waiting out
        // every home address one after another.
        for (addresses, wait) in [(near, 3.0), (remote, 6.0), (relay, 10.0)] {
            if let u = await firstAnswer(addresses, token: t, timeout: wait) { return (u, t) }
        }
        throw URLError(.cannotConnectToHost)
    }
    // Asks every address at once. The winner is the first in the list that answers, so a nearer address
    // is chosen over a quicker far one, without waiting for the slow ones once the best is settled.
    private func firstAnswer(_ addresses: [String], token t: String, timeout: Double) async -> URL? {
        let urls = addresses.compactMap { URL(string: $0) }
        let requests = urls.map { url($0, "/library/sections", token: t) }
        guard !urls.isEmpty else { return nil }
        let winner: Int? = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, r) in requests.enumerated() {
                group.addTask { (i, (try? await self.raw(r, timeout: timeout)) != nil) }
            }
            var result = [Bool?](repeating: nil, count: requests.count)
            for await (i, ok) in group {
                result[i] = ok
                if let best = result.firstIndex(where: { $0 != false }), result[best] == true { group.cancelAll(); return best }
            }
            return nil
        }
        return winner.map { urls[$0] }
    }
    // The server's address differs at home and away, so look it up again when a request fails.
    func reconnect() async throws {
        guard let s = try await servers().first(where: { $0.id == server }) else { throw URLError(.cannotFindHost) }
        try await connect(s)
    }
    func libraries(at root: URL? = nil, token t: String? = nil) async throws -> [Library] {
        let b: Box<Sections> = try await get(url(root ?? base!, "/library/sections", token: t ?? token))
        return (b.MediaContainer.Directory ?? []).filter { $0.type == "artist" }.map { Library(id: $0.key, title: $0.title) }
    }
    func choose(_ l: Library) {
        library = l.id; UserDefaults.standard.set(l.id, forKey: "library")
        remember(title: l.title)
    }
    // Saves (or refreshes) the library in use in the list of added libraries.
    func remember(title: String? = nil) {
        guard let base, let library, let server else { return }
        let old = sources.first { $0.id == sourceID }
        let s = Source(server: server, serverName: UserDefaults.standard.string(forKey: "serverName") ?? old?.serverName ?? "Plex server",
                       library: library, libraryTitle: title ?? old?.libraryTitle ?? "Audiobooks", base: base, token: token, owned: isOwner)
        if let i = sources.firstIndex(where: { $0.id == s.id }) { if sources[i] != s { sources[i] = s } } else { sources.append(s) }
    }
    // Switches to an added library. The app reloads when sourceID changes.
    func use(_ s: Source) {
        base = s.base; token = s.token; library = s.library; server = s.server; isOwner = s.owned
        let d = UserDefaults.standard
        d.set(s.base, forKey: "base"); d.set(s.token, forKey: "token"); d.set(s.library, forKey: "library")
        d.set(s.server, forKey: "server"); d.set(s.serverName, forKey: "serverName"); d.set(s.owned, forKey: "owner")
        Scope.server = Scope.name(for: s.server)
        lastGood = .distantPast
        skippedMatches = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
        known = [:]; searchText = [:]; collected = []; collectionBooks = []; suggestions = []; authorNames = [:]
    }
    func books() async throws -> [Item] {
        let b: Box<Items> = try await get(url(base!, "/library/sections/\(library!)/all", ["type": "9"], token: token))
        return b.MediaContainer.Metadata ?? []
    }
    // Writes the details straight into the book and locks them, so no Plex agent is needed.
    private func edit(_ id: String, _ fields: [String: String]) async throws {
        var q = fields
        q["type"] = "9"
        q["id"] = id
        _ = try await data(url(base!, "/library/sections/\(library!)/all", q, token: token), method: "PUT")
    }
    // Moves one book to another author, the way Plex Web's "Artist" field does. Only this book changes.
    func moveBook(_ id: String, toAuthor artistID: String) async throws {
        try await edit(id, ["artist.id.value": artistID])
    }
    // An author Plex doesn't have yet. This is a guess at what Plex wants, so callers check the result.
    func moveBook(_ id: String, toNewAuthor name: String) async throws {
        try await edit(id, ["artist.title.value": name])
    }
    // Authors as Plex has them (before any changes made only in Shelf), by name.
    var authorNames: [String: String] = [:]   // author's Plex ID → name
    var authors: [(name: String, id: String)] {
        authorNames.map { (name: $0.value, id: $0.key) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    // Titles Plex wouldn't accept are remembered on this phone instead.
    func renamed(_ books: [Item]) -> [Item] {
        let local = UserDefaults.standard.dictionary(forKey: Scope.key("titles")) as? [String: String] ?? [:]
        let authors = UserDefaults.standard.dictionary(forKey: Scope.key("authors")) as? [String: String] ?? [:]
        return books.map {
            var b = $0
            b.title = local[b.id] ?? b.title
            if let a = authors[b.id] { b.parentTitle = a }
            return b
        }
    }
    // The author shown for one book, when it isn't the one Plex has. An empty name goes back to Plex's.
    // Plex keeps a single author entry for all of a person's books, so this is kept on the phone.
    func setAuthor(_ id: String, _ name: String) {
        var authors = UserDefaults.standard.dictionary(forKey: Scope.key("authors")) as? [String: String] ?? [:]
        authors[id] = name.isEmpty ? nil : name
        UserDefaults.standard.set(authors, forKey: Scope.key("authors"))
    }
    private func keepLocally(_ id: String, _ title: String?) {
        var local = UserDefaults.standard.dictionary(forKey: Scope.key("titles")) as? [String: String] ?? [:]
        local[id] = title
        UserDefaults.standard.set(local, forKey: Scope.key("titles"))
    }
    private func rename(_ id: String, _ title: String) async throws {
        let all = try await books()
        let author = all.first { $0.id == id }?.parentTitle
        // Plex merges two albums by one artist when they get the same name, so never allow that.
        if all.contains(where: { $0.id != id && $0.parentTitle == author && $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            keepLocally(id, title)
            throw TitleError(errorDescription: "kept in Shelf only: another book by this author has that name and Plex would merge them")
        }
        var status = "unchanged"
        for attempt in 0..<3 {
            do {
                switch attempt {
                case 0: try await edit(id, ["title.value": title, "title.locked": "1"])
                case 1: try await edit(id, ["title.value": title])
                default: _ = try await data(url(base!, "/library/metadata/\(id)", ["title": title], token: token), method: "PUT")
                }
                // Read it back, because an accepted request doesn't guarantee a change.
                if try await details(Item(ratingKey: id, title: ""))?.title == title { keepLocally(id, nil); return }
            } catch { status = error.localizedDescription }
        }
        keepLocally(id, title)
        throw TitleError(errorDescription: "kept in Shelf only. \(status)")
    }
    // Each field is sent on its own, so one rejected field can't block the rest.
    func save(_ r: AudibleBook, to id: String) async throws -> String? {
        var failed: [String] = []
        var saved: [String] = []
        func attempt(_ name: String, _ work: () async throws -> Void) async {
            do { try await work(); saved.append(name) }
            catch { failed.append("\(name) (\((error as? PlexError).map { String($0.status) } ?? error.localizedDescription))") }
        }
        let summary = r.publisher_summary?.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        if let title = r.title { await attempt("title") { try await rename(id, title) } }
        let texts = [("summary", "summary", summary.map { String($0.prefix(2500)) }),
                     ("publisher", "studio", r.publisher_name), ("release date", "originallyAvailableAt", r.release_date)]
        for (name, field, value) in texts {
            guard let value, !value.isEmpty else { continue }
            await attempt(name) { try await edit(id, [field + ".value": value, field + ".locked": "1"]) }
        }
        if let narrators = r.narrators, !narrators.isEmpty {
            var q = ["style.locked": "1"]
            for (i, n) in narrators.enumerated() { q["style[\(i)].tag.tag"] = n.name }
            await attempt("narrator") { try await edit(id, q) }
        }
        if let run = r.series?.first {
            await attempt("series") { try await edit(id, ["mood[0].tag.tag": "Series: \(run.title)", "mood.locked": "1"]) }
        }
        if let cover = r.product_images?["500"] {
            await attempt("cover") {
                _ = try await data(url(base!, "/library/metadata/\(id)/posters", ["url": cover], token: token), method: "POST")
            }
        }
        if failed.isEmpty { return nil }
        return "Saved: \(saved.isEmpty ? "nothing" : saved.joined(separator: ", ")). Failed: \(failed.joined(separator: ", "))."
    }
    func unlock(_ id: String) async throws {
        let fields = ["title", "summary", "studio", "originallyAvailableAt", "style", "mood", "thumb"]
        try await edit(id, Dictionary(uniqueKeysWithValues: fields.map { ($0 + ".locked", "0") }))
    }
    var suggestions: [Series] = []
    var isOwner = UserDefaults.standard.bool(forKey: "owner")
    var searchText: [String: String] = [:]
    var collected: Set<String> = []
    var collectionBooks: [[String]] = []   // each collection's books, in the collection's order
    var revision = 0   // bumped after an edit so screens reload
    // Books skipped in Fix matches, kept per server. Held here, not in the screen, so every visit sees the same list.
    var skippedMatches: [String] = UserDefaults.standard.stringArray(forKey: Scope.key("skippedMatches")) ?? []
    func setSkipped(_ ids: [String]) {
        skippedMatches = ids
        UserDefaults.standard.set(ids, forKey: Scope.key("skippedMatches"))
    }
    var known: [String: Item] = [:]   // books with their cleaned titles
    func info(_ id: String) async throws -> FileInfo? {
        struct Files: Decodable { var Metadata: [FileInfo]? }
        let b: Box<Files> = try await get(url(base!, "/library/metadata/\(id)", token: token))
        return b.MediaContainer.Metadata?.first
    }
    // One file path per book, used to work out series folders.
    func paths() async throws -> [String: [(file: String, title: String)]] {
        struct Track: Decodable { let title: String; var parentRatingKey: String?; var Media: [Item.Medium]? }
        struct Tracks: Decodable { var Metadata: [Track]? }
        // A long list over a slow connection (away from home) needs more than the usual 30 seconds.
        let b: Box<Tracks> = try await get(url(base!, "/library/sections/\(library!)/all", ["type": "10"], token: token), timeout: 240)
        var found: [String: [(file: String, title: String)]] = [:]
        for t in b.MediaContainer.Metadata ?? [] {
            if let id = t.parentRatingKey, let file = t.Media?.first?.Part.first?.file { found[id, default: []].append((file, t.title)) }
        }
        let stored = found.mapValues { $0.map { [$0.file, $0.title] } }
        try? JSONEncoder().encode(stored).write(to: pathsFile, options: .atomic)
        return found
    }
    // The file list from the last time it was fetched, so series can be found right away, even away from home.
    private var pathsFile: URL { URL.cachesDirectory.appending(path: "paths-" + sourceID.filter { $0.isLetter || $0.isNumber } + ".json") }
    func cachedPaths() -> [String: [(file: String, title: String)]] {
        guard let d = try? Data(contentsOf: pathsFile), let stored = try? JSONDecoder().decode([String: [[String]]].self, from: d) else { return [:] }
        return stored.mapValues { $0.compactMap { $0.count == 2 ? (file: $0[0], title: $0[1]) : nil } }
    }
    func browse(_ path: String) async throws -> [Node] {
        struct Nodes: Decodable { var Metadata: [Node]? }
        let parts = URLComponents(string: path)!
        let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let b: Box<Nodes> = try await get(url(base!, parts.path, query, token: token))
        return b.MediaContainer.Metadata ?? []
    }
    func details(_ book: Item) async throws -> Item? {
        let b: Box<Items> = try await get(url(base!, "/library/metadata/\(book.id)", token: token))
        return b.MediaContainer.Metadata?.first
    }
    func tracks(_ book: Item) async throws -> [Item] {
        if let folder = book.folder { return try await browse(folder).filter { $0.type == "track" }.compactMap(\.item) }
        let b: Box<Items> = try await get(url(base!, "/library/metadata/\(book.id)/children", token: token))
        return b.MediaContainer.Metadata ?? []
    }
    func report(_ track: Item, state: String, seconds: Double) {
        guard let base else { return }
        let u = url(base, "/:/timeline", ["ratingKey": track.id, "key": "/library/metadata/\(track.id)", "state": state,
                    "time": "\(Int(seconds * 1000))", "duration": "\(track.duration ?? 0)"], token: token)
        Task { _ = try? await data(u) }
    }
    // The 15 books Plex saw played most recently.
    func recentlyPlayed() async throws -> [String] {
        struct Track: Decodable { var parentRatingKey: String?; var lastViewedAt: Int? }
        struct Tracks: Decodable { var Metadata: [Track]? }
        let b: Box<Tracks> = try await get(url(base!, "/library/sections/\(library!)/all",
            ["type": "10", "sort": "lastViewedAt:desc", "limit": "300"], token: token))
        var ids: [String] = []
        for t in b.MediaContainer.Metadata ?? [] where t.lastViewedAt != nil {
            if let id = t.parentRatingKey, !ids.contains(id) { ids.append(id) }
        }
        return Array(ids.prefix(30))
    }
    func scrobble(_ track: Item) {
        guard let base else { return }
        let u = url(base, "/:/scrobble", ["key": track.id, "identifier": "com.plexapp.plugins.library"], token: token)
        Task { _ = try? await data(u) }
    }
    private func itemURI(_ id: String) -> String {
        return "server://\(server ?? "")/com.plexapp.plugins.library/library/metadata/\(id)"
    }
    func createCollection(_ name: String, books: [String]) async throws {
        _ = try await data(url(base!, "/library/collections",
            ["type": "9", "title": name, "smart": "0", "sectionId": library!, "uri": itemURI(books.joined(separator: ","))], token: token), method: "POST")
    }
    func add(_ books: [String], toCollection id: String) async throws {
        _ = try await data(url(base!, "/library/collections/\(id)/items", ["uri": itemURI(books.joined(separator: ","))], token: token), method: "PUT")
    }
    func remove(_ book: String, fromCollection id: String) async throws {
        _ = try await data(url(base!, "/library/collections/\(id)/items/\(book)", token: token), method: "DELETE")
    }
    // Sets a book's or collection's cover from a photo, or from an image link.
    func setCover(_ id: String, jpeg: Data) async throws {
        _ = try await data(url(base!, "/library/metadata/\(id)/posters", token: token), method: "POST", timeout: 120, jpeg: jpeg)
    }
    func setCover(_ id: String, link: String) async throws {
        _ = try await data(url(base!, "/library/metadata/\(id)/posters", ["url": link], token: token), method: "POST")
    }
    func renameCollection(_ id: String, to name: String) async throws {
        _ = try await data(url(base!, "/library/sections/\(library!)/all",
            ["type": "18", "id": id, "title.value": name, "title.locked": "1"], token: token), method: "PUT")
    }
    func deleteCollection(_ id: String) async throws {
        _ = try await data(url(base!, "/library/collections/\(id)", token: token), method: "DELETE")
    }
    func delete(_ id: String) async throws {
        _ = try await data(url(base!, "/library/metadata/\(id)", token: token), method: "DELETE")
    }
    func changeServer() {
        ["base", "token", "library", "server", "manual"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        base = nil; library = nil; token = ""
    }
    // Asks the server to convert a track to a smaller stream.
    func transcode(_ track: Item, kbps: Int) -> URL {
        url(base!, "/music/:/transcode/universal/start.m3u8", [
            "path": "/library/metadata/\(track.id)", "protocol": "hls", "directPlay": "0", "directStream": "0",
            "musicBitrate": "\(kbps)", "session": UUID().uuidString, "X-Plex-Client-Identifier": clientID, "X-Plex-Platform": "iOS",
            "X-Plex-Client-Profile-Extra": "add-transcode-target(type=musicProfile&context=streaming&protocol=hls&container=mpegts&audioCodec=aac)"
        ], token: token)
    }
    // Smaller downloads: the server converts a track to one MP3 file.
    // Plex picks its conversion rules from the platform, and "iOS" has none for a plain MP3 download, so this asks for
    // the Generic profile plus an MP3 target. The session is fixed per track, because Plex refuses (400) a second
    // session for a track it is already converting, which is what every retry used to do.
    private func smallCopyQuery(_ track: Item, kbps: Int) -> [String: String] {
        let session = "shelf-\(clientID.prefix(8))-\(track.id)-\(kbps)"
        return [
            "path": "/library/metadata/\(track.id)", "mediaIndex": "0", "partIndex": "0", "offset": "0",
            "protocol": "http", "directPlay": "0", "directStream": "0", "directStreamAudio": "0", "hasMDE": "1",
            "musicBitrate": "\(kbps)", "maxAudioBitrate": "\(kbps)",
            "session": session, "X-Plex-Session-Identifier": session,
            "X-Plex-Client-Identifier": clientID, "X-Plex-Product": "Shelf", "X-Plex-Version": "1.0",
            "X-Plex-Platform": "Generic", "X-Plex-Client-Profile-Name": "Generic",
            "X-Plex-Client-Profile-Extra": "add-transcode-target(type=musicProfile&context=streaming&protocol=http&container=mp3&audioCodec=mp3)"
        ]
    }
    // Asks Plex whether it can make the smaller copy, and sets up the session the download then uses.
    func prepareSmallCopy(_ track: Item, kbps: Int) async throws {
        struct Decision: Decodable {
            struct Box: Decodable { var generalDecisionCode, transcodeDecisionCode: Int?; var generalDecisionText, transcodeDecisionText: String? }
            let MediaContainer: Box
        }
        let d: Data
        do { d = try await data(url(base!, "/music/:/transcode/universal/decision", smallCopyQuery(track, kbps: kbps), token: token)) }
        catch let e as PlexError { throw TitleError(errorDescription: "Plex couldn’t start converting this book (error \(e.status)).") }
        guard let box = (try? JSONDecoder().decode(Decision.self, from: d))?.MediaContainer else { return }
        let general = box.generalDecisionCode ?? 1000, convert = box.transcodeDecisionCode ?? 1001
        if general >= 2000 || convert >= 2000 {
            let why = [box.transcodeDecisionText, box.generalDecisionText].compactMap { $0 }.first ?? "No reason given."
            throw TitleError(errorDescription: "Plex can’t make a smaller copy: \(why)")
        }
    }
    func smallCopy(_ track: Item, kbps: Int) -> URL {
        url(base!, "/music/:/transcode/universal/start.mp3", smallCopyQuery(track, kbps: kbps), token: token)
    }
    func setPlayed(_ played: Bool, track: Item) async throws {
        _ = try await data(url(base!, played ? "/:/scrobble" : "/:/unscrobble",
                               ["key": track.id, "identifier": "com.plexapp.plugins.library"], token: token))
    }
    func signOut() {
        ["account", "base", "token", "library", "manual"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        accountToken = nil; base = nil; library = nil; token = ""; sources = []
    }
}

extension Plex {
    // The next book to read after this one, from a collection it's in. Series numbers ("Book 3") set the
    // order when Shelf found them; otherwise it's the collection's own order. Books `skip` says no to
    // (finished ones) are passed over.
    func nextInCollection(after id: String, skip: (Item) -> Bool) -> Item? {
        func number(_ b: Item) -> Double? { b.place?.components(separatedBy: "· Book ").last.flatMap { Double($0) } }
        for list in collectionBooks where list.contains(id) {
            let books = list.compactMap { known[$0] }
            guard let current = books.first(where: { $0.id == id }) else { continue }
            let after: [Item]
            if let n = number(current), books.filter({ number($0) != nil }).count > 1 {
                after = books.filter { (number($0) ?? -1) > n }.sorted { (number($0) ?? 0) < (number($1) ?? 0) }
            } else {
                after = Array(books.drop { $0.id != id }.dropFirst())
            }
            if let next = after.first(where: { !skip($0) }) { return next }
        }
        return nil
    }
}

extension Item {
    // Has the details a match brings: a summary and a cover.
    var isMatched: Bool { !(summary ?? "").isEmpty && thumb != nil }
}
