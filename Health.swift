import SwiftUI

// Settings › Advanced › Server tools › Library health. Reads through the books Talehold has already loaded and lists
// the ones with something worth fixing. Nothing here changes the server: tapping a book opens its details, and
// pressing and holding it gives the usual book menu.

enum HealthCheck: String, CaseIterable, Identifiable {
    case duplicates, missingParts, noFiles, noAuthor, noCover, noSummary, noNarrator
    var id: String { rawValue }
    var title: String {
        switch self {
        case .duplicates: return "Possible duplicates"
        case .missingParts: return "Missing parts"
        case .noFiles: return "No audio files"
        case .noAuthor: return "No author"
        case .noCover: return "No cover"
        case .noSummary: return "No description"
        case .noNarrator: return "No narrator"
        }
    }
    var symbol: String {
        switch self {
        case .duplicates: return "square.on.square"
        case .missingParts: return "puzzlepiece.extension.fill"
        case .noFiles: return "waveform.slash"
        case .noAuthor: return "person.fill.questionmark"
        case .noCover: return "photo"
        case .noSummary: return "text.alignleft"
        case .noNarrator: return "mic.slash.fill"
        }
    }
    var color: Color {
        switch self {
        case .duplicates: return .orange
        case .missingParts: return .red
        case .noFiles: return .red
        case .noAuthor: return .indigo
        case .noCover: return .teal
        case .noSummary: return .blue
        case .noNarrator: return .purple
        }
    }
    var explanation: String {
        switch self {
        case .duplicates: return "Books with the same title and author. Different editions can be fine, so look before deleting one."
        case .missingParts: return "Books whose files are numbered with a gap, like Part 1, 2, 4. This only works where the server lists each file."
        case .noFiles: return "Books the server lists but has no audio for."
        case .noAuthor: return "Books with no author, or an unknown one."
        case .noCover: return "Books with no cover image."
        case .noSummary: return "Books with no description."
        case .noNarrator: return "Books with no narrator. Left out when the server doesn’t report narrators at all."
        }
    }
}

struct HealthFinding: Identifiable {
    let check: HealthCheck
    let book: Item
    var detail: String?
    var id: String { check.rawValue + "|" + book.id }
}

typealias BookFiles = [String: [(file: String, title: String)]]

enum LibraryHealth {
    // The books that fail each check. `paths` holds every book's files, when they're known.
    static func run(_ books: [Item], paths: BookFiles?) -> [HealthFinding] {
        var found: [HealthFinding] = []
        // A server that never reports narrators would flag every book, which says nothing.
        let reportsNarrators = books.contains { !($0.Style ?? []).isEmpty }
        for b in books {
            if b.leafCount == 0 { found.append(HealthFinding(check: .noFiles, book: b)) }
            let author = (b.parentTitle ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            if author.isEmpty || author.hasPrefix("unknown") || author.hasPrefix("[unknown") {
                found.append(HealthFinding(check: .noAuthor, book: b))
            }
            if b.thumb == nil { found.append(HealthFinding(check: .noCover, book: b)) }
            if (b.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                found.append(HealthFinding(check: .noSummary, book: b))
            }
            if reportsNarrators, (b.Style ?? []).isEmpty { found.append(HealthFinding(check: .noNarrator, book: b)) }
        }
        let groups = Dictionary(grouping: books) { key($0.title) + "|" + key($0.author) }
        for (name, group) in groups where group.count > 1 && !name.hasPrefix("|") {
            for b in group {
                var detail = "\(group.count) copies"
                if let place = place(paths?[b.id]) { detail += " · " + place }
                found.append(HealthFinding(check: .duplicates, book: b, detail: detail))
            }
        }
        if let paths {
            for b in books {
                if let files = paths[b.id], let gap = gap(in: files) { found.append(HealthFinding(check: .missingParts, book: b, detail: gap)) }
            }
        }
        return found
    }

    // Whether the server gave a list of files for any book, which is what the missing-parts check needs.
    static func listsFiles(_ paths: BookFiles) -> Bool { paths.values.contains { $0.count > 1 } }

    // Case, accents and punctuation don't make a different book.
    private static func key(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    // Where a book lives, as the last two folders, so two copies can be told apart.
    private static func place(_ files: [(file: String, title: String)]?) -> String? {
        guard let first = files?.first else { return nil }
        var parts = first.file.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
        // The last part is a file name, not a folder, if it matches the title or ends in a short extension like ".mp3".
        if let last = parts.last {
            let ext = (last as NSString).pathExtension
            if last == first.title || ((1...5).contains(ext.count) && !ext.contains(" ")) { parts.removeLast() }
        }
        return parts.isEmpty ? nil : parts.suffix(2).joined(separator: "/")
    }

    // Files named like "Part 01", "Part 02", "Part 04" are missing a number. The last number in each name is
    // used, and anything that doesn't look like a plain sequence is left alone.
    private static func gap(in files: [(file: String, title: String)]) -> String? {
        guard files.count >= 3 else { return nil }
        let numbers = files.compactMap { lastNumber(in: (($0.file as NSString).lastPathComponent as NSString).deletingPathExtension) }
        guard numbers.count == files.count, Set(numbers).count == numbers.count,
              let low = numbers.min(), let high = numbers.max(), high - low < files.count * 2 else { return nil }
        let missing = (low...high).filter { !numbers.contains($0) }
        guard !missing.isEmpty else { return nil }
        let list = missing.prefix(6).map(String.init).joined(separator: ", ") + (missing.count > 6 ? " and more" : "")
        return "Files run from \(low) to \(high), but \(list) \(missing.count == 1 ? "is" : "are") missing"
    }
    private static func lastNumber(in name: String) -> Int? {
        var current = "", last: String?
        for ch in name {
            if ch.isASCII, ch.isNumber { current.append(ch) }
            else if !current.isEmpty { last = current; current = "" }
        }
        if !current.isEmpty { last = current }
        return last.flatMap { Int($0.prefix(6)) }
    }
}

// What the report shows. Books you've chosen to ignore stay ignored on this server until you bring them back.
@MainActor @Observable final class HealthModel {
    var all: [HealthFinding] = []
    var paths: BookFiles?   // nil while they're still loading
    var total = 0
    private(set) var ignored: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Scope.key("healthIgnored")) ?? [])

    func refresh(_ books: [Item]) {
        total = books.count
        all = LibraryHealth.run(books, paths: paths)
    }
    func findings(_ check: HealthCheck) -> [HealthFinding] {
        all.filter { $0.check == check && !ignored.contains($0.id) }.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
    }
    func ignoredFindings(_ check: HealthCheck) -> [HealthFinding] {
        all.filter { $0.check == check && ignored.contains($0.id) }.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
    }
    var booksWithProblems: Int { Set(all.filter { !ignored.contains($0.id) }.map(\.book.id)).count }
    func ignore(_ f: HealthFinding) { ignored.insert(f.id); save() }
    func restore(_ f: HealthFinding) { ignored.remove(f.id); save() }
    private func save() { UserDefaults.standard.set(Array(ignored), forKey: Scope.key("healthIgnored")) }
}

struct LibraryHealthView: View {
    @Environment(LibraryStore.self) private var store
    @State private var model = HealthModel()

    var body: some View {
        List {
            Section {
                if store.known.isEmpty {
                    HStack(spacing: 12) { ProgressView(); Text("Loading your library…").foregroundStyle(.secondary) }
                } else if model.booksWithProblems == 0 {
                    Label("Nothing to fix", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text("\(model.booksWithProblems) of \(model.total) books have something to look at.")
                }
            }
            if !store.known.isEmpty {
                Section {
                    ForEach(HealthCheck.allCases) { check in row(check) }
                } header: { Text("Checks") } footer: {
                    Text("Tap a check to see its books. Tap a book for its details, or press and hold it for more, including delete.")
                }
                Section {
                    NavigationLink { FixAllView() } label: { SettingLabel("Fix matches", symbol: "wand.and.stars", color: .mint) }
                } footer: { Text("Finds a cover and description for books that don’t have one.") }
            }
        }
        .navigationTitle("Library health").navigationBarTitleDisplayMode(.inline)
        .task {
            let saved = store.cachedPaths()
            if !saved.isEmpty { model.paths = saved }
            if !Mode.lowData, let fresh = try? await store.freshPaths() { model.paths = fresh }
            else if model.paths == nil { model.paths = [:] }
        }
        .task(id: "\(store.known.count)-\(store.revision)-\(model.paths?.count ?? -1)") {
            model.refresh(Array(store.known.values))
        }
    }

    @ViewBuilder private func row(_ check: HealthCheck) -> some View {
        let found = model.findings(check)
        if check == .missingParts, model.paths == nil {
            SettingLabel(check.title, symbol: check.symbol, color: check.color, detail: "Checking…")
        } else if check == .missingParts, let paths = model.paths, !LibraryHealth.listsFiles(paths) {
            SettingLabel(check.title, symbol: check.symbol, color: check.color, detail: "Not available here")
        } else if check == .noNarrator, !store.known.values.contains(where: { !($0.Style ?? []).isEmpty }) {
            SettingLabel(check.title, symbol: check.symbol, color: check.color, detail: "Not reported")
        } else if found.isEmpty && model.ignoredFindings(check).isEmpty {
            HStack {
                SettingLabel(check.title, symbol: check.symbol, color: check.color)
                Spacer()
                Image(systemName: "checkmark").foregroundStyle(.green).accessibilityLabel("None found")
            }
        } else {
            NavigationLink { HealthCheckView(check: check, model: model) } label: {
                SettingLabel(check.title, symbol: check.symbol, color: check.color, detail: found.isEmpty ? "All ignored" : "\(found.count)")
            }
        }
    }
}

struct HealthCheckView: View {
    let check: HealthCheck
    let model: HealthModel
    @State private var opened: Item?

    var body: some View {
        let rows = model.findings(check)
        let hidden = model.ignoredFindings(check)
        List {
            Section {
                if rows.isEmpty { Text("Nothing left here.").foregroundStyle(.secondary) }
                ForEach(rows) { f in
                    line(f)
                        .swipeActions { Button("Ignore") { model.ignore(f) }.tint(.gray) }
                }
            } footer: { Text(check.explanation) }
            if !hidden.isEmpty {
                Section {
                    DisclosureGroup("Ignored (\(hidden.count))") {
                        ForEach(hidden) { f in
                            line(f)
                                .swipeActions { Button("Stop ignoring") { model.restore(f) }.tint(.blue) }
                        }
                    }
                }
            }
        }
        .navigationTitle(check.title).navigationBarTitleDisplayMode(.inline)
        .sheet(item: $opened) { BookInfoView(book: $0) }
    }

    private func line(_ f: HealthFinding) -> some View {
        Button { opened = f.book } label: {
            HStack(spacing: 12) {
                Cover(book: f.book).frame(width: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.book.title).font(.body).lineLimit(2)
                    Text(f.book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let detail = f.detail { Text(detail).font(.caption2).foregroundStyle(.tint).lineLimit(2) }
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(BookActions(book: f.book))
    }
}
