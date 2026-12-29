import Foundation
import Observation

// Everything that knows about Plex lives in this file. The rest of the app talks to `BookServer`.
private struct Box<T: Decodable>: Decodable { let MediaContainer: T }
private struct Items: Decodable { var Metadata: [Item]? }
private struct Sections: Decodable {
    struct Section: Decodable { let key, title, type: String }
    var Directory: [Section]?
}
// Plex writes true/false as a boolean, 0/1 or text, depending on the version.
private struct LooseFlag: Decodable {
    let on: Bool
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { on = b }
        else if let n = try? c.decode(Int.self) { on = n != 0 }
        else if let s = try? c.decode(String.self) { on = ["1", "true"].contains(s.lowercased()) }
        else { on = false }
    }
}
struct Server: Decodable, Identifiable {
    struct Link: Decodable { let uri: String; let local, relay: Bool; var address: String?; var port: Int? }
    let name, provides, clientIdentifier: String
    var accessToken: String?
    var owned: Bool?
    var connections: [Link]
    var id: String { clientIdentifier }
}
@MainActor @Observable final class PlexServer: BookServer {
    let kind = ServerKind.plex
    @ObservationIgnored var detached = false   // one library inside MergedServer: saves nothing app-wide
    let canMakeSmallCopies = true
    let canLockDetails = true
    let hasCollectionCovers = true
    var serverID: String { server ?? "" }
    var libraryID: String { library ?? "" }
    var isReady: Bool { base != nil && library != nil }
    var isOwner = UserDefaults.standard.bool(forKey: "owner")
    // Lets the app keep its saved libraries current when this server turns up at a new address.
    @ObservationIgnored var addressChanged: ((_ serverID: String, _ base: URL, _ token: String) -> Void)?
    var accountToken = UserDefaults.standard.string(forKey: "account")
    var base = UserDefaults.standard.url(forKey: "base")
    var token = UserDefaults.standard.string(forKey: "token") ?? ""
    var library = UserDefaults.standard.string(forKey: "library")
    var server = UserDefaults.standard.string(forKey: "server")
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
    private func media(_ path: String) -> URL { url(base!, path, token: token) }
    func artURL(_ item: Item) -> URL? {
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
        r.setValue("Talehold", forHTTPHeaderField: "X-Plex-Product")
        let (d, res) = try await URLSession.shared.data(for: r)
        guard let h = res as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= h.statusCode else { throw ServerError(status: h.statusCode) }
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
    // Every request goes through here, so this is where failures are written to the log.
    private func data(_ u: URL, method: String = "GET", timeout: Double = 30, jpeg: Data? = nil) async throws -> Data {
        let started = Date()
        do {
            let d = try await fetchData(u, method: method, timeout: timeout, jpeg: jpeg)
            Log.debug(.network, "Plex \(method) \(u.path) ok in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return d
        } catch {
            if !(error is OfflineError), !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                Log.warn(.network, "Plex \(method) \(u.path) failed after \(Int(Date().timeIntervalSince(started) * 1000)) ms: \(Log.describe(error))")
            }
            throw error
        }
    }
    private func fetchData(_ u: URL, method: String = "GET", timeout: Double = 30, jpeg: Data? = nil) async throws -> Data {
        if Mode.offline { throw OfflineError() }
        guard u.host != tv.host else { return try await raw(u, method: method, timeout: timeout, jpeg: jpeg) }
        if Date().timeIntervalSince(lastGood) > 90 { await validate() }
        do {
            let d = try await raw(moved(u), method: method, timeout: timeout, jpeg: jpeg)
            lastGood = Date()
            return d
        } catch let e as URLError where Self.unreachable.contains(e.code) {
            Log.info(.network, "Plex server didn’t answer (\(Log.describe(e))); looking for a working address")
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
        open(URL(string: "https://app.plex.tv/auth#?clientID=\(clientID)&code=\(pin.code)&context%5Bdevice%5D%5Bproduct%5D=Talehold")!)
        for _ in 0..<150 {
            try await Task.sleep(for: .seconds(2))
            let p: Pin? = try? await get(url(tv, "/api/v2/pins/\(pin.id)"))
            if let t = p?.authToken {
                accountToken = t
                Log.info(.account, "Signed in to Plex")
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
        isOwner = s.owned == true
        if !detached {
            UserDefaults.standard.set(s.id, forKey: "server")
            UserDefaults.standard.set(s.name, forKey: "serverName")
            UserDefaults.standard.set(isOwner, forKey: "owner")
            UserDefaults.standard.set(u, forKey: "base")
            UserDefaults.standard.set(t, forKey: "token")
            Scope.server = Scope.name(for: s.id)
            UserDefaults.standard.set(s.id, forKey: "activeServer")
        }
        // Saved addresses need to follow, since the server's address differs at home and away.
        addressChanged?(s.id, u, t)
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
        let b: Box<Sections>
        if let root {
            // Another server than the one in use. This skips get(), which points every request at the server in use.
            if Mode.offline { throw OfflineError() }
            b = try JSONDecoder().decode(Box<Sections>.self, from: try await raw(url(root, "/library/sections", token: t ?? token)))
        } else {
            b = try await get(url(base!, "/library/sections", token: token))
        }
        return (b.MediaContainer.Directory ?? []).filter { $0.type == "artist" }.map { Library(id: $0.key, title: $0.title) }
    }
    func libraries() async throws -> [Library] { try await libraries(at: nil, token: nil) }
    func choose(_ l: Library) { library = l.id; UserDefaults.standard.set(l.id, forKey: "library") }
    // What to save so this library can be switched back to later.
    func source(libraryTitle title: String?, previous: Source?) -> Source? {
        guard let base, let library, let server else { return nil }
        return Source(server: server, serverName: UserDefaults.standard.string(forKey: "serverName") ?? previous?.serverName ?? "Plex server",
                      library: library, libraryTitle: title ?? previous?.libraryTitle ?? "Audiobooks", base: base, token: token, owned: isOwner, kind: kind)
    }
    func use(_ s: Source) {
        base = s.base; token = s.token; library = s.library; server = s.server; isOwner = s.owned
        lastGood = .distantPast
        if detached { return }
        let d = UserDefaults.standard
        d.set(s.base, forKey: "base"); d.set(s.token, forKey: "token"); d.set(s.library, forKey: "library")
        d.set(s.server, forKey: "server"); d.set(s.serverName, forKey: "serverName"); d.set(s.owned, forKey: "owner")
        Scope.server = Scope.name(for: s.server)
    }
    // Picks up whether you own this server, and its current name.
    func refreshAccount() async {
        guard let s = try? await servers().first(where: { $0.id == server }) else { return }
        isOwner = s.owned == true
        if detached { return }
        UserDefaults.standard.set(isOwner, forKey: "owner")
        UserDefaults.standard.set(s.name, forKey: "serverName")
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
    private func rename(_ id: String, _ title: String) async throws {
        let all = try await books()
        let author = all.first { $0.id == id }?.parentTitle
        // Plex merges two albums by one artist when they get the same name, so never allow that.
        if all.contains(where: { $0.id != id && $0.parentTitle == author && $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            LocalEdits.keepTitle(id, title)
            throw TitleError(errorDescription: "kept in Talehold only: another book by this author has that name and Plex would merge them")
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
                if try await details(id)?.title == title { LocalEdits.keepTitle(id, nil); return }
            } catch { status = error.localizedDescription }
        }
        LocalEdits.keepTitle(id, title)
        throw TitleError(errorDescription: "kept in Talehold only. \(status)")
    }
    // Each field is sent on its own, so one rejected field can't block the rest.
    func save(_ r: AudibleBook, to id: String) async throws -> String? {
        var failed: [String] = []
        var saved: [String] = []
        func attempt(_ name: String, _ work: () async throws -> Void) async {
            do { try await work(); saved.append(name) }
            catch { failed.append("\(name) (\((error as? ServerError).map { String($0.status) } ?? error.localizedDescription))") }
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
    func fileInfo(_ id: String) async throws -> [(String, String)] {
        struct Files: Decodable { var Metadata: [FileInfo]? }
        let b: Box<Files> = try await get(url(base!, "/library/metadata/\(id)", token: token))
        return b.MediaContainer.Metadata?.first?.rows ?? []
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
        return found
    }
    var collectionsPath: String { "/library/sections/\(libraryID)/collections" }
    var foldersPath: String? { "/library/sections/\(libraryID)/folder" }
    func collectionID(in path: String) -> String? {
        path.hasPrefix("/library/collections/") ? path.split(separator: "/").dropFirst(2).first.map(String.init) : nil
    }
    func browse(_ path: String) async throws -> [Node] {
        struct Nodes: Decodable { var Metadata: [Node]? }
        let parts = URLComponents(string: path)!
        let query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let b: Box<Nodes> = try await get(url(base!, parts.path, query, token: token))
        return b.MediaContainer.Metadata ?? []
    }
    func details(_ id: String) async throws -> Item? {
        let b: Box<Items> = try await get(url(base!, "/library/metadata/\(id)", token: token))
        return b.MediaContainer.Metadata?.first
    }
    func tracks(_ book: Item) async throws -> [Item] {
        if let folder = book.folder { return try await browse(folder).filter { $0.type == "track" }.compactMap(\.item) }
        let b: Box<Items> = try await get(url(base!, "/library/metadata/\(book.id)/children", token: token))
        return b.MediaContainer.Metadata ?? []
    }
    // Plex tracks progress per file: the file played most recently says where you are in the book.
    func position(of book: Item, in tracks: [Item]) async throws -> RemotePosition? {
        let latest = tracks.indices.filter { tracks[$0].lastViewedAt != nil }
            .max { tracks[$0].lastViewedAt! < tracks[$1].lastViewedAt! }
        guard var i = latest, let stamp = tracks[i].lastViewedAt else { return nil }
        let date = Date(timeIntervalSince1970: Double(stamp))
        let seconds = Double(tracks[i].viewOffset ?? 0) / 1000
        if seconds == 0 {
            guard (tracks[i].viewCount ?? 0) > 0 else { return RemotePosition(date: date) }
            i += 1   // that part was finished
        }
        return RemotePosition(date: date, place: .init(track: i, seconds: seconds))
    }
    func report(_ p: PlaybackUpdate) {
        guard let base, let track = p.current else { return }
        let u = url(base, "/:/timeline", ["ratingKey": track.id, "key": "/library/metadata/\(track.id)", "state": p.state.rawValue,
                    "time": "\(Int(p.seconds * 1000))", "duration": "\(track.duration ?? 0)"], token: token)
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
    func finishedPart(_ p: PlaybackUpdate) {
        guard let base, let track = p.current else { return }
        let u = url(base, "/:/scrobble", ["key": track.id, "identifier": "com.plexapp.plugins.library"], token: token)
        Task { _ = try? await data(u) }
    }
    private func itemURI(_ id: String) -> String {
        return "server://\(server ?? "")/com.plexapp.plugins.library/library/metadata/\(id)"
    }
    // The reading list is an audio playlist of your own, one file from each book, since a Plex playlist holds
    // files rather than whole books. The file's album says which book it stands for.
    var syncsReadingList: Bool { true }
    func canKeepOnServer(_ id: String) -> Bool { !id.isEmpty && id.allSatisfy(\.isNumber) }   // not a folder
    private struct ListEntry { let item: String; let book: String }
    private struct Playlists: Decodable { struct P: Decodable { let ratingKey: String; let title: String }; var Metadata: [P]? }
    private struct Entries: Decodable {
        struct E: Decodable {
            struct Key: Decodable {
                let value: String
                init(from decoder: Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    if let n = try? c.decode(Int.self) { value = String(n) } else { value = try c.decode(String.self) }
                }
            }
            let playlistItemID: Key?
            let parentRatingKey: String?
        }
        var Metadata: [E]?
    }
    // One list per library, named so it's clear in Plex which it is.
    private func readingListTitle() async -> String {
        let name = (try? await libraries().first { $0.id == library }?.title) ?? nil
        return name.map { "Reading List · " + $0 } ?? "Reading List"
    }
    private func readingPlaylistID(_ title: String) async throws -> String? {
        let reply: Box<Playlists> = try await get(url(base!, "/playlists", ["playlistType": "audio"], token: token))
        return reply.MediaContainer.Metadata?.first { $0.title == title }?.ratingKey
    }
    private func readingEntries(_ playlist: String) async throws -> [ListEntry] {
        let reply: Box<Entries> = try await get(url(base!, "/playlists/\(playlist)/items", token: token))
        return (reply.MediaContainer.Metadata ?? []).compactMap { e in
            guard let item = e.playlistItemID?.value, let book = e.parentRatingKey else { return nil }
            return ListEntry(item: item, book: book)
        }
    }
    func readingList() async throws -> [String] {
        guard let playlist = try await readingPlaylistID(await readingListTitle()) else { return [] }
        var seen: Set<String> = []
        return try await readingEntries(playlist).map(\.book).filter { seen.insert($0).inserted }
    }
    // The first file of each book stands in for it.
    private func markers(_ books: [String]) async -> [String] {
        var found: [String] = []
        for book in books {
            if let first = try? await tracks(Item(ratingKey: book, title: "")).first { found.append(first.id) }
        }
        return found
    }
    func saveReadingList(_ ids: [String]) async throws {
        let wanted = ids.filter(canKeepOnServer)
        let title = await readingListTitle()
        guard let playlist = try await readingPlaylistID(title) else {
            let files = await markers(wanted)
            if !files.isEmpty {
                _ = try await data(url(base!, "/playlists", ["type": "audio", "title": title, "smart": "0", "uri": itemURI(files.joined(separator: ","))], token: token), method: "POST")
            }
            return
        }
        // Take off what's no longer wanted, and any second file standing in for the same book.
        var seen: Set<String> = []
        for entry in try await readingEntries(playlist) where !wanted.contains(entry.book) || !seen.insert(entry.book).inserted {
            _ = try await data(url(base!, "/playlists/\(playlist)/items/\(entry.item)", token: token), method: "DELETE")
        }
        var entries = try await readingEntries(playlist)
        let have = Set(entries.map(\.book))
        let files = await markers(wanted.filter { !have.contains($0) })
        if !files.isEmpty {
            _ = try await data(url(base!, "/playlists/\(playlist)/items", ["uri": itemURI(files.joined(separator: ","))], token: token), method: "PUT")
            entries = try await readingEntries(playlist)
        }
        // Then the order you put them in. If a move fails the books are all still there.
        let byBook = Dictionary(entries.map { ($0.book, $0.item) }, uniquingKeysWith: { first, _ in first })
        var current = entries.map(\.book)
        let order = wanted.filter { byBook[$0] != nil }
        var previous: String?
        for (i, book) in order.enumerated() {
            guard let item = byBook[book] else { continue }
            if current.indices.contains(i), current[i] == book { previous = item; continue }
            var query: [String: String] = [:]
            if let previous { query["after"] = previous }
            _ = try? await data(url(base!, "/playlists/\(playlist)/items/\(item)/move", query, token: token), method: "PUT")
            current.removeAll { $0 == book }
            current.insert(book, at: min(i, current.count))
            previous = item
        }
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
    var canScan: Bool { true }
    // Starts a scan of this library. Plex answers at once and keeps scanning in the background.
    func scanLibrary() async throws {
        _ = try await data(url(base!, "/library/sections/\(library!)/refresh", token: token))
    }
    // Plex lists a section as refreshing while it scans. If a version doesn't say, this is nil.
    func isScanning() async -> Bool? {
        struct Section: Decodable { let key: String; var refreshing: LooseFlag? }
        struct List: Decodable { var Directory: [Section]? }
        guard let b: Box<List> = try? await get(url(base!, "/library/sections", token: token)),
              let section = b.MediaContainer.Directory?.first(where: { $0.key == library }),
              let flag = section.refreshing else { return nil }
        return flag.on
    }
    func changeServer() {
        ["base", "token", "library", "server", "manual"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        base = nil; library = nil; token = ""
    }
    // Asks the server to convert a track to a smaller stream.
    private func transcode(_ track: Item, kbps: Int) -> URL {
        url(base!, "/music/:/transcode/universal/start.m3u8", [
            "path": "/library/metadata/\(track.id)", "protocol": "hls", "directPlay": "0", "directStream": "0",
            "musicBitrate": "\(kbps)", "session": UUID().uuidString, "X-Plex-Client-Identifier": clientID, "X-Plex-Platform": "iOS",
            "X-Plex-Client-Profile-Extra": "add-transcode-target(type=musicProfile&context=streaming&protocol=hls&container=mpegts&audioCodec=aac)"
        ], token: token)
    }
    // What to stream: the file itself, or converted down to `kbps` when that's above zero.
    func streamURL(_ track: Item, kbps: Int) -> URL? {
        guard base != nil, let key = track.Media?.first?.Part.first?.key else { return nil }
        return kbps > 0 ? transcode(track, kbps: kbps) : media(key)
    }
    func downloadRequest(_ track: Item, kbps: Int) throws -> URLRequest {
        guard base != nil, let key = track.Media?.first?.Part.first?.key else { throw URLError(.fileDoesNotExist) }
        var request = URLRequest(url: kbps > 0 ? smallCopy(track, kbps: kbps) : media(key))
        request.setValue(clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue("Talehold", forHTTPHeaderField: "X-Plex-Product")
        return request
    }
    // Smaller downloads: the server converts a track to one MP3 file.
    // Plex picks its conversion rules from the platform, and "iOS" has none for a plain MP3 download, so this asks for
    // the Generic profile plus an MP3 target. The session is fixed per track, because Plex refuses (400) a second
    // session for a track it is already converting, which is what every retry used to do.
    private func smallCopyQuery(_ track: Item, kbps: Int) -> [String: String] {
        let session = "talehold-\(clientID.prefix(8))-\(track.id)-\(kbps)"
        return [
            "path": "/library/metadata/\(track.id)", "mediaIndex": "0", "partIndex": "0", "offset": "0",
            "protocol": "http", "directPlay": "0", "directStream": "0", "directStreamAudio": "0", "hasMDE": "1",
            "musicBitrate": "\(kbps)", "maxAudioBitrate": "\(kbps)",
            "session": session, "X-Plex-Session-Identifier": session,
            "X-Plex-Client-Identifier": clientID, "X-Plex-Product": "Talehold", "X-Plex-Version": "1.0",
            "X-Plex-Platform": "Generic", "X-Plex-Client-Profile-Name": "Generic",
            "X-Plex-Client-Profile-Extra": "add-transcode-target(type=musicProfile&context=streaming&protocol=http&container=mp3&audioCodec=mp3)"
        ]
    }
    // Asks Plex whether it can make the smaller copy, and sets up the session the download then uses.
    func prepareDownload(_ track: Item, kbps: Int) async throws {
        guard kbps > 0 else { return }
        struct Decision: Decodable {
            struct Box: Decodable { var generalDecisionCode, transcodeDecisionCode: Int?; var generalDecisionText, transcodeDecisionText: String? }
            let MediaContainer: Box
        }
        let d: Data
        do { d = try await data(url(base!, "/music/:/transcode/universal/decision", smallCopyQuery(track, kbps: kbps), token: token)) }
        catch let e as ServerError { throw TitleError(errorDescription: "Plex couldn’t start converting this book (error \(e.status)).") }
        guard let box = (try? JSONDecoder().decode(Decision.self, from: d))?.MediaContainer else { return }
        let general = box.generalDecisionCode ?? 1000, convert = box.transcodeDecisionCode ?? 1001
        if general >= 2000 || convert >= 2000 {
            let why = [box.transcodeDecisionText, box.generalDecisionText].compactMap { $0 }.first ?? "No reason given."
            throw TitleError(errorDescription: "Plex can’t make a smaller copy: \(why)")
        }
    }
    private func smallCopy(_ track: Item, kbps: Int) -> URL {
        url(base!, "/music/:/transcode/universal/start.mp3", smallCopyQuery(track, kbps: kbps), token: token)
    }
    func setPlayed(_ played: Bool, book: Item, tracks: [Item]) async throws {
        for track in tracks {
            _ = try await data(url(base!, played ? "/:/scrobble" : "/:/unscrobble",
                                   ["key": track.id, "identifier": "com.plexapp.plugins.library"], token: token))
        }
    }
    func signOut() {
        ["account", "base", "token", "library", "manual"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
        accountToken = nil; base = nil; library = nil; token = ""
    }
}
