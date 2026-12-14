import SwiftUI

// A result from Audible's public catalog. The API is undocumented and may change.
struct AudibleBook: Decodable, Identifiable {
    struct Person: Decodable { let name: String }
    struct Run: Decodable { let title: String; var sequence: String? }
    let asin: String
    var title, publisher_summary, publisher_name, release_date: String?
    var authors, narrators: [Person]?
    var series: [Run]?
    var product_images: [String: String]?
    var id: String { asin }
    var byline: String {
        [authors?.map(\.name).joined(separator: ", "),
         narrators.map { "read by " + $0.map(\.name).joined(separator: ", ") },
         series?.first.map { "\($0.title) \($0.sequence ?? "")" },
         release_date.map { String($0.prefix(4)) }].compactMap { $0 }.joined(separator: " · ")
    }
    static func search(title: String, author: String) async throws -> [AudibleBook] {
        struct Reply: Decodable { var products: [AudibleBook]? }
        var c = URLComponents(string: "https://api.audible.com/1.0/catalog/products")!
        var q = ["keywords": title, "num_results": "20", "products_sort_by": "Relevance", "image_sizes": "500",
                 "response_groups": "contributors,product_desc,product_attrs,product_extended_attrs,media,series"]
        if !author.isEmpty { q["author"] = author }
        c.queryItems = q.map { URLQueryItem(name: $0.key, value: $0.value) }
        let (data, _) = try await URLSession.shared.data(from: c.url!)
        return try JSONDecoder().decode(Reply.self, from: data).products ?? []
    }
}

struct MatchSection: View {
    @Environment(LibraryStore.self) private var store
    let bookID: String
    let fileName: String
    @State private var book: Item?
    @State private var message: String?

    var body: some View {
        Section("Book details") {
            if let book {
                Text(book.title)
                NavigationLink("Find Match") { MatchSearch(book: book, fileName: fileName) { await load() } }
                if store.server.canLockDetails {
                    Button("Unlock saved details") {
                        Task {
                            do { try await store.server.unlock(bookID); message = "Unlocked. A Plex refresh can now replace them." }
                            catch { message = "Couldn’t unlock. \(error.localizedDescription)" }
                        }
                    }
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .task { await load() }
    }
    private func load() async {
        book = try? await store.server.details(bookID)
    }
}

struct MatchSearch: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let book: Item
    let fileName: String
    let done: () async -> Void
    @State private var title = ""
    @State private var author = ""
    @State private var source = "Audible"
    @State private var results: [AudibleBook] = []
    @State private var picked: AudibleBook?
    @State private var status: String?

    var body: some View {
        List {
            Section("Search for") {
                HStack {
                    TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                        .submitLabel(.search).onSubmit { if !title.isEmpty { search() } }
                    if !title.isEmpty {
                        Button { title = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).accessibilityLabel("Clear title")
                    }
                }
            }
            Section("Author (optional)") {
                HStack {
                    TextField("Author", text: $author).textFieldStyle(.roundedBorder)
                        .submitLabel(.search).onSubmit { if !title.isEmpty { search() } }
                    if !author.isEmpty {
                        Button { author = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).accessibilityLabel("Clear author")
                    }
                }
            }
            Picker("Source", selection: $source) { ForEach(["Audible", "Apple Books", "Open Library"], id: \.self) { Text($0) } }
            Button("Search") { search() }.disabled(title.isEmpty)
            if let status { Text(status).foregroundStyle(.secondary) }
            ForEach(results) { r in
                Button { picked = r } label: {
                    HStack(spacing: 12) {
                        AsyncImage(url: r.product_images?["500"].flatMap(URL.init(string:))) { $0.resizable().scaledToFit() }
                        placeholder: { Color.secondary.opacity(0.15) }
                            .frame(width: 56, height: 56)
                        VStack(alignment: .leading) {
                            Text(r.title ?? "Untitled")
                            Text(r.byline).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Find match")
        .onAppear {
            if title.isEmpty {
                title = fileName
                if title.isEmpty { title = book.title }
                author = book.parentTitle ?? ""
            }
        }
        .alert("Save these details to \(store.server.kind.name)?", isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }), presenting: picked) { r in
            Button("Save") { apply(r) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This replaces the current title, summary and cover of “\(book.title)” with those of “\($0.title ?? "")”.") }
    }
    private func search() {
        status = "Searching…"; results = []
        Task {
            do {
                results = try await AudibleBook.find(source, title: title, author: author)
                status = results.isEmpty ? "No matches. Try a shorter title." : nil
            } catch { status = "\(source) search failed." }
        }
    }
    private func apply(_ r: AudibleBook) {
        status = "Saving…"
        Task {
            do {
                let problem = try await store.server.save(r, to: book.id)
                try? await Task.sleep(for: .seconds(1.5))   // give Plex a moment to store the cover
                store.revision += 1
                await done()
                if let problem { status = problem } else { dismiss() }
            } catch { status = "Couldn’t save. \(error.localizedDescription)" }
        }
    }
}
