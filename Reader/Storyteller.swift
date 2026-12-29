import SwiftUI

// Talks to a Storyteller server. Storyteller builds "readaloud" EPUBs, which carry the sentence timings
// Talehold uses to follow the narration exactly. Its sign-in and library are read here, and where its answers
// aren't what's expected, the search falls back to its OPDS catalog, which every Storyteller has.
@MainActor final class StorytellerClient {
    struct Entry { let id, title, author: String; let readaloud, ebook: Bool? }   // nil: the server doesn't say

    let server: OPDSServer
    let base: URL
    private static var tokens: [UUID: (token: String, expires: Date)] = [:]

    // The address you'd type into a browser. An OPDS address pasted in by mistake is trimmed back to it.
    static func baseURL(_ address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "%20")
        while text.hasSuffix("/") { text.removeLast() }
        if let r = text.range(of: "/opds") { text = String(text[..<r.lowerBound]) }
        guard let url = URL(string: text), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }
    init?(_ server: OPDSServer) {
        guard let base = Self.baseURL(server.address) else { return nil }
        self.server = server; self.base = base
    }
    var catalogAddress: String { base.absoluteString + "/opds/v1" }

    func token() async throws -> String {
        if let t = Self.tokens[server.id], t.expires > Date().addingTimeInterval(60) { return t.token }
        var r = URLRequest(url: base.appending(path: "api/v2/token"))
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        func form(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s }
        r.httpBody = Data("usernameOrEmail=\(form(server.username))&password=\(form(server.password))".utf8)
        let (data, response) = try await URLSession.shared.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["access_token"] as? String else { throw URLError(.userAuthenticationRequired) }
        let lifetime = (json["expires_in"] as? Double) ?? 3600
        Self.tokens[server.id] = (token, Date().addingTimeInterval(lifetime))
        return token
    }
    func request(_ url: URL) async throws -> URLRequest {
        var r = URLRequest(url: url)
        r.timeoutInterval = 30
        r.setValue("Bearer " + (try await token()), forHTTPHeaderField: "Authorization")
        return r
    }

    // The library. The shape of Storyteller's answer is read loosely, since it isn't documented in one place.
    func books() async throws -> [Entry] {
        let (data, response) = try await URLSession.shared.data(for: try await request(base.appending(path: "api/v2/books")))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let json = try JSONSerialization.jsonObject(with: data)
        let list = (json as? [[String: Any]]) ?? ["books", "data", "items", "results"].lazy.compactMap { (json as? [String: Any])?[$0] as? [[String: Any]] }.first ?? []
        func has(_ value: Any?) -> Bool? { value.map { !($0 is NSNull) } }
        return list.compactMap { o in
            guard let id = (o["uuid"] ?? o["id"]).map({ "\($0)" }), let title = o["title"] as? String else { return nil }
            let authors = ((o["authors"] as? [[String: Any]])?.compactMap { $0["name"] as? String }) ?? (o["authors"] as? [String]) ?? []
            return Entry(id: id, title: title, author: authors.joined(separator: ", "), readaloud: has(o["readaloud"]), ebook: has(o["ebook"]))
        }
    }

    // Books on the server that look like this one.
    func candidates(for book: Item) async throws -> [EbookCandidate] {
        let surnames = book.author.lowercased().split(separator: " ").map(String.init).filter { $0.count > 2 }
        var out: [EbookCandidate] = []
        for entry in try await books() where entry.readaloud != false || entry.ebook != false {
            var score = EbookFinder.similarity(book.title, entry.title)
            if surnames.contains(where: { entry.author.lowercased().contains($0) }) { score = min(1, score + 0.1) }
            guard score >= 0.3 else { continue }
            // The read-along edition if there is one, the plain ebook as the fallback.
            func file(_ format: String) -> URL { base.appending(path: "api/v2/books/\(entry.id)/files").appending(queryItems: [URLQueryItem(name: "format", value: format)]) }
            let narrated = entry.readaloud != false
            out.append(EbookCandidate(server: server, title: entry.title, author: entry.author, format: "epub",
                                      url: file(narrated ? "readaloud" : "ebook"), score: score,
                                      fallback: narrated && entry.ebook != false ? file("ebook") : nil, narrated: narrated && entry.readaloud == true))
        }
        return out
    }
}
