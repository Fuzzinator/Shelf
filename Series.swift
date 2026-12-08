import SwiftUI

struct Series: Identifiable {
    struct Entry: Identifiable { let number: Int; let book: Item; var id: String { book.id } }
    let name, author: String
    let books: [Entry]
    var id: String { author + "|" + name }

    // Finds a two-digit number at the start or end of a name. 10 and up only count
    // when `loose` is set, so titles like "Catch-22" are left alone.
    static func split(_ text: String, loose: Bool = false) -> (title: String, number: Int?) {
        let patterns = [#/^[\[(#]?(\d{2})[\])]?[\s._:–-]+/#,
                        #/(?i)[\s,._:–-]+(?:(?:book|vol\.?|volume)\s*)?[\[(#]?(\d{2})[\])]?$/#]
        for p in patterns {
            guard let m = text.firstMatch(of: p), loose || m.1.hasPrefix("0") else { continue }
            var rest = text
            rest.removeSubrange(m.range)
            if !rest.isEmpty { return (rest, Int(m.1)) }
        }
        return (text, nil)
    }

    // What is left of a name once the series name and book number are taken off.
    static func trim(_ text: String, series: String) -> String? {
        let number = #"(?:(?:book|bk|vol\.?|volume)\s*)?#?\d{1,2}(?![\d\p{L}])"#
        let gap = #"[\s\[\](){}._,:#–-]*"#
        var t = text
        if !series.isEmpty {
            let name = NSRegularExpression.escapedPattern(for: series) + "(?=\\s*$|" + gap + number + ")"
            t = t.replacingOccurrences(of: name, with: "", options: [.regularExpression, .caseInsensitive])
        }
        for p in ["^" + gap + "(?:" + number + ")?" + gap, gap + "(?:" + number + ")?" + gap + "$"] {
            t = t.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return ["", "book", "bk", "vol", "volume"].contains(t.lowercased()) ? nil : t
    }

    static func letters(_ s: String) -> String { s.lowercased().filter(\.isLetter) }

    static func build(_ books: [Item], paths: [String: [(file: String, title: String)]]) -> (books: [Item], series: [Series]) {
        // Authors with at least one 01–09 book may also have a book 10 or higher.
        let numbered = Set(books.filter { split($0.title).number != nil }.map(\.author))
        var cleaned: [Item] = []
        var found: [(book: Item, number: Int, folder: String?)] = []
        for var book in books {
            let loose = numbered.contains(book.author)
            let fromTitle = split(book.title, loose: loose)
            book.title = fromTitle.title
            cleaned.append(book)

            // The series folder sits above whichever file or folder name carries the number.
            var parts = (paths[book.id]?.first?.file ?? "").split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            // With several files, their numbers are chapter numbers, not book numbers.
            if let last = parts.popLast(), paths[book.id]?.count == 1 { parts.append((last as NSString).deletingPathExtension) }
            var number = fromTitle.number
            var folder: String?
            if let i = parts.lastIndex(where: { split($0, loose: loose).number != nil }) {
                number = number ?? split(parts[i], loose: loose).number
                if i > 0, letters(parts[i - 1]) != letters(book.author) { folder = parts[..<i].joined(separator: "/") }
            }
            if let number { found.append((book, number, folder)) }
        }
        // Group by series folder. "Name 01", "Name 02" style titles group by name instead,
        // unless they are only a few of the books in their folder.
        func titleKey(_ b: Item) -> String { letters(b.author) + "|" + b.title }
        let titles = Dictionary(grouping: found) { titleKey($0.book) }
        let folders = Dictionary(grouping: found) { $0.folder ?? "" }
        let groups = Dictionary(grouping: found) { f -> String in
            let shared = titles[titleKey(f.book)]!.count > 1
            guard let folder = f.folder else { return shared ? "T" + f.book.title + "\n" + letters(f.book.author) : "" }
            let alike = folders[folder]!.filter { titles[titleKey($0.book)]!.count > 1 }.count
            return shared && alike * 2 > folders[folder]!.count ? "T" + f.book.title + "\n" + letters(f.book.author) : "F" + folder
        }
        let series = groups.compactMap { key, list -> Series? in
            let first = String(key.dropFirst().prefix { $0 != "\n" })
            let name = key.hasPrefix("F") ? String(first.split(separator: "/").last ?? "") : first
            guard list.count > 1, !name.isEmpty else { return nil }
            let named = list.map { f -> (book: Item, number: Int, folder: String?) in
                var f = f
                let original = books.first { $0.id == f.book.id }?.title ?? f.book.title
                let files = paths[f.book.id] ?? []
                var options = [original]
                if let path = files.first?.file {
                    let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
                    // A lone file's own name and tag describe the book; with many files they describe chapters.
                    if files.count == 1, let last = parts.last { options += [(last as NSString).deletingPathExtension, files[0].title] }
                    if parts.count > 1, parts[parts.count - 2] != name { options.append(parts[parts.count - 2]) }
                }
                f.book.title = options.compactMap { trim($0, series: name) }
                    .first { $0.caseInsensitiveCompare(f.book.author) != .orderedSame } ?? name
                f.book.place = "\(name) · Book \(f.number)"
                return f
            }
            return Series(name: name, author: list[0].book.author,
                          books: named.map { Entry(number: $0.number, book: $0.book) }.sorted { $0.number < $1.number })
        }
        let fixed = Dictionary(series.flatMap(\.books).map { ($0.id, $0.book) }, uniquingKeysWith: { a, _ in a })
        return (cleaned.map { fixed[$0.id] ?? $0 }, series.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

struct SeriesList: View {
    @Environment(Plex.self) private var plex
    let series: [Series]
    var body: some View {
        List {
            if series.isEmpty { Text("No numbered series found.").foregroundStyle(.secondary) }
            ForEach(series) { s in
                NavigationLink {
                    List(s.books) { e in
                        NavigationLink { BookView(book: plex.known[e.id] ?? e.book) } label: {
                            HStack(spacing: 12) {
                                Cover(book: plex.known[e.id] ?? e.book).frame(width: 56)
                                VStack(alignment: .leading) {
                                    Text((plex.known[e.id] ?? e.book).title).font(.system(.body, design: .serif, weight: .semibold))
                                    Text("Book \(e.number)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }.listStyle(.plain).navigationTitle(s.name)
                } label: {
                    VStack(alignment: .leading) {
                        Text(s.name).font(.system(.body, design: .serif, weight: .semibold))
                        Text("\(s.author) · \(s.books.count) books").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }.listStyle(.plain).navigationTitle("Series")
    }
}
