import Foundation

// Carries what was saved per server into the merged library, once for each library.
// Settings are copied, so the old values stay. Download folders are moved.
@MainActor enum MergedMigration {
    static func run(_ sources: [Source]) {
        var done = Set(UserDefaults.standard.stringArray(forKey: "mergedDone") ?? [])
        for s in sources where !done.contains(s.id) {
            migrate(s, only: sources.filter { $0.server == s.server }.count > 1 ? Set(Catalog.load(source: s.id).map(\.id)) : nil)
            done.insert(s.id)
        }
        UserDefaults.standard.set(Array(done), forKey: "mergedDone")
    }

    // `only` limits it to one library's books when a server has several.
    private static func migrate(_ s: Source, only: Set<String>?) {
        let tag = MergedServer.tag(for: s.id), old = Scope.name(for: s.server)
        func from(_ k: String) -> String { old.isEmpty ? k : "\(k)@\(old)" }
        func to(_ k: String) -> String { "\(k)@all" }
        func wanted(_ id: String) -> Bool { only?.contains(id) ?? true }
        func new(_ id: String) -> String { MergedServer.join(tag, id) }
        func item(_ i: Item) -> Item {
            var i = i; i.ratingKey = new(i.ratingKey); i.parentRatingKey = i.parentRatingKey.map(new); return i
        }
        let stores = [Prefs.d]   // the same as UserDefaults.standard; going twice would duplicate lists

        for d in stores {
            // Dictionaries keyed by book (or author) id.
            for k in ["hidden", "bookLengths", "readAlongLead", "ebooks", "authors", "titles"] {
                guard let was = d.dictionary(forKey: from(k)) else { continue }
                var now = d.dictionary(forKey: to(k)) ?? [:]
                for (id, v) in was where wanted(id) || k == "authors" { now[new(id)] = v }
                d.set(now, forKey: to(k))
            }
            for k in ["finished", "readingList", "skippedMatches"] {
                guard let was = d.stringArray(forKey: from(k)) else { continue }
                d.set((d.stringArray(forKey: to(k)) ?? []) + was.filter(wanted).map(new), forKey: to(k))
            }
            // Encoded dictionaries keyed by book id: rekey without needing their types.
            for k in ["bookmarks", "bookPrefs", "readAlongAnchors", "marks"] {
                guard let data = d.data(forKey: from(k)),
                      let was = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                var now = d.data(forKey: to(k)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                for (id, v) in was where wanted(id) {
                    var value = v
                    if k == "marks", var mark = v as? [String: Any], var book = mark["book"] as? [String: Any] {
                        book["ratingKey"] = new(id); mark["book"] = book; value = mark
                    }
                    now[new(id)] = value
                }
                d.set(try? JSONSerialization.data(withJSONObject: now), forKey: to(k))
            }
            for (key, value) in d.dictionaryRepresentation() where key.hasPrefix("log-") {
                let parts = key.split(separator: "@", maxSplits: 1).map(String.init)
                let id = String(parts[0].dropFirst(4))
                if (parts.count == 2 ? parts[1] : "") == old, wanted(id) { d.set(value, forKey: to("log-" + new(id))) }
            }
        }

        // Downloads.
        let fm = FileManager.default
        let was = old.isEmpty ? Downloads.store : Downloads.store.appending(path: "servers/\(old)")
        let now = Downloads.store.appending(path: "servers/all")
        let index = was.appending(path: "index.json")
        guard let data = try? Data(contentsOf: index),
              var saved = try? JSONDecoder().decode([String: SavedBook].self, from: data) else { return }
        var merged = (try? Data(contentsOf: now.appending(path: "index.json")))
            .flatMap { try? JSONDecoder().decode([String: SavedBook].self, from: $0) } ?? [:]
        try? fm.createDirectory(at: now, withIntermediateDirectories: true)
        for (id, book) in saved where wanted(id) {
            let folder = now.appending(path: new(id))
            guard (try? fm.moveItem(at: was.appending(path: id), to: folder)) != nil else { continue }
            for t in book.tracks {
                for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(t.id + ".") {
                    try? fm.moveItem(at: folder.appending(path: name), to: folder.appending(path: new(name)))
                }
            }
            merged[new(id)] = SavedBook(book: item(book.book), tracks: book.tracks.map(item), quality: book.quality)
            saved[id] = nil
        }
        try? JSONEncoder().encode(merged).write(to: now.appending(path: "index.json"), options: .atomic)
        try? JSONEncoder().encode(saved).write(to: index, options: .atomic)
    }
}
