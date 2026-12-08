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

    static func build(_ books: [Item], paths: [String: String]) -> (books: [Item], series: [Series]) {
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
            var parts = (paths[book.id] ?? "").split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            if let last = parts.popLast() { parts.append((last as NSString).deletingPathExtension) }
            var number = fromTitle.number
            var folder: String?
            if let i = parts.lastIndex(where: { split($0, loose: loose).number != nil }) {
                number = number ?? split(parts[i], loose: loose).number
                if i > 0, parts[i - 1].caseInsensitiveCompare(book.author) != .orderedSame { folder = parts[i - 1] }
            }
            if let number { found.append((book, number, folder)) }
        }
        // "Name 01", "Name 02" share a title; otherwise group by the series folder.
        let titles = Dictionary(grouping: found) { $0.book.author + "|" + $0.book.title }
        let groups = Dictionary(grouping: found) { f -> String in
            let shared = titles[f.book.author + "|" + f.book.title]!.count > 1
            let name = shared ? f.book.title : f.folder ?? ""
            return f.book.author + "|" + name
        }
        let series = groups.compactMap { key, list -> Series? in
            let name = String(key.dropFirst(list[0].book.author.count + 1))
            guard list.count > 1, !name.isEmpty else { return nil }
            return Series(name: name, author: list[0].book.author,
                          books: list.map { Entry(number: $0.number, book: $0.book) }.sorted { $0.number < $1.number })
        }
        return (cleaned, series.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

struct SeriesList: View {
    let series: [Series]
    var body: some View {
        List {
            if series.isEmpty { Text("No numbered series found.").foregroundStyle(.secondary) }
            ForEach(series) { s in
                NavigationLink {
                    List(s.books) { e in
                        NavigationLink { BookView(book: e.book) } label: {
                            HStack(spacing: 12) {
                                Cover(book: e.book).frame(width: 56)
                                VStack(alignment: .leading) {
                                    Text(e.book.title).font(.system(.body, design: .serif, weight: .semibold))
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
