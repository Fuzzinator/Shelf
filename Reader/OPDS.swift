import SwiftUI
import Security

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Talehold", kSecAttrAccount as String: key]
    }
    static func get(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func set(_ value: String?, for key: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

// A place that serves ebooks over OPDS, the catalog format Kavita, Calibre-Web, Komga and others share.
enum EbookServerKind: String, Codable, CaseIterable { case opds, storyteller }

struct OPDSServer: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var address = ""    // for Kavita, the OPDS address from your account settings, key included. For Storyteller, its web address
    var username = ""   // Calibre-Web, Komga and Storyteller want one; Kavita doesn't
    var kind = EbookServerKind.opds

    init() {}
    // Servers saved before there were kinds are catalogs.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        address = try c.decodeIfPresent(String.self, forKey: .address) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        kind = try c.decodeIfPresent(EbookServerKind.self, forKey: .kind) ?? .opds
    }
    enum CodingKeys: String, CodingKey { case id, name, address, username, kind }
    var password: String {
        get { Keychain.get("opds-\(id.uuidString)") ?? "" }
        nonmutating set { Keychain.set(newValue, for: "opds-\(id.uuidString)") }
    }
}

@MainActor @Observable final class OPDSServers {
    static let shared = OPDSServers()
    private(set) var list: [OPDSServer] = []
    private init() {
        list = UserDefaults.standard.data(forKey: "opdsServers").flatMap { try? JSONDecoder().decode([OPDSServer].self, from: $0) } ?? []
    }
    func reload() {
        list = UserDefaults.standard.data(forKey: "opdsServers").flatMap { try? JSONDecoder().decode([OPDSServer].self, from: $0) } ?? []
    }
    func save(_ server: OPDSServer) {
        if let i = list.firstIndex(where: { $0.id == server.id }) { list[i] = server } else { list.append(server) }
        persist()
    }
    func remove(_ server: OPDSServer) {
        list.removeAll { $0.id == server.id }
        server.password = ""
        persist()
    }
    private func persist() { UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: "opdsServers") }
}

struct OPDSLink {
    let rel, type: String
    let url: URL
    var isAcquisition: Bool { rel.hasPrefix("http://opds-spec.org/acquisition") }
    // A link to another catalog page.
    var isFeed: Bool { !isAcquisition && type.contains("atom+xml") && rel != "search" && rel != "self" && rel != "start" && rel != "up" }
}
struct OPDSEntry { let title, author, summary: String; let links: [OPDSLink] }
struct OPDSFeed { let title: String; let entries: [OPDSEntry]; let links: [OPDSLink] }

struct OPDSClient {
    let server: OPDSServer
    let base: URL
    init?(_ server: OPDSServer) {
        guard let url = URL(string: server.address.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "%20")),
              url.scheme?.hasPrefix("http") == true else { return nil }
        self.server = server; base = url
    }
    func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 25
        r.setValue("application/atom+xml, application/xml, text/xml, */*", forHTTPHeaderField: "Accept")
        if !server.username.isEmpty {
            r.setValue("Basic " + Data("\(server.username):\(server.password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        return r
    }
    private func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(url))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
    func feed(_ url: URL) async throws -> OPDSFeed {
        guard let root = XParser.parse(try await fetch(url)), root.name == "feed" else { throw URLError(.cannotParseResponse) }
        func links(_ node: XNode) -> [OPDSLink] {
            node.kids("link").compactMap { l in
                guard let href = l.attrs["href"], !href.isEmpty,
                      let target = URL(string: href.replacingOccurrences(of: " ", with: "%20"), relativeTo: url)?.absoluteURL else { return nil }
                return OPDSLink(rel: l.attrs["rel"] ?? "", type: l.attrs["type"] ?? "", url: target)
            }
        }
        func clean(_ s: String?) -> String { (s ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let entries = root.kids("entry").map { e in
            OPDSEntry(title: clean(e.kids("title").first?.allText), author: clean(e.find("author")?.find("name")?.allText),
                      summary: clean((e.kids("summary").first ?? e.kids("content").first)?.allText), links: links(e))
        }
        return OPDSFeed(title: clean(root.kids("title").first?.allText), entries: entries, links: links(root))
    }

    // Finds the catalog's search, whichever way it advertises it.
    func search(_ term: String) async throws -> OPDSFeed {
        let encoded = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#"))) ?? term
        func fill(_ template: String, relativeTo page: URL) -> URL? {
            let text = template.replacingOccurrences(of: "{searchTerms}", with: encoded)
                .replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
                .replacingOccurrences(of: " ", with: "%20")
            return URL(string: text, relativeTo: page)?.absoluteURL
        }
        let root = try await feed(base)
        for link in root.links where link.rel == "search" {
            let raw = link.url.absoluteString.removingPercentEncoding ?? link.url.absoluteString
            if raw.contains("{searchTerms}"), let url = fill(raw, relativeTo: base) { return try await feed(url) }
            // Otherwise it points at an OpenSearch description, which holds the address to use.
            if let description = XParser.parse(try await fetch(link.url)),
               let template = description.all("Url").first(where: { ($0.attrs["type"] ?? "").contains("atom") })?.attrs["template"],
               let url = fill(template, relativeTo: link.url) { return try await feed(url) }
        }
        // Kavita's search address, in case it isn't advertised.
        if base.path.contains("/api/opds/"), let url = URL(string: base.absoluteString + "/series?query=" + encoded) { return try await feed(url) }
        throw URLError(.unsupportedURL)
    }
}

struct EbookCandidate: Identifiable {
    let id = UUID()
    let server: OPDSServer
    let title, author, format: String
    let url: URL
    var score: Double
    var fallback: URL? = nil      // another file to try if this one can't be had
    var narrated = false          // a read-along edition, with its own sentence timings
}

@MainActor enum EbookFinder {
    // How alike two titles are, from 0 to 1.
    static func similarity(_ a: String, _ b: String) -> Double {
        func tokens(_ s: String) -> Set<String> {
            Set(s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { !["the", "a", "an", "of", "and"].contains($0) })
        }
        let x = tokens(a), y = tokens(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        let both = Double(x.intersection(y).count)
        return max(both / Double(x.union(y).count), 0.85 * both / Double(min(x.count, y.count)))
    }
    private static func best(_ links: [OPDSLink]) -> (format: String, url: URL)? {
        let options = links.filter(\.isAcquisition).compactMap { l -> (String, URL)? in
            BookOpener.format(forMIME: l.type, path: l.url.path).map { ($0, l.url) }
        }
        return options.min { (BookOpener.preference.firstIndex(of: $0.0) ?? 99) < (BookOpener.preference.firstIndex(of: $1.0) ?? 99) }
    }

    static func search(for book: Item, in servers: [OPDSServer]) async -> [EbookCandidate] {
        var all: [EbookCandidate] = []
        // "Title: A Subtitle" is usually listed by the title alone.
        let term = book.title.components(separatedBy: ":").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? book.title
        for original in servers {
            var server = original
            if server.kind == .storyteller, let storyteller = StorytellerClient(server) {
                if let found = try? await storyteller.candidates(for: book), !found.isEmpty { all += found; continue }
                // Its own library didn't answer, so try its catalog, which uses the same sign-in.
                server.address = storyteller.catalogAddress
            }
            guard let client = OPDSClient(server), let results = try? await client.search(term) else { continue }
            var budget = 14   // pages to open per server, since Kavita nests files a few levels down
            func add(_ entry: OPDSEntry, top: String) -> Bool {
                guard let choice = best(entry.links) else { return false }
                var score = max(similarity(book.title, entry.title), similarity(book.title, top))
                let surnames = book.author.lowercased().split(separator: " ").map(String.init).filter { $0.count > 2 }
                if surnames.contains(where: { entry.author.lowercased().contains($0) }) { score = min(1, score + 0.1) }
                let name = entry.title == top || top.isEmpty ? entry.title : "\(top) – \(entry.title)"
                all.append(EbookCandidate(server: server, title: name, author: entry.author, format: choice.format, url: choice.url, score: score))
                return true
            }
            func visit(_ entries: [OPDSEntry], top: String?, depth: Int) async {
                for entry in entries {
                    if add(entry, top: top ?? "") { continue }
                    let name = top ?? entry.title
                    guard depth < 4, budget > 0, similarity(book.title, name) >= 0.5, let next = entry.links.first(where: \.isFeed) else { continue }
                    budget -= 1
                    if let page = try? await client.feed(next.url) { await visit(page.entries, top: name, depth: depth + 1) }
                }
            }
            await visit(results.entries, top: nil, depth: 0)
        }
        return all.filter { $0.score >= 0.3 }.sorted { $0.score > $1.score }
    }

    static func download(_ c: EbookCandidate) async throws -> URL {
        for url in [c.url] + (c.fallback.map { [$0] } ?? []) {
            let request: URLRequest
            if c.server.kind == .storyteller, c.url.path.contains("/api/v2/") {
                guard let client = StorytellerClient(c.server), let r = try? await client.request(url) else { continue }
                request = r
            } else {
                guard let client = OPDSClient(c.server) else { continue }
                request = client.request(url)
            }
            guard let (temp, response) = try? await URLSession.shared.download(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + c.format)
            try FileManager.default.moveItem(at: temp, to: file)
            return file
        }
        throw EbookError.failed
    }
}

struct OPDSServerEditor: View {
    @State var server: OPDSServer
    @State private var password: String
    @State private var testing = false
    @State private var result: String?
    @Environment(\.dismiss) private var dismiss
    private let servers = OPDSServers.shared

    init(server: OPDSServer) { _server = State(initialValue: server); _password = State(initialValue: server.password) }

    var body: some View {
        Form {
            Section {
                Picker("Kind", selection: $server.kind) {
                    Text("Catalog (OPDS)").tag(EbookServerKind.opds)
                    Text("Storyteller").tag(EbookServerKind.storyteller)
                }
                TextField("Name", text: $server.name)
                TextField("Address", text: $server.address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("Server") } footer: {
                Text(server.kind == .storyteller
                     ? "The address you open Storyteller at, like https://storyteller.example.com. Storyteller makes read-along EPUBs, which let the text follow the narration exactly."
                     : "For Kavita, turn on OPDS in the server settings, then copy the OPDS address from your account settings. It looks like https://your-server/api/opds/your-key and includes the key.")
            }
            Section {
                TextField(server.kind == .storyteller ? "Username or email" : "Username", text: $server.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password)
            } header: { Text("Sign in") } footer: {
                Text(server.kind == .storyteller ? "Your Storyteller account." : "Calibre-Web and Komga ask for these. Kavita doesn’t, since the key in its address does it.")
            }
            Section {
                Button { Task { await test() } } label: { HStack { Text("Test connection"); Spacer(); if testing { ProgressView() } } }
                    .disabled(testing || !valid)
                if let result { Text(result).font(.footnote).foregroundStyle(.secondary) }
            }
            if servers.list.contains(where: { $0.id == server.id }) {
                Section { Button("Remove server", role: .destructive) { servers.remove(server); dismiss() } }
            }
        }
        .navigationTitle(server.name.isEmpty ? "Ebook server" : server.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Save") {
                if server.name.trimmingCharacters(in: .whitespaces).isEmpty { server.name = URL(string: server.address)?.host ?? "Ebook server" }
                server.password = password
                servers.save(server); dismiss()
            }.disabled(!valid)
        }
    }
    private var valid: Bool { server.kind == .storyteller ? StorytellerClient.baseURL(server.address) != nil : OPDSClient(server) != nil }
    private func test() async {
        testing = true; defer { testing = false }
        var probe = server
        Keychain.set(password, for: "opds-\(server.id.uuidString)")
        do {
            if probe.kind == .storyteller {
                guard let client = StorytellerClient(probe) else { result = "That doesn’t look like a web address."; return }
                if let books = try? await client.books() {
                    result = "Signed in. Storyteller has \(books.count) \(books.count == 1 ? "book" : "books")."
                    return
                }
                // Signing in or reading the library didn't work, so check the catalog, which Storyteller always has.
                probe.address = client.catalogAddress
            }
            guard let client = OPDSClient(probe) else { result = "That doesn’t look like a web address."; return }
            let feed = try await client.feed(client.base)
            result = "Connected. “\(feed.title.isEmpty ? "Catalog" : feed.title)” has \(feed.entries.count) sections."
        } catch { Log.warn(.reader, "Ebook server connection test failed: \(Log.describe(error))"); result = "Couldn’t connect. Check the address, and the username and password if it needs them." }
    }
}
