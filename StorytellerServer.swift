import Foundation
import Observation

// Storyteller as a library to listen from. (Fetching its ebooks for another library is in Reader/Storyteller.swift.)
//
// How it maps onto the app's model:
//   book       a Storyteller book that has an audiobook; its id is the book's uuid
//   track      one original audio file, with id "<uuid>_<number>". A single M4B is one track with chapters.
//   progress   Storyteller keeps a position for each format, as "file#t=seconds", and translates between
//              them, so your place carries over to reading the same book in Storyteller
//   sign-in    a token that lasts 30 days, renewed with the password kept in the keychain
//
// The token also goes in the cookie Storyteller's own web player uses, because AVPlayer and AsyncImage
// send cookies by themselves but can't be given an Authorization header.
@MainActor @Observable final class StorytellerServer: BookServer {
    let kind = ServerKind.storyteller

    struct Account: Codable {
        var base: URL
        var token: String
        var issued: Date
        var username: String
        var name: String
    }
    @ObservationIgnored var detached = false
    private static var shared: [String: Account] = UserDefaults.standard.data(forKey: "stAccounts")
        .flatMap { try? JSONDecoder().decode([String: Account].self, from: $0) } ?? [:]
    static func reloadAccounts() {
        shared = UserDefaults.standard.data(forKey: "stAccounts").flatMap { try? JSONDecoder().decode([String: Account].self, from: $0) } ?? [:]
    }
    private(set) var accounts: [String: Account] {
        get { Self.shared }
        set { Self.shared = newValue; UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "stAccounts") }
    }
    private(set) var serverID = UserDefaults.standard.string(forKey: "stServer") ?? ""
    private(set) var libraryID = UserDefaults.standard.string(forKey: "stLibrary") ?? ""
    private var account: Account? { accounts[serverID] }
    var isReady: Bool { account != nil && !libraryID.isEmpty }
    var isOwner: Bool { false }   // editing the library stays in Storyteller

    private static let lifetime: TimeInterval = 29 * 24 * 3600   // a day short of the server's 30
    @ObservationIgnored private var cached: (date: Date, books: [[String: Any]])?
    @ObservationIgnored private var chapterList: [String: [(title: String, start: Double)]] = [:]   // single-file books
    @ObservationIgnored private var naming: [String: Task<String?, Never>] = [:]
    private static var renewing: [String: Task<Void, Error>] = [:]

    init() { setCookie() }

    // MARK: - Signing in

    // Signs in without switching to the server, so adding one doesn't disturb what's playing.
    func signIn(address: String, username: String, password: String) async throws -> (serverID: String, libraries: [Library]) {
        var typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.contains("://") { typed = AudiobookshelfServer.address(typed)?.absoluteString ?? typed }
        guard let base = StorytellerClient.baseURL(typed) else { throw TitleError(errorDescription: "That doesn’t look like a server address.") }
        let token: String
        do { token = try await Self.token(base, username, password) }
        catch let e as ServerError where e.status == 401 { throw TitleError(errorDescription: "Wrong username or password.") }

        var request = URLRequest(url: Self.url(base, "api/v2/user"), timeoutInterval: 20)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let user = try Self.json(try await Self.send(request).0) as? [String: Any], let userID = user["id"] as? String
        else { throw URLError(.cannotParseResponse) }
        // Only the first 16 characters name this server's folder on the phone, so they have to be the unique part.
        let id = "st-" + userID.replacingOccurrences(of: "-", with: "")
        Keychain.set(password, for: "storyteller-\(id)")
        accounts[id] = Account(base: base, token: token, issued: Date(), username: username, name: base.host ?? "Storyteller")
        setCookie(for: id)
        return (id, [Library(id: "audiobooks", title: "Audiobooks")])
    }
    private static func token(_ base: URL, _ username: String, _ password: String) async throws -> String {
        var request = URLRequest(url: url(base, "api/v2/token"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        func form(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        request.httpBody = Data("usernameOrEmail=\(form(username))&password=\(form(password))".utf8)
        guard let reply = try json(try await send(request).0) as? [String: Any], let token = reply["access_token"] as? String
        else { throw URLError(.userAuthenticationRequired) }
        return token
    }
    func source(_ library: Library, on id: String) -> Source? {
        guard let a = accounts[id] else { return nil }
        return Source(server: id, serverName: a.name, library: library.id, libraryTitle: library.title,
                      base: a.base, token: "", owned: false, kind: kind)
    }

    // MARK: - Connection

    func use(_ s: Source) {
        serverID = s.server; libraryID = s.library
        if detached { setCookie(); return }
        UserDefaults.standard.set(serverID, forKey: "stServer")
        UserDefaults.standard.set(libraryID, forKey: "stLibrary")
        Scope.server = Scope.name(for: serverID)
        cached = nil
        setCookie()
    }
    func source(libraryTitle: String?, previous: Source?) -> Source? {
        source(Library(id: libraryID, title: libraryTitle ?? previous?.libraryTitle ?? "Audiobooks"), on: serverID)
    }
    func libraries() async throws -> [Library] { [Library(id: "audiobooks", title: "Audiobooks")] }
    func refreshAccount() async {}
    func stale() { cached = nil }
    func validate(force: Bool) async {
        if force || expiresSoon(serverID) { try? await renew(serverID) }
        setCookie()
    }
    func reconnect() async throws { try await renew(serverID) }
    func signOut() {
        for (id, a) in accounts {
            Keychain.set(nil, for: "storyteller-\(id)")
            HTTPCookieStorage.shared.cookies(for: a.base)?.filter { $0.name == "st_token" }.forEach(HTTPCookieStorage.shared.deleteCookie)
        }
        accounts = [:]; serverID = ""; libraryID = ""; cached = nil
        ["stServer", "stLibrary"].forEach { UserDefaults.standard.removeObject(forKey: $0) }
    }

    // MARK: - Tokens

    var linkExpiry: Date? { account.map { $0.issued.addingTimeInterval(Self.lifetime) } }
    func renewLinks() async { try? await renew(serverID) }
    private func expiresSoon(_ id: String) -> Bool {
        accounts[id].map { $0.issued.addingTimeInterval(Self.lifetime - 120) < Date() } ?? false
    }
    private func renew(_ id: String) async throws {
        if let running = Self.renewing[id] { return try await running.value }
        let task = Task { @MainActor in
            guard let a = self.accounts[id], let password = Keychain.get("storyteller-\(id)") else { throw ServerError(status: 401) }
            let token = try await Self.token(a.base, a.username, password)
            self.accounts[id]?.token = token
            self.accounts[id]?.issued = Date()
            self.setCookie(for: id)
        }
        Self.renewing[id] = task
        defer { Self.renewing[id] = nil }
        try await task.value
    }
    private func setCookie(for id: String? = nil) {
        guard let a = accounts[id ?? serverID], let host = a.base.host else { return }
        var properties: [HTTPCookiePropertyKey: Any] = [.name: "st_token", .value: a.token, .domain: host, .path: "/",
                                                        .expires: a.issued.addingTimeInterval(Self.lifetime)]
        if a.base.scheme == "https" { properties[.secure] = "TRUE" }
        if let cookie = HTTPCookie(properties: properties) { HTTPCookieStorage.shared.setCookie(cookie) }
    }

    // MARK: - Requests

    // `path` is already percent-encoded and may carry a query.
    private static func url(_ base: URL, _ path: String) -> URL {
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/" + path) ?? base
    }
    // The same encoding as JavaScript's encodeURIComponent, which is how Storyteller names files in positions.
    private static func encode(_ name: String) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return name.split(separator: "/").map { $0.addingPercentEncoding(withAllowedCharacters: plain) ?? String($0) }.joined(separator: "/")
    }
    private static func json(_ data: Data) throws -> Any { try JSONSerialization.jsonObject(with: data) }
    private nonisolated static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard 200..<300 ~= http.statusCode else { throw ServerError(status: http.statusCode) }
            Log.debug(.network, "Storyteller \(request.httpMethod ?? "GET") \(request.url?.path ?? "") ok")
            return (data, http)
        } catch {
            if (error as? URLError)?.code != .cancelled {
                Log.warn(.network, "Storyteller \(request.httpMethod ?? "GET") \(request.url?.path ?? "") failed: \(Log.describe(error))")
            }
            throw error
        }
    }
    @discardableResult
    private func call(_ path: String, method: String = "GET", body: [String: Any]? = nil,
                      range: String? = nil, timeout: Double = 30) async throws -> (Data, HTTPURLResponse) {
        if Mode.offline { throw OfflineError() }
        let id = serverID
        if expiresSoon(id) { try? await renew(id) }
        func attempt() async throws -> (Data, HTTPURLResponse) {
            guard let a = accounts[id] else { throw ServerError(status: 401) }
            var request = URLRequest(url: Self.url(a.base, path), timeoutInterval: timeout)
            request.httpMethod = method
            request.setValue("Bearer \(a.token)", forHTTPHeaderField: "Authorization")
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            return try await Self.send(request)
        }
        do { return try await attempt() }
        catch let e as ServerError where e.status == 401 {
            try await renew(id)
            return try await attempt()
        }
    }
    // nil when the server has nothing there.
    private func object(_ path: String) async throws -> [String: Any]? {
        do { return try Self.json(try await call(path).0) as? [String: Any] }
        catch let e as ServerError where e.status == 404 { return nil }
    }

    // MARK: - Books

    private func allBooks(maxAge: TimeInterval = 0) async throws -> [[String: Any]] {
        if let c = cached, -c.date.timeIntervalSinceNow < maxAge { return c.books }
        guard let list = try Self.json(try await call("api/v2/books", timeout: 120).0) as? [[String: Any]]
        else { throw URLError(.cannotParseResponse) }
        // Ebook-only books and ones whose audio is gone have nothing to play.
        let found = list.filter {
            guard let audio = $0["audiobook"] as? [String: Any] else { return false }
            return (audio["missing"] as? NSNumber)?.boolValue != true
        }
        cached = (Date(), found)
        return found
    }
    private func item(_ o: [String: Any]) -> Item? {
        guard let id = o["uuid"] as? String, let title = o["title"] as? String else { return nil }
        func names(_ key: String) -> [String] { (o[key] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
        let audio = o["audiobook"] as? [String: Any]
        var b = Item(ratingKey: id, title: title)
        let authors = names("authors")
        b.parentTitle = authors.isEmpty ? nil : authors.joined(separator: ", ")
        b.parentRatingKey = (o["authors"] as? [[String: Any]])?.first?["uuid"] as? String
        b.summary = (o["description"] as? String)?.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        b.language = o["language"] as? String
        b.Style = names("narrators").map { Item.Tag(tag: $0) }
        if let series = (o["series"] as? [[String: Any]])?.first, let name = series["name"] as? String {
            b.Mood = [Item.Tag(tag: "Series: " + name)]
            if let n = series["position"] as? Double { b.place = "\(name) · Book \(n == n.rounded() ? String(Int(n)) : String(n))" }
        }
        if let date = o["publicationDate"] as? String {
            b.originallyAvailableAt = String(date.prefix(10))
            b.year = Int(date.prefix(4))
        }
        if let added = o["createdAt"] as? String {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX"); parser.timeZone = TimeZone(identifier: "UTC")
            parser.dateFormat = "yyyy-MM-dd HH:mm:ss"
            b.addedAt = parser.date(from: String(added.prefix(19)).replacingOccurrences(of: "T", with: " ")).map { Int($0.timeIntervalSince1970) }
        }
        b.duration = (audio?["duration"] as? Double).map { Int(($0 * 1000).rounded()) }
        // The version changes when the book does, so a new cover isn't hidden by the cached one.
        let version = (o["updatedAt"] as? String ?? "").filter(\.isNumber)
        b.thumb = "api/v2/books/\(id)/cover?audio=true&w=600&h=600&v=\(version)"
        let readaloud = o["readaloud"] as? [String: Any]
        // The read-along edition if there is one, otherwise the plain ebook. Either way it's an EPUB.
        if readaloud?["status"] as? String == "ALIGNED" { b.ebook = "readaloud" }
        else if o["ebook"] is [String: Any] { b.ebook = "ebook" }
        b.leafCount = 1
        b.viewedLeafCount = (o["status"] as? [String: Any])?["name"] as? String == "Read" ? 1 : 0
        return b
    }
    func books() async throws -> [Item] { try await allBooks().compactMap { item($0) } }
    func details(_ id: String) async throws -> Item? { try await object("api/v2/books/\(id)").flatMap { item($0) } }
    func paths() async throws -> [String: [(file: String, title: String)]] { [:] }   // the server names series itself

    func tracks(_ book: Item) async throws -> [Item] {
        guard let manifest = try await object("api/v2/books/\(book.id)/listen/manifest.json"),
              let files = manifest["readingOrder"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
        func track(_ n: Int, _ title: String, _ seconds: Double, _ key: String, _ size: Int64?) -> Item {
            var t = Item(ratingKey: "\(book.id)_\(n)", title: title)
            t.parentRatingKey = book.id
            t.parentTitle = book.parentTitle
            t.duration = Int((seconds * 1000).rounded())
            t.Media = [Item.Medium(Part: [Item.FilePart(key: key, file: nil, size: size)])]
            return t
        }
        // For a single M4B the server lists converted copies of each chapter. The original file is better, and
        // is what positions are measured in, so it's played whole and the list is used for its chapters.
        let split = (manifest["links"] as? [[String: Any]] ?? []).contains { $0["href"] as? String == "m4b" }
        if split {
            var start = 0.0
            chapterList[book.id] = files.enumerated().map { n, f in
                defer { start += f["duration"] as? Double ?? 0 }
                return (f["title"] as? String ?? "Chapter \(n + 1)", start)
            }
            let key: String
            if let name = await fileName(book.id) { key = "api/v2/books/\(book.id)/listen/\(name)" }
            else { key = "api/v2/books/\(book.id)/files/book.m4b" }   // plays, but the place can't be sent
            return [track(0, book.title, start, key, nil)]
        }
        chapterList[book.id] = nil
        return files.enumerated().compactMap { n, f in
            guard let href = f["href"] as? String else { return nil }
            let name = (href as NSString).deletingPathExtension
            return track(n, name, f["duration"] as? Double ?? 0, "api/v2/books/\(book.id)/listen/\(Self.encode(href))",
                         (f["size"] as? NSNumber)?.int64Value)
        }
    }
    func chapters(_ book: Item, tracks: [Item]) async throws -> [String: [Chapter]] {
        guard tracks.count == 1, let list = chapterList[book.id], list.count > 1 else { return [:] }
        return [tracks[0].id: list.map { Chapter(title: $0.title, start: $0.start) }]
    }

    // The M4B's name, percent-encoded. Storyteller doesn't list it anywhere small, so it's taken from a saved
    // position if there is one, and otherwise from the index at the end of the packaged download. Kept for good.
    private func fileName(_ book: String) async -> String? {
        let store = "stFile-\(serverID)-\(book)"
        if let known = UserDefaults.standard.string(forKey: store) { return known }
        if let running = naming[book] { return await running.value }
        let task = Task { @MainActor () -> String? in
            if let p = try? await self.object("api/v3/books/\(book)/progress?format=audiobook"),
               let file = (p["references"] as? [String])?.first?.components(separatedBy: "#").first,
               file.lowercased().hasSuffix(".m4b") { return file }
            let path = "api/v2/books/\(book)/files?format=audiobook-rpf"
            guard let first = try? await self.call(path, range: "bytes=0-0", timeout: 180), first.1.statusCode == 206,
                  let size = first.1.value(forHTTPHeaderField: "Content-Range")?.components(separatedBy: "/").last.flatMap({ Int64($0) }),
                  let end = try? await self.call(path, range: "bytes=\(max(size - 8192, 0))-", timeout: 180), end.1.statusCode == 206
            else { return nil }
            return Self.zipNames(end.0).first { $0.lowercased().hasSuffix(".m4b") }.map { Self.encode($0) }
        }
        naming[book] = task
        let name = await task.value
        naming[book] = nil
        if let name { UserDefaults.standard.set(name, forKey: store) }
        return name
    }
    // File names from a zip's central directory: a signature, the name's length at 28, the name at 46.
    private static func zipNames(_ data: Data) -> [String] {
        let bytes = [UInt8](data)
        guard bytes.count > 46 else { return [] }
        return (0...(bytes.count - 46)).compactMap { i in
            guard bytes[i] == 0x50, bytes[i + 1] == 0x4B, bytes[i + 2] == 0x01, bytes[i + 3] == 0x02 else { return nil }
            let length = Int(bytes[i + 28]) | Int(bytes[i + 29]) << 8
            guard i + 46 + length <= bytes.count else { return nil }
            return String(bytes: bytes[(i + 46)..<(i + 46 + length)], encoding: .utf8)
        }
    }

    // MARK: - Collections (read only)

    var collectionsPath: String { "st-collections" }
    func collectionID(in path: String) -> String? {
        path.hasPrefix("collection/") ? String(path.dropFirst("collection/".count)) : nil
    }
    func browse(_ path: String) async throws -> [Node] {
        let all = try await allBooks(maxAge: 60)
        func collections(_ o: [String: Any]) -> [[String: Any]] { o["collections"] as? [[String: Any]] ?? [] }
        if let id = collectionID(in: path) {
            return all.filter { collections($0).contains { $0["uuid"] as? String == id } }.compactMap { item($0) }.map {
                Node(key: "book/\($0.id)", title: $0.title, ratingKey: $0.id, type: "album", parentTitle: $0.parentTitle, thumb: $0.thumb)
            }
        }
        guard path == collectionsPath else { return [] }
        var found: [String: (name: String, books: [Item])] = [:]
        for o in all {
            guard let book = item(o) else { continue }
            for c in collections(o) {
                guard let id = c["uuid"] as? String, let name = c["name"] as? String else { continue }
                found[id, default: (name, [])].books.append(book)
            }
        }
        return found.sorted { $0.value.name.localizedStandardCompare($1.value.name) == .orderedAscending }.map { id, c in
            Node(key: "collection/\(id)", title: c.name, ratingKey: id, type: "collection", thumb: c.books.first?.thumb, childCount: c.books.count)
        }
    }

    // MARK: - Audio and pictures

    func artURL(_ book: Item) -> URL? {
        guard !Mode.offline, let base = account?.base, let thumb = book.thumb else { return nil }
        return Self.url(base, thumb)
    }
    // Always the original file: Storyteller only converts for its own players.
    func streamURL(_ track: Item, kbps: Int) -> URL? {
        guard let base = account?.base, var key = track.Media?.first?.Part.first?.key else { return nil }
        if key.hasSuffix("/files/book.m4b") { key = String(key.dropLast("/book.m4b".count)) + "?format=audiobook" }
        return Self.url(base, key)
    }
    func ebookURL(_ book: Item) -> URL? {
        guard let format = book.ebook, let base = account?.base else { return nil }
        return Self.url(base, "api/v2/books/\(book.id)/files?format=\(format)")
    }
    func prepareDownload(_ track: Item, kbps: Int) async throws {
        if expiresSoon(serverID) { try await renew(serverID) }
        setCookie()
    }
    func downloadRequest(_ track: Item, kbps: Int) throws -> URLRequest {
        guard let url = streamURL(track, kbps: 0), let a = account else { throw URLError(.fileDoesNotExist) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(a.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    // MARK: - Progress

    // The track's file name as positions use it, or nil if it isn't known.
    private func name(of track: Item) -> String? {
        guard let key = track.Media?.first?.Part.first?.key, let r = key.range(of: "/listen/") else { return nil }
        return String(key[r.upperBound...])
    }
    private static let isoDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    // Where "file#t=seconds" is in these tracks. The web player names an M4B's chapter copies instead
    // ("00003-00001.mp3"), with the time counted from the start of that chapter.
    private func place(file: String, seconds: Double, book: String, tracks: [Item]) -> RemotePosition.Place? {
        if let i = tracks.firstIndex(where: { name(of: $0) == file }) { return .init(track: i, seconds: seconds) }
        if tracks.count == 1, let list = chapterList[book], file.range(of: "^\\d{5}-00001\\.", options: .regularExpression) != nil,
           let n = Int(file.prefix(5)), list.indices.contains(n) {
            return .init(track: 0, seconds: list[n].start + seconds)
        }
        return nil
    }
    private func place(progression: Double, tracks: [Item]) -> RemotePosition.Place? {
        var rest = tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 } * progression
        guard rest > 0 else { return nil }
        for (i, t) in tracks.enumerated() {
            let length = Double(t.duration ?? 0) / 1000
            if rest < length || i == tracks.count - 1 { return .init(track: i, seconds: min(rest, length)) }
            rest -= length
        }
        return nil
    }
    func position(of book: Item, in tracks: [Item]) async throws -> RemotePosition? {
        // The audiobook position is exact. The older one is shared by all formats, and servers without the newer
        // API only have that, so whichever was written last wins.
        let audio = try await object("api/v3/books/\(book.id)/progress?format=audiobook")
        let shared = try await object("api/v2/books/\(book.id)/positions")

        let audioDate = (audio?["modified"] as? String).flatMap { Self.isoDate.date(from: $0) }
        let sharedDate = (shared?["timestamp"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        let date: Date
        var progression: Double?, reference: (file: String, seconds: Double)?
        if let audio, let audioDate, audioDate >= (sharedDate?.addingTimeInterval(-1) ?? .distantPast) {
            date = audioDate
            progression = audio["progression"] as? Double
            if let parts = (audio["references"] as? [String])?.first?.components(separatedBy: "#t="), parts.count == 2,
               let t = Double(parts[1].prefix { $0 != "," }) { reference = (parts[0], t) }
        } else if let shared, let sharedDate, let locator = shared["locator"] as? [String: Any] {
            date = sharedDate
            let at = locator["locations"] as? [String: Any]
            progression = at?["totalProgression"] as? Double
            if (locator["type"] as? String)?.hasPrefix("audio") == true, let file = locator["href"] as? String,
               let t = (at?["fragments"] as? [String])?.first(where: { $0.hasPrefix("t=") }).flatMap({ Double($0.dropFirst(2)) }) {
                reference = (file, t)
            }
        } else { return nil }

        if (progression ?? 0) >= 0.999 { return RemotePosition(date: date, place: .init(track: tracks.count, seconds: 0)) }
        let exact = reference.flatMap { place(file: $0.file, seconds: $0.seconds, book: book.id, tracks: tracks) }
        return RemotePosition(date: date, place: exact ?? progression.flatMap { place(progression: $0, tracks: tracks) })
    }
    func recentlyPlayed() async throws -> [String] {
        func when(_ o: [String: Any]) -> Double? { (o["position"] as? [String: Any])?["timestamp"] as? Double }
        return Array(try await allBooks().filter { when($0) != nil }.sorted { when($0)! > when($1)! }
            .compactMap { $0["uuid"] as? String }.prefix(30))
    }
    private func send(_ book: String, file: String, seconds: Double, progression: Double, date: Date) async throws {
        guard let base = account?.base else { return }
        let fraction = min(max(progression, 0), 1), time = String(format: "%.3f", seconds)
        do {
            try await call("api/v3/books/\(book)/progress?format=audiobook", method: "POST", body: [
                "modified": Self.isoDate.string(from: date),
                "device": ["id": base.absoluteString, "name": "Talehold"],
                "progression": fraction,
                "references": ["\(file)#t=\(time)"]])
        } catch let e as ServerError where e.status == 409 {
            return   // the server has somewhere newer
        } catch let e as ServerError where e.status == 404 || e.status == 405 {
            let types = ["mp3": "audio/mpeg", "ogg": "audio/ogg", "opus": "audio/ogg", "flac": "audio/flac"]
            try await call("api/v2/books/\(book)/positions", method: "POST", body: [
                "timestamp": Int(date.timeIntervalSince1970 * 1000),
                "locator": ["href": file, "type": types[(file as NSString).pathExtension.lowercased()] ?? "audio/mp4",
                            "locations": ["fragments": ["t=\(time)"], "totalProgression": fraction]]])
        }
    }
    func report(_ p: PlaybackUpdate) {
        guard let track = p.current, let file = name(of: track), p.bookDuration > 0 else { return }
        let id = p.book.id, seconds = p.seconds, progression = p.bookSeconds / p.bookDuration, date = Date()
        Task { _ = try? await send(id, file: file, seconds: seconds, progression: progression, date: date) }
    }
    private func setStatus(_ book: String, _ status: String) async throws {
        guard let list = try Self.json(try await call("api/v2/statuses").0) as? [[String: Any]],
              let id = list.first(where: { $0["name"] as? String == status })?["uuid"] as? String else { throw UnsupportedError() }
        try await call("api/v2/books/\(book)/status", method: "PUT", body: ["status": id])
        cached = nil
    }
    func finishedPart(_ p: PlaybackUpdate) {
        guard p.index == p.tracks.count - 1 else { return }
        let id = p.book.id
        Task { _ = try? await setStatus(id, "Read") }
    }
    func setPlayed(_ played: Bool, book: Item, tracks: [Item]) async throws {
        if !played, let file = tracks.first.flatMap({ name(of: $0) }) {
            try await send(book.id, file: file, seconds: 0, progression: 0, date: Date())
        }
        try await setStatus(book.id, played ? "Read" : "To read")
    }
}
