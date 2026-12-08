import SwiftUI

struct Candidate: Decodable, Identifiable {
    let guid, name: String
    var year, score: Int?
    var parentName: String?
    var id: String { guid }
}

// Match, Fix Match and Unmatch for the book a file belongs to. Nothing runs until tapped.
struct MatchSection: View {
    @Environment(Plex.self) private var plex
    let bookID: String
    let fileName: String
    @State private var book: Item?
    @State private var confirming = false
    @State private var message: String?

    private var matched: Bool {
        guard let g = book?.guid else { return false }
        return !g.hasPrefix("local://") && !g.contains("agents.none")
    }
    var body: some View {
        Section("Book match") {
            if let book {
                Text(matched ? "Matched: \(book.title)" : "Not matched")
                NavigationLink(matched ? "Fix Match" : "Match") { MatchSearch(book: book, fileName: fileName) { await load() } }
                if matched { Button("Unmatch", role: .destructive) { confirming = true } }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .task { await load() }
        .confirmationDialog("Unmatch this book on your Plex server?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Unmatch", role: .destructive) {
                Task {
                    do { try await plex.unmatch(bookID); await load() }
                    catch { message = "Plex refused. Only the server owner can change matches." }
                }
            }
        }
    }
    private func load() async {
        book = try? await plex.details(Item(ratingKey: bookID, title: ""))
    }
}

struct MatchSearch: View {
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let book: Item
    let fileName: String
    let done: () async -> Void
    @State private var title = ""
    @State private var author = ""
    @State private var results: [Candidate] = []
    @State private var picked: Candidate?
    @State private var status: String?

    var body: some View {
        List {
            Section("Search for") {
                HStack {
                    TextField("Title", text: $title, axis: .vertical).textFieldStyle(.roundedBorder)
                    Button { title = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel("Clear")
                }
            }
            Section("Author (optional)") {
                TextField("Author", text: $author).textFieldStyle(.roundedBorder)
            }
            Button("Search") { search() }.disabled(title.isEmpty)
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(results) { r in
                Button { picked = r } label: {
                    VStack(alignment: .leading) {
                        Text(r.name)
                        Text([r.parentName, r.year.map(String.init), r.score.map { "\($0)% match" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Find match")
        .onAppear {
            if title.isEmpty {
                title = (fileName as NSString).deletingPathExtension
                if title.isEmpty { title = book.title }
                author = book.parentTitle ?? ""
            }
        }
        .alert("Save this match to Plex?", isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }), presenting: picked) { r in
            Button("Save") { apply(r) }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.name) }
    }
    private func search() {
        status = "Searching…"; results = []
        Task {
            do {
                results = try await plex.matches(book.id, title: title, author: author)
                status = results.isEmpty ? "No matches. Try a shorter title." : nil
            } catch { status = "Search failed. Only the server owner can match books." }
        }
    }
    private func apply(_ r: Candidate) {
        status = "Saving…"
        Task {
            do {
                try await plex.match(book.id, r)
                try? await Task.sleep(for: .seconds(3))   // Plex updates the book in the background
                await done()
                dismiss()
            } catch { status = "Couldn’t save the match." }
        }
    }
}
