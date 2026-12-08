import SwiftUI

// Series you set by hand are stored on this phone and win over the automatic ones.
extension Series {
    static func applyManual(_ result: (books: [Item], series: [Series])) -> (books: [Item], series: [Series]) {
        let manual = Prefs.d.dictionary(forKey: "series") as? [String: String] ?? [:]
        if manual.isEmpty { return result }
        var books = result.books
        var groups: [String: (author: String, entries: [Entry])] = [:]
        for s in result.series {
            let keep = s.books.filter { manual[$0.id] == nil }
            if !keep.isEmpty { groups[s.name, default: (s.author, [])].entries += keep }
        }
        for i in books.indices {
            guard let value = manual[books[i].id] else { continue }
            let parts = value.components(separatedBy: "\n")
            let name = parts[0], number = Int(parts.last ?? "") ?? 1
            books[i].place = name.isEmpty ? nil : "\(name) · Book \(number)"
            if !name.isEmpty { groups[name, default: (books[i].author, [])].entries.append(Entry(number: number, book: books[i])) }
        }
        let series = groups.map { Series(name: $0.key, author: $0.value.author, books: $0.value.entries.sorted { $0.number < $1.number }) }
        return (books, series.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

struct CollectionSheet: View {
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let ids: [String]
    let suggested: String
    @State private var existing: [Node] = []
    @State private var name = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("New collection") {
                    TextField("Name", text: $name)
                    Button("Create and add") { save { try await plex.createCollection(name, books: ids) } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Section("Add to existing") {
                    ForEach(existing) { c in
                        Button(c.title) { save { try await plex.add(ids, toCollection: c.ratingKey ?? "") } }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("\(ids.count) book\(ids.count == 1 ? "" : "s")")
            .onAppear { if name.isEmpty { name = suggested } }
            .toolbar { Button("Cancel") { dismiss() } }
            .task { existing = (try? await plex.browse("/library/sections/\(plex.library ?? "")/collections")) ?? [] }
        }
    }
    private func save(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work(); plex.revision += 1; dismiss() }
            catch { self.error = "Couldn’t save. \(error.localizedDescription)" }
        }
    }
}

struct SeriesSheet: View {
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let book: Item
    let names: [String]
    @State private var name = ""
    @State private var number = 1

    var body: some View {
        NavigationStack {
            Form {
                TextField("Series name", text: $name)
                Stepper("Book \(number)", value: $number, in: 1...200)
                Button("Save") { save(name.trimmingCharacters(in: .whitespaces)) }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Not part of a series", role: .destructive) { save("") }
                if !names.isEmpty {
                    Section("Existing series") { ForEach(names, id: \.self) { n in Button(n) { name = n } } }
                }
            }
            .navigationTitle("Set series")
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }
    private func save(_ series: String) {
        var manual = Prefs.d.dictionary(forKey: "series") ?? [:]
        manual[book.id] = "\(series)\n\(number)"
        Prefs.d.set(manual, forKey: "series")
        plex.revision += 1
        dismiss()
    }
}
