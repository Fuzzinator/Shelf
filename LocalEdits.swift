import Foundation

// Changes a server wouldn't take (or can't hold), kept on the phone instead.
enum LocalEdits {
    static func apply(to books: [Item]) -> [Item] {
        let titles = saved("titles"), authors = saved("authors")
        return books.map {
            var b = $0
            b.title = titles[b.id] ?? b.title
            if let a = authors[b.id] { b.parentTitle = a }
            return b
        }
    }
    // The author shown for one book, when it isn't the one the server has. An empty name goes back to the server's.
    // Plex keeps a single author entry for all of a person's books, so this is kept on the phone.
    static func setAuthor(_ id: String, _ name: String) { set("authors", id, name.isEmpty ? nil : name) }
    static func keepTitle(_ id: String, _ title: String?) { set("titles", id, title) }

    private static func saved(_ key: String) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Scope.key(key)) as? [String: String] ?? [:]
    }
    private static func set(_ key: String, _ id: String, _ value: String?) {
        var all = saved(key)
        all[id] = value
        UserDefaults.standard.set(all, forKey: Scope.key(key))
    }
}
