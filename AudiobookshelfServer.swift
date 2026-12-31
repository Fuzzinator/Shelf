import Foundation
import Observation

// Everything that knows about Audiobookshelf lives in this file.
//
// How it maps onto the app's model:
//   book       a library item; its id is the item id
//   track      one audio file, with id "<item id>_<file id>"
//   progress   Audiobookshelf keeps one position in seconds for the whole book, converted to file + time here
//   sign-in    a short-lived access token (an hour by default) plus a refresh token that changes on every use
@MainActor @Observable final class AudiobookshelfServer: BookServer {
    let kind = ServerKind.audiobookshelf

    // One per server you've signed in to. Tokens are in UserDefaults like Plex's; use Keychain before sharing the app.
    struct Account: Codable {
        var base: URL
        var access: String
        var refresh: String?   // nil on old servers, whose access token never expires
        var name: String
        var isOwner: Bool
    }
    @ObservationIgnored var detached = false
    private static var shared: [String: Account] = UserDefaults.standard.data(forKey: "absAccounts")
        .flatMap { try? JSONDecoder().decode([String: Account].self, from: $0) } ?? [:]
    static func reloadAccounts() {
        shared = UserDefaults.standard.data(forKey: "absAccounts").flatMap { try? JSONDecoder().decode([String: Account].self, from: $0) } ?? [:]
    }
    private(set) var accounts: [String: Account] {
        get { Self.shared }
        set { Self.shared = newValue; UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "absAccounts") }
    }
    private(set) var serverID = UserDefaults.standard.string(forKey: "absServer") ?? ""
    private(set) var libraryID = UserDefaults.standard.string(forKey: "absLibrary") ?? ""
    private var account: Account? { accounts[serverID] }
    var isReady: Bool { account != nil && !libraryID.isEmpty }
    var isOwner: Bool { account?.isOwner ?? false }

    // MARK: - Signing in

    // Signs in without switching to the server, so adding one doesn't disturb what's playing.
    func signIn(address: String, username: String, password: String) async throws -> (serverID: String, libraries: [Library]) {
        guard let base = Self.address(address) else { throw TitleError(errorDescription: "That doesn’t look like a server address.") }
        var request = URLRequest(url: Self.url(base, "login"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("true", forHTTPHeaderField: "x-return-tokens")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        let reply: Login
        do { reply = try JSONDecoder().decode(Login.self, from: try await Self.send(request)) }
        catch let e as ServerError where e.status == 401 { throw TitleError(errorDescription: "Wrong username or password.") }
        catch let e as ServerError where e.status == 429 { throw TitleError(errorDescription: "Too many attempts. Wait a few minutes and try again.") }
        guard let access = reply.user.accessToken ?? reply.user.token else { throw URLError(.userAuthenticationRequired) }

        let id = "abs-" + reply.user.id.replacingOccurrences(of: "-", with: "")
        accounts[id] = Account(base: base, access: access, refresh: reply.user.accessToken == nil ? nil : reply.user.refreshToken,
                               name: base.host ?? "Audiobookshelf", isOwner: ["root", "admin"].contains(reply.user.type))
        return (id, try await libraries(on: id))
    }
    // "books.example.com" gets https; a local address gets http.
    static func address(_ typed: String) -> URL? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.contains("://") {
            let host = String(s.prefix { $0 != ":" && $0 != "/" })
            let local = host == "localhost" || host.hasSuffix(".local") || host.allSatisfy { $0.isNumber || $0 == "." }
            s = (local ? "http://" : "https://") + s
        }
        guard let u = URL(string: s), u.host?.isEmpty == false else { return nil }
        return u
    }
    func source(_ library: Library, on id: String) -> Source? {
        guard let a = accounts[id] else { return nil }
        return Source(server: id, serverName: a.name, library: library.id, libraryTitle: library.title,
                      base: a.base, token: "", owned: a.isOwner, kind: kind)
    }

    // MARK: - Connection

    func use(_ s: Source) {
        serverID = s.server; libraryID = s.library
        if detached { return }
        UserDefaults.standard.set(serverID, forKey: "absServer")
        UserDefaults.standard.set(libraryID, forKey: "absLibrary")
        Scope.server = Scope.name(for: serverID)
    }
    func source(libraryTitle: String?, previous: Source?) -> Source? {
        source(Library(id: libraryID, title: libraryTitle ?? previous?.libraryTitle ?? "Audiobooks"), on: serverID)
    }
    func libraries() async throws -> [Library] { try await libraries(on: serverID) }
    private func libraries(on id: String) async throws -> [Library] {
        struct Reply: Decodable {
            struct Entry: Decodable { let id, name, mediaType: String }
            let libraries: [Entry]
        }
        let r: Reply = try await get("api/libraries", on: id)
        return r.libraries.filter { $0.mediaType == "book" }.map { Library(id: $0.id, title: $0.name) }
    }
    func refreshAccount() async {
        guard let me: Me = try? await get("api/me") else { return }
        accounts[serverID]?.isOwner = ["root", "admin"].contains(me.type)
    }
    func stale() {}
    func validate(force: Bool) async {
        if force || expiresSoon(serverID) { try? await renew(serverID) }
    }
    func reconnect() async throws { try await renew(serverID) }
    func signOut() {
        accounts = [:]; serverID = ""; libraryID = ""
        ["absServer", "absLibrary"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    // MARK: - Tokens

    // Stream and download links carry the access token, so they stop working when it does.
    var linkExpiry: Date? { account.flatMap { Self.expiry($0.access) } }
    func renewLinks() async { try? await renew(serverID) }

    static func expiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        guard let data = Data(base64Encoded: body), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = json["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
    private func expiresSoon(_ id: String) -> Bool {
        accounts[id].flatMap { Self.expiry($0.access) }.map { $0.timeIntervalSinceNow < 120 } ?? false
    }
    // Everything that needs a new token at once shares one request, since each refresh token works only once.
    private static var renewing: [String: Task<Void, Error>] = [:]
    private func renew(_ id: String) async throws {
        if let running = Self.renewing[id] { return try await running.value }
        let task = Task { @MainActor in
            guard let a = self.accounts[id], let refresh = a.refresh else { throw ServerError(status: 401) }
            var request = URLRequest(url: Self.url(a.base, "auth/refresh"), timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue(refresh, forHTTPHeaderField: "x-refresh-token")
            let reply = try JSONDecoder().decode(Login.self, from: try await Self.send(request))
            guard let access = reply.user.accessToken else { throw ServerError(status: 401) }
            self.accounts[id]?.access = access
            if let next = reply.user.refreshToken { self.accounts[id]?.refresh = next }
        }
        Self.renewing[id] = task
        defer { Self.renewing[id] = nil }
        try await task.value
    }

    // MARK: - Requests

    static func url(_ base: URL, _ path: String, _ query: [String: String] = [:]) -> URL {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        // The server may live under a folder, like https://example.com/books.
        c.path = (c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path) + "/" + path
        if !query.isEmpty {
            c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return c.url!
    }
    private nonisolated static func send(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard 200..<300 ~= http.statusCode else { throw ServerError(status: http.statusCode) }
            Log.debug(.network, "Audiobookshelf \(request.httpMethod ?? "GET") \(request.url?.path ?? "") ok")
            return data
        } catch {
            if (error as? URLError)?.code != .cancelled {
                Log.warn(.network, "Audiobookshelf \(request.httpMethod ?? "GET") \(request.url?.path ?? "") failed: \(Log.describe(error))")
            }
            throw error
        }
    }
    @discardableResult
    private func call(_ method: String = "GET", _ path: String, _ query: [String: String] = [:], json: Any? = nil,
                      body: Data? = nil, type: String? = nil, timeout: Double = 30, on id: String? = nil) async throws -> Data {
        if Mode.offline { throw OfflineError() }
        let id = id ?? serverID
        if expiresSoon(id) { try? await renew(id) }
        func attempt() async throws -> Data {
            guard let a = accounts[id] else { throw ServerError(status: 401) }
            var request = URLRequest(url: Self.url(a.base, path, query), timeoutInterval: timeout)
            request.httpMethod = method
            request.setValue("Bearer \(a.access)", forHTTPHeaderField: "Authorization")
            if let json {
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            } else if let body {
                request.httpBody = body
                request.setValue(type, forHTTPHeaderField: "Content-Type")
            }
            return try await Self.send(request)
        }
        do { return try await attempt() }
        catch let e as ServerError where e.status == 401 {
            Log.info(.account, "Audiobookshelf session was refused; renewing it")
            try await renew(id)
            return try await attempt()
        }
    }
    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], timeout: Double = 30, on id: String? = nil) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await call("GET", path, query, timeout: timeout, on: id))
    }

    // MARK: - What the server sends

    private struct Login: Decodable {
        struct User: Decodable { let id, type: String; var token, accessToken, refreshToken: String? }
        let user: User
    }
    private struct Me: Decodable { let type: String; var mediaProgress: [Progress]? }
    private struct Progress: Decodable {
        let libraryItemId: String
        var currentTime: Double?
        var isFinished: Bool?
        var lastUpdate: Double?
    }
    private struct Named: Decodable { let id: String; var name: String }
    private struct Metadata: Decodable {
        var title, authorName, narratorName, seriesName, description, publisher, publishedYear, publishedDate, language: String?
    }
    private struct FileMeta: Decodable { var filename, ext, path: String?; var size: Int64? }
    private struct Tags: Decodable { var tagTitle: String? }
    private struct AudioTrack: Decodable {
        let ino: String
        var duration: Double?
        var metadata: FileMeta?
        var metaTags: Tags?
        var format, codec: String?
        var bitRate, channels: Int?
    }
    private struct Entry: Decodable {
        struct Media: Decodable {
            let metadata: Metadata
            var coverPath: String?
            var numTracks: Int?
            var duration: Double?
            var ebookFormat: String?
            var tracks: [AudioTrack]?
        }
        let id: String
        var path: String?
        var isFile, isMissing: Bool?
        var addedAt, updatedAt: Double?
        let media: Media
    }

    // MARK: - Books

    private func item(_ e: Entry, finished: Bool) -> Item {
        let m = e.media.metadata
        var b = Item(ratingKey: e.id, title: m.title ?? "Untitled")
        b.parentTitle = m.authorName.flatMap { $0.isEmpty ? nil : $0 }
        b.summary = m.description
        b.studio = m.publisher
        b.language = m.language
        b.ebook = e.media.ebookFormat
        b.year = m.publishedYear.flatMap { Int($0) }
        b.originallyAvailableAt = m.publishedDate
        b.addedAt = e.addedAt.map { Int($0 / 1000) }
        b.duration = e.media.duration.map { Int(($0 * 1000).rounded()) }
        if e.media.coverPath != nil { b.thumb = "api/items/\(e.id)/cover?ts=\(Int(e.updatedAt ?? 0))" }
        b.Style = (m.narratorName ?? "").components(separatedBy: ", ").filter { !$0.isEmpty }.map { Item.Tag(tag: $0) }
        // "Saga #2", or several separated by commas.
        if let series = m.seriesName, !series.isEmpty {
            var name = series, number: String?
            if let mark = series.range(of: " #") {
                name = String(series[..<mark.lowerBound])
                number = String(series[mark.upperBound...].prefix { $0 != "," })
            }
            b.Mood = [Item.Tag(tag: "Series: " + name)]
            if let number { b.place = "\(name) · Book \(number)" }
        }
        b.leafCount = 1
        b.viewedLeafCount = finished ? 1 : 0
        return b
    }
    // Every audiobook in the library. Ebook-only and missing items have nothing to play.
    private func entries(timeout: Double = 60) async throws -> [Entry] {
        struct Reply: Decodable { let results: [Entry] }
        let r: Reply = try await get("api/libraries/\(libraryID)/items", ["limit": "0", "minified": "1"], timeout: timeout)
        return r.results.filter { ($0.media.numTracks ?? 0) > 0 && $0.isMissing != true }
    }
    private func allProgress() async throws -> [Progress] {
        let me: Me = try await get("api/me")
        return me.mediaProgress ?? []
    }
    func books() async throws -> [Item] {
        let all = try await entries()
        let done = Set(((try? await allProgress()) ?? []).filter { $0.isFinished == true }.map(\.libraryItemId))
        // The list names authors without their ids, which moving a book between authors needs.
        struct Authors: Decodable { var authors: [Named] }
        let authors: Authors? = try? await get("api/libraries/\(libraryID)/authors")
        let ids = Dictionary((authors?.authors ?? []).map { ($0.name, $0.id) }, uniquingKeysWith: { a, _ in a })
        return all.map {
            var b = item($0, finished: done.contains($0.id))
            b.parentRatingKey = b.parentTitle.flatMap { ids[$0] }
            return b
        }
    }
    private func expanded(_ id: String) async throws -> Entry {
        try await get("api/items/\(id)", ["expanded": "1"])
    }
    func details(_ id: String) async throws -> Item? {
        let e = try await expanded(id)
        let done = (try? await progress(id))??.isFinished == true
        return item(e, finished: done)
    }
    // Audiobookshelf times chapters across the whole book; Talehold wants them per file.
    func chapters(_ book: Item, tracks: [Item]) async throws -> [String: [Chapter]] {
        struct Reply: Decodable {
            struct Media: Decodable {
                struct Mark: Decodable { let start: Double; let title: String? }
                var chapters: [Mark]?
            }
            let media: Media
        }
        let reply: Reply = try await get("api/items/\(book.id)", ["expanded": "1"])
        let marks = (reply.media.chapters ?? []).sorted { $0.start < $1.start }
        var found: [String: [Chapter]] = [:]
        var offset = 0.0
        for track in tracks {
            let length = Double(track.duration ?? 0) / 1000
            var list = marks.filter { $0.start >= offset - 0.5 && $0.start < offset + length - 0.5 }
                .map { Chapter(title: $0.title ?? "", start: max($0.start - offset, 0)) }
            // A chapter that began in the file before carries on into this one.
            if let first = list.first, first.start > 1, let earlier = marks.last(where: { $0.start < offset - 0.5 }) {
                list.insert(Chapter(title: earlier.title ?? "", start: 0), at: 0)
            }
            if list.count > 1 { found[track.id] = list }
            offset += length
        }
        return found
    }
    func tracks(_ book: Item) async throws -> [Item] {
        let e = try await expanded(book.id)
        return (e.media.tracks ?? []).enumerated().map { n, t in
            let name = t.metadata?.filename.map { ($0 as NSString).deletingPathExtension }
            var track = Item(ratingKey: "\(e.id)_\(t.ino)", title: t.metaTags?.tagTitle ?? name ?? "Part \(n + 1)")
            track.parentRatingKey = e.id
            track.parentTitle = e.media.metadata.authorName
            track.duration = t.duration.map { Int(($0 * 1000).rounded()) }
            // Downloads are named after the key, so it ends in the file's extension.
            track.Media = [Item.Medium(Part: [Item.FilePart(key: "api/items/\(e.id)/file/\(t.ino)\(t.metadata?.ext ?? "")",
                                                            file: t.metadata?.path, size: t.metadata?.size)])]
            return track
        }
    }
    func paths() async throws -> [String: [(file: String, title: String)]] {
        var found: [String: [(file: String, title: String)]] = [:]
        for e in try await entries(timeout: 240) {
            guard let path = e.path else { continue }
            let title = e.media.metadata.title ?? ""
            found[e.id] = [(e.isFile == true ? path : path + "/" + title, title)]
        }
        return found
    }

    // MARK: - Collections

    private struct Collection: Decodable { let id, name: String; var books: [Entry]? }
    var collectionsPath: String { "collections/\(libraryID)" }
    func collectionID(in path: String) -> String? {
        path.hasPrefix("collection/") ? String(path.dropFirst("collection/".count)) : nil
    }
    func browse(_ path: String) async throws -> [Node] {
        if let id = collectionID(in: path) {
            let c: Collection = try await get("api/collections/\(id)")
            return (c.books ?? []).map { e in
                let b = item(e, finished: false)
                return Node(key: "book/\(b.id)", title: b.title, ratingKey: b.id, type: "album", parentTitle: b.parentTitle, thumb: b.thumb)
            }
        }
        guard path == collectionsPath else { return [] }
        struct Reply: Decodable { let results: [Collection] }
        let r: Reply = try await get("api/libraries/\(libraryID)/collections", ["limit": "0"])
        return r.results.map { c in
            Node(key: "collection/\(c.id)", title: c.name, ratingKey: c.id, type: "collection",
                 thumb: c.books?.lazy.compactMap { self.item($0, finished: false).thumb }.first, childCount: c.books?.count)
        }
    }
    // The reading list is a playlist of your own. Playlists are private to each user, unlike collections.
    var syncsReadingList: Bool { true }
    private static let readingListName = "Reading List"
    private func readingPlaylist() async throws -> (id: String, ids: [String])? {
        struct Reply: Decodable {
            struct Playlist: Decodable {
                struct Entry: Decodable { let libraryItemId: String }
                let id: String
                let name: String
                var items: [Entry]?
            }
            var results: [Playlist]?
            var playlists: [Playlist]?
        }
        let reply: Reply = try await get("api/libraries/\(libraryID)/playlists")
        guard let found = (reply.results ?? reply.playlists ?? []).first(where: { $0.name == Self.readingListName }) else { return nil }
        return (found.id, (found.items ?? []).map(\.libraryItemId))
    }
    func readingList() async throws -> [String] { try await readingPlaylist()?.ids ?? [] }
    func saveReadingList(_ ids: [String]) async throws {
        func entries(_ list: [String]) -> [[String: String]] { list.map { ["libraryItemId": $0] } }
        guard let current = try await readingPlaylist() else {
            if !ids.isEmpty { try await call("POST", "api/playlists", json: ["libraryId": libraryID, "name": Self.readingListName, "items": entries(ids)]) }
            return
        }
        let add = ids.filter { !current.ids.contains($0) }, remove = current.ids.filter { !ids.contains($0) }
        // Adding first: a playlist that's emptied is deleted by the server.
        if !add.isEmpty { try await call("POST", "api/playlists/\(current.id)/batch/add", json: ["items": entries(add)]) }
        if !remove.isEmpty { try await call("POST", "api/playlists/\(current.id)/batch/remove", json: ["items": entries(remove)]) }
        // The order you put them in. If the server doesn't take this, the books are still all there.
        if ids.count > 1, (current.ids.filter { ids.contains($0) } + add) != ids {
            _ = try? await call("PATCH", "api/playlists/\(current.id)", json: ["items": entries(ids)])
        }
    }
    func createCollection(_ name: String, books: [String]) async throws {
        try await call("POST", "api/collections", json: ["libraryId": libraryID, "name": name, "books": books])
    }
    func add(_ books: [String], toCollection id: String) async throws {
        try await call("POST", "api/collections/\(id)/batch/add", json: ["books": books])
    }
    func remove(_ book: String, fromCollection id: String) async throws {
        try await call("DELETE", "api/collections/\(id)/book/\(book)")
    }
    func renameCollection(_ id: String, to name: String) async throws {
        try await call("PATCH", "api/collections/\(id)", json: ["name": name])
    }
    func deleteCollection(_ id: String) async throws { try await call("DELETE", "api/collections/\(id)") }

    // MARK: - Audio and pictures

    // Covers need no sign-in, so their addresses stay the same and stay cached.
    func artURL(_ book: Item) -> URL? {
        guard !Mode.offline, let base = account?.base, let thumb = book.thumb, let parts = URLComponents(string: thumb) else { return nil }
        var query = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        query["width"] = Mode.lowData ? "300" : "600"
        query["format"] = "jpeg"
        return Self.url(base, parts.path, query)
    }
    private func fileURL(_ track: Item, suffix: String = "") -> URL? {
        guard let a = account, let key = track.Media?.first?.Part.first?.key else { return nil }
        return Self.url(a.base, (key as NSString).deletingPathExtension + suffix, ["token": a.access])
    }
    // Always the original file: Audiobookshelf only converts for its own players.
    func streamURL(_ track: Item, kbps: Int) -> URL? { fileURL(track) }
    // The EPUB attached to the book on the server, if it has one.
    func ebookURL(_ book: Item) -> URL? {
        guard book.ebook?.lowercased() == "epub", let a = account else { return nil }
        return Self.url(a.base, "api/items/\(book.id)/ebook", ["token": a.access])
    }
    func prepareDownload(_ track: Item, kbps: Int) async throws {
        if expiresSoon(serverID) { try await renew(serverID) }
    }
    // The download address respects the account's download permission.
    func downloadRequest(_ track: Item, kbps: Int) throws -> URLRequest {
        guard let url = fileURL(track, suffix: "/download") else { throw URLError(.fileDoesNotExist) }
        return URLRequest(url: url)
    }

    // MARK: - Progress

    // nil when the server has nothing for this book.
    private func progress(_ id: String) async throws -> Progress? {
        do {
            let p: Progress = try await get("api/me/progress/\(id)")
            return p
        } catch let e as ServerError where e.status == 404 { return nil }
    }
    func position(of book: Item, in tracks: [Item]) async throws -> RemotePosition? {
        guard let p = try await progress(book.id), let updated = p.lastUpdate else { return nil }
        let date = Date(timeIntervalSince1970: updated / 1000)
        if p.isFinished == true { return RemotePosition(date: date, place: .init(track: tracks.count, seconds: 0)) }
        guard var rest = p.currentTime, rest > 0, !tracks.isEmpty else { return RemotePosition(date: date) }
        var i = 0
        while i < tracks.count - 1 {
            let length = Double(tracks[i].duration ?? 0) / 1000
            if rest < length { break }
            rest -= length
            i += 1
        }
        return RemotePosition(date: date, place: .init(track: i, seconds: rest))
    }
    func recentlyPlayed() async throws -> [String] {
        Array(try await allProgress()
            .filter { ($0.currentTime ?? 0) > 0 || $0.isFinished == true }
            .sorted { ($0.lastUpdate ?? 0) > ($1.lastUpdate ?? 0) }
            .map(\.libraryItemId).prefix(30))
    }
    private func setProgress(_ id: String, _ fields: [String: Any]) async throws {
        try await call("PATCH", "api/me/progress/\(id)", json: fields)
    }
    // "Finished" is left out: the server clears it by itself when a finished book is started again.
    func report(_ p: PlaybackUpdate) {
        let id = p.book.id, total = p.bookDuration
        guard total > 0 else { return }
        let fields: [String: Any] = ["currentTime": p.bookSeconds, "duration": total, "progress": min(p.bookSeconds / total, 1)]
        Task { _ = try? await setProgress(id, fields) }
    }
    func finishedPart(_ p: PlaybackUpdate) {
        guard p.index == p.tracks.count - 1 else { return }
        let id = p.book.id
        Task { _ = try? await setProgress(id, ["isFinished": true]) }
    }
    func setPlayed(_ played: Bool, book: Item, tracks: [Item]) async throws {
        try await setProgress(book.id, played ? ["isFinished": true] : ["isFinished": false, "currentTime": 0, "progress": 0])
    }

    // MARK: - Admin

    // A track id is "<item id>_<file id>".
    private func split(_ id: String) -> (item: String, file: String?) {
        let parts = id.split(separator: "_", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : (id, nil)
    }
    func fileInfo(_ id: String) async throws -> [(String, String)] {
        let (itemID, file) = split(id)
        let e = try await expanded(itemID)
        guard let t = e.media.tracks?.first(where: { $0.ino == file }) else { return [] }
        let all: [(String, String?)] = [
            ("Title", t.metaTags?.tagTitle), ("Album", e.media.metadata.title), ("Artist", e.media.metadata.authorName),
            ("Duration", t.duration.map { clock($0) }), ("File", t.metadata?.path),
            ("Size", t.metadata?.size.map { $0.formatted(.byteCount(style: .file)) }),
            ("Container", t.format), ("Codec", t.codec), ("Bitrate", t.bitRate.map { "\($0 / 1000) kbps" }),
            ("Channels", t.channels.map(String.init))]
        return all.compactMap { name, value in value.map { (name, $0) } }
    }
    private func update(_ id: String, _ metadata: [String: Any]) async throws {
        try await call("PATCH", "api/items/\(id)/media", json: ["metadata": metadata])
    }
    func save(_ r: AudibleBook, to id: String) async throws -> String? {
        var fields: [String: Any] = [:]
        if let title = r.title { fields["title"] = title }
        if let s = r.publisher_summary { fields["description"] = String(s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression).prefix(2500)) }
        if let p = r.publisher_name { fields["publisher"] = p }
        if let d = r.release_date, !d.isEmpty { fields["publishedDate"] = d; fields["publishedYear"] = String(d.prefix(4)) }
        if let n = r.narrators, !n.isEmpty { fields["narrators"] = n.map(\.name) }
        if let run = r.series?.first {
            fields["series"] = [["id": "new-1", "name": run.title, "sequence": run.sequence ?? ""]]
        }
        var failed: [String] = []
        do { try await update(id, fields); LocalEdits.keepTitle(id, nil) }
        catch { failed.append("details (\(error.localizedDescription))") }
        if let cover = r.product_images?["500"] {
            do { try await setCover(id, link: cover) } catch { failed.append("cover (\(error.localizedDescription))") }
        }
        return failed.isEmpty ? nil : "Failed: \(failed.joined(separator: ", "))."
    }
    func moveBook(_ id: String, toAuthor authorID: String) async throws {
        let author: Named = try await get("api/authors/\(authorID)")
        try await update(id, ["authors": [["id": author.id, "name": author.name]]])
    }
    func moveBook(_ id: String, toNewAuthor name: String) async throws {
        try await update(id, ["authors": [["id": "new-1", "name": name]]])
    }
    func setCover(_ id: String, link: String) async throws {
        try await call("POST", "api/items/\(id)/cover", json: ["url": link], timeout: 120)
    }
    func setCover(_ id: String, jpeg: Data) async throws {
        let edge = "talehold-\(UUID().uuidString)"
        var body = Data("--\(edge)\r\nContent-Disposition: form-data; name=\"cover\"; filename=\"cover.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body.append(jpeg)
        body.append(Data("\r\n--\(edge)--\r\n".utf8))
        try await call("POST", "api/items/\(id)/cover", body: body, type: "multipart/form-data; boundary=\(edge)", timeout: 120)
    }
    var canScan: Bool { true }
    // Starts a scan of this library. The server carries on in the background, and has no way to ask how it's going.
    func scanLibrary() async throws {
        try await call("POST", "api/libraries/\(libraryID)/scan")
    }
    // Deletes one audio file from disk. Once a book has none left, its entry is removed too; other files stay.
    func delete(_ id: String) async throws {
        let (itemID, file) = split(id)
        guard let file else { try await call("DELETE", "api/items/\(itemID)", ["hard": "1"]); return }
        try await call("DELETE", "api/items/\(itemID)/file/\(file)")
        if let e = try? await expanded(itemID), (e.media.tracks ?? []).isEmpty { _ = try? await call("DELETE", "api/items/\(itemID)") }
    }
}
