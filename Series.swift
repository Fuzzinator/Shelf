import SwiftUI

// Series that Talehold finds in the library, offered as Plex collections.
//
// Every book is looked at through several names: its Plex title, its file name (for single-file books)
// and the folders above it. Each number in a name ("01", "Book 2", "Vol. III", "#4", "Book One") is read
// as a possible book number, with the text before it as a possible series name ("Dragon Blood 01 The
// Raptor", "The Way of Kings (The Stormlight Archive, Book 1)", "Author - Discworld 12 - Witches Abroad").
// Books are then grouped two ways: by the series name they share, and by the folder they sit in. A group
// only counts when its numbers look like a run of books: mostly different, and close together unless they
// are labeled "Book" or "Vol.". When books fit more than one group, the biggest, clearest group wins.
struct Series: Identifiable {
    struct Entry: Identifiable {
        let number: Double
        let book: Item
        var id: String { book.id }
        var shown: String { Series.format(number) }
    }
    let name, author: String
    let books: [Entry]
    var id: String { author + "|" + name + "|" + (books.first?.id ?? "") }

    static func format(_ n: Double) -> String { n == n.rounded() ? String(Int(n)) : String(n) }

    // MARK: Reading numbers out of a name

    private static let numberWords = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                                      "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"]
    private static let romans = ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x",
                                 "xi", "xii", "xiii", "xiv", "xv", "xvi", "xvii", "xviii", "xix", "xx"]
    // Words that mark a book number, and words whose numbers are never book numbers.
    private static let bookLabels: Set<String> = ["book", "bk", "vol", "volume", "novel", "#"]
    private static let skipped: Set<String> = ["chapter", "ch", "disc", "disk", "cd", "track", "part", "pt", "season", "episode", "ep"]
    // Names too generic to be a series.
    private static let generic: Set<String> = ["the", "a", "an", "no", "mr", "ms", "dr", "book", "books", "vol", "volume",
                                               "part", "chapter", "series", "disc", "cd", "audiobook", "unabridged"]

    private static func regex(_ pattern: String) -> NSRegularExpression { try! NSRegularExpression(pattern: pattern, options: .caseInsensitive) }
    private static let token = regex(#"(?<![\p{L}\p{N}])(?:(book|bk|volume|vol|novel|chapter|ch|disc|disk|cd|track|part|pt|season|episode|ep|#)\.?\s*#?\s*)?(\d{1,3}(?:\.\d{1,2})?|"#
                                     + (numberWords + romans).joined(separator: "|") + #")(?![\p{L}\p{N}])"#)
    // Where a name splits into parts: "Title (Series", "Author - Series", "Title: Series".
    private static let segment = regex(#"\s*[(\[]\s*|\s+[-–—]\s+|:\s+|\s*\|\s*"#)
    private static let junk = regex(#"\s*[(\[]?\b(?:un)?abridged\b(?:\s+audiobook)?[)\]]?|\s*[(\[]audiobook[)\]]"#)
    private static let fileDots = regex(#"(?<!\d)\.|\.(?!\d)"#)
    private static let countOf = regex(#"^(?:of|/)\s*\d+\b"#)
    private static let leadingThe = regex(#"^the\s+"#)
    private static let discFolder = regex(#"^(?:cd|disc|disk|part|pt)\s*\d+$"#)
    private static let edge = CharacterSet(charactersIn: ",:;._–—-|()[]{}#'\"").union(.whitespacesAndNewlines)

    private static func whole(_ s: String) -> NSRange { NSRange(s.startIndex..., in: s) }
    private static func replacing(_ r: NSRegularExpression, in s: String, with t: String = "") -> String {
        r.stringByReplacingMatches(in: s, range: whole(s), withTemplate: t)
    }
    private static func alnum(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
    private static func wordSet(_ s: String) -> Set<String> { Set(s.lowercased().split { !$0.isLetter }.map(String.init)) }
    private static func isAuthor(_ s: String, _ author: String) -> Bool { let w = wordSet(s); return !w.isEmpty && w == wordSet(author) }
    // "The Stormlight Archive" and "Stormlight Archive" are the same series.
    private static func seriesKey(_ s: String) -> String { alnum(replacing(leadingThe, in: s)) }

    private static func clean(_ s: String) -> String {
        replacing(countOf, in: s.trimmingCharacters(in: edge)).trimmingCharacters(in: edge)
    }
    private static func trimEnd(_ s: String) -> String {
        var t = Substring(s)
        while let c = t.last, c.unicodeScalars.allSatisfy({ edge.contains($0) }) { t.removeLast() }
        return String(t)
    }
    // File names often use _ or . for spaces, and Plex titles often say "(Unabridged)".
    private static func tidy(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "_", with: " ")
        if !s.contains(" ") { s = replacing(fileDots, in: s, with: " ") }
        return replacing(junk, in: s).trimmingCharacters(in: .whitespaces)
    }
    // Takes the author's name off either end: "Terry Pratchett - Discworld" → "Discworld".
    private static func stripAuthor(_ text: String, _ author: String) -> String {
        var t = text
        let separators = " -–—:,"
        for a in [author, author.split(separator: " ").reversed().joined(separator: " ")] where !a.isEmpty {
            if let r = t.range(of: a, options: [.caseInsensitive, .diacriticInsensitive, .anchored]),
               t[r.upperBound...].first.map({ separators.contains($0) }) ?? true { t = String(t[r.upperBound...]) }
            if let r = t.range(of: a, options: [.caseInsensitive, .diacriticInsensitive, .anchored, .backwards]),
               t[..<r.lowerBound].last.map({ separators.contains($0) }) ?? true { t = String(t[..<r.lowerBound]) }
        }
        return clean(t)
    }

    // One number in a name, with the text on either side of it.
    private struct Found { let number: Double; let labeled: Bool; let before, after: String }
    private static func numbers(in raw: String) -> [Found] {
        let name = tidy(raw)
        let ns = name as NSString
        return token.matches(in: name, range: whole(name)).compactMap { m -> Found? in
            let label = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1)).lowercased()
            let word = ns.substring(with: m.range(at: 2)).lowercased()
            guard !skipped.contains(label) else { return nil }
            let labeled = bookLabels.contains(label)
            let value: Double
            if word.first?.isNumber == true, let n = Double(word) { value = n }
            // "One" or "II" only mean a number after "Book" or "Vol." (not in "Ready Player One" or "I, Robot").
            else if labeled, let i = numberWords.firstIndex(of: word) { value = Double(i + 1) }
            else if labeled, let i = romans.firstIndex(of: word) { value = Double(i + 1) }
            else { return nil }
            let end = m.range.location + m.range.length
            return Found(number: value, labeled: labeled, before: ns.substring(to: m.range.location), after: ns.substring(from: end))
        }
    }
    // The ways to read a number's surroundings as (series, title). The whole text before the number is one
    // reading; its last part is another, so "The Way of Kings (The Stormlight Archive, Book 1)" gives the series
    // "The Stormlight Archive" and the title "The Way of Kings".
    private static func readings(_ f: Found) -> [(series: String, title: String?)] {
        let before = trimEnd(f.before)
        let after = clean(f.after)
        var out: [(series: String, title: String?)] = [(clean(before), after.isEmpty ? nil : after)]
        let ns = before as NSString
        for m in segment.matches(in: before, range: whole(before)).reversed() {
            let last = clean(ns.substring(from: m.range.location + m.range.length))
            let first = clean(ns.substring(to: m.range.location))
            guard !last.isEmpty, !first.isEmpty else { continue }
            out.append((last, after.isEmpty ? first : after))
            break
        }
        return out
    }

    // MARK: Grouping

    private struct Candidate {
        var number: Double
        var labeled: Bool
        var weight: Double      // how much to trust where it came from: title 3, file or book folder 2, higher folders 1
        var fromTitle: Bool
        var series: String
        var title: String?
        var named: Bool         // grouped by series name rather than by folder
    }

    static func build(_ books: [Item], paths: [String: [(file: String, title: String)]]) -> (books: [Item], series: [Series]) {
        var groups: [String: [String: Candidate]] = [:]    // group → book id → its best reading for that group
        var folderOf: [String: String] = [:]                // folder group → its folder
        var crowdOf: [String: String] = [:]                 // folder group → its folder and author
        var crowd: [String: Set<String>] = [:]              // folder and author → every book with a name there
        var namedKeys: [String: [String: String]] = [:]     // book id → series groups it could join → series name

        for book in books {
            let author = book.author, who = alnum(author)
            let files = paths[book.id] ?? []
            let parts = files.first.map { f in f.file.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init) } ?? []
            var dirs = Array(parts.dropLast())
            // With several files, skip folders like "CD1" or "Disc 2".
            if files.count > 1 {
                while let d = dirs.last, discFolder.firstMatch(in: d, range: whole(d)) != nil { dirs.removeLast() }
            }
            let single = files.count == 1
            // Each name, and the folder it sits in (the one its brothers and sisters in a series would share).
            var sources: [(name: String, weight: Double, folder: String, title: Bool)] = []
            let home = files.isEmpty ? "" : (single ? dirs : Array(dirs.dropLast())).joined(separator: "/")
            sources.append((book.title, 3, home, true))
            // A lone file's name describes the book; with many files the names describe chapters.
            if single, let last = parts.last { sources.append(((last as NSString).deletingPathExtension, 2, dirs.joined(separator: "/"), false)) }
            for i in stride(from: dirs.count - 1, through: max(dirs.count - 3, 0), by: -1) {
                sources.append((dirs[i], i == dirs.count - 1 ? 2 : 1, dirs[..<i].joined(separator: "/"), false))
            }
            for s in sources where !s.folder.isEmpty { crowd[s.folder + "|" + who, default: []].insert(book.id) }

            for s in sources {
                for found in numbers(in: s.name) {
                    for (index, reading) in readings(found).enumerated() {
                        let series = stripAuthor(reading.series, author)
                        // A "title" that is really the series or the author's name isn't a title.
                        let title = reading.title.map { stripAuthor($0, author) }
                            .flatMap { $0.isEmpty || seriesKey($0) == seriesKey(series) || isAuthor($0, author) ? nil : $0 }
                        let key = seriesKey(series)
                        let usable = key.filter(\.isLetter).count >= 2 && !generic.contains(key) && !isAuthor(series, author)
                        var keys: [(key: String, named: Bool)] = []
                        if usable { keys.append(("N|" + who + "|" + key, true)) }
                        if index == 0, !s.folder.isEmpty {
                            let k = "F|" + s.folder + "|" + who + "|" + (usable ? key : "")
                            keys.append((k, false))
                            folderOf[k] = s.folder
                            crowdOf[k] = s.folder + "|" + who
                        }
                        // The shorter reading ("Discworld" rather than "Author - Discworld") wins ties.
                        let weight = s.weight + (index > 0 ? 0.5 : 0)
                        for (k, named) in keys {
                            let c = Candidate(number: found.number, labeled: found.labeled, weight: weight, fromTitle: s.title,
                                              series: series, title: title, named: named)
                            let old = groups[k]?[book.id]
                            let better = old.map { weight > $0.weight || (weight == $0.weight && found.labeled && !$0.labeled) } ?? true
                            if better {
                                var kept = c
                                // The best reading may not carry a title, but another name for the same book may.
                                if kept.title == nil { kept.title = old?.title }
                                groups[k, default: [:]][book.id] = kept
                            } else if old?.title == nil, let t = c.title {
                                groups[k]?[book.id]?.title = t
                            }
                            if named, namedKeys[book.id]?[k] == nil { namedKeys[book.id, default: [:]][k] = series }
                        }
                    }
                }
            }
        }

        // Keep groups whose numbers look like a run of books, best first.
        var ranked: [(score: Double, key: String, members: [String: Candidate])] = []
        for (key, members) in groups where members.count > 1 {
            let values = members.values.map(\.number)
            let distinct = Set(values).count
            guard distinct >= 2, Double(distinct) >= (Double(values.count) * 0.6).rounded(.up) else { continue }
            let labeled = members.values.filter(\.labeled).count * 2 >= members.count
            if !labeled {
                // Bare numbers have to sit close together: 1, 2, 3 or 4, 7, 9, not 22 and 451.
                guard let low = values.min(), let high = values.max(), high <= 200, high - low <= Double(3 * values.count + 3) else { continue }
                // Bare numbers with nothing in front of them ("01 - The Raptor") need most of their folder to be numbered too.
                if key.hasPrefix("F|"), key.hasSuffix("|"), let c = crowdOf[key], members.count * 2 < (crowd[c]?.count ?? 0) { continue }
            }
            let trust = members.values.map(\.weight).reduce(0, +) / Double(members.count)
            ranked.append((Double(members.count) * 10 + (key.hasPrefix("N|") ? 4 : 0) + (labeled ? 3 : 0) + trust, key, members))
        }
        ranked.sort { $0.score != $1.score ? $0.score > $1.score : $0.key < $1.key }

        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var taken = Set<String>()
        var runs: [Series] = []
        for group in ranked {
            let members = group.members.filter { !taken.contains($0.key) }
                .sorted { $0.value.number != $1.value.number ? $0.value.number < $1.value.number : $0.key < $1.key }
            guard members.count > 1, Set(members.map { $0.value.number }).count > 1 else { continue }
            taken.formUnion(members.map { $0.key })
            let author = byID[members[0].key]?.author ?? ""

            // The most common spelling, ties going to the earliest book.
            func mostCommon(_ names: [String]) -> String? {
                let counts = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
                return names.max { counts[$0]! < counts[$1]! || (counts[$0]! == counts[$1]! && names.firstIndex(of: $0)! > names.firstIndex(of: $1)!) }
            }
            var name = mostCommon(members.filter { $0.value.named }.map { $0.value.series }) ?? ""
            if name.isEmpty {
                // A folder group: use a series name most of its books carry, if any.
                let shared = Dictionary(members.flatMap { (namedKeys[$0.key] ?? [:]).keys }.map { ($0, 1) }, uniquingKeysWith: +)
                if let best = shared.filter({ $0.value * 2 > members.count }).max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) {
                    name = mostCommon(members.compactMap { namedKeys[$0.key]?[best.key] }) ?? ""
                }
            }
            if name.isEmpty {
                // Otherwise the folder's name, or the author's when the folder is just theirs.
                let folder = String(folderOf[group.key]?.split(separator: "/").last ?? "")
                let trimmed = stripAuthor(folder, author)
                name = trimmed.isEmpty || isAuthor(trimmed, author) ? author : trimmed
            }

            let entries = members.compactMap { m -> Entry? in
                let c = m.value
                guard var book = byID[m.key] else { return nil }
                let original = book.title
                if c.fromTitle, let t = c.title { book.title = t }
                // A clean Plex title ("The Raptor") is kept when the number came from a file or folder.
                else if numbers(in: original).isEmpty, alnum(original) != alnum(name) { book.title = original }
                else if let t = c.title { book.title = t }
                else { book.title = "\(name) Book \(format(c.number))" }
                book.place = "\(name) · Book \(format(c.number))"
                return Entry(number: c.number, book: book)
            }
            runs.append(Series(name: name, author: author, books: entries))
        }

        let fixed = Dictionary(runs.flatMap(\.books).map { ($0.id, $0.book) }, uniquingKeysWith: { a, _ in a })
        return (books.map { fixed[$0.id] ?? $0 }, runs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}
