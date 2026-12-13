import SwiftUI

struct Doomed: Identifiable { let id = UUID(); let name: String; let load: () async throws -> [Item] }

// Lists exactly which files will go before anything is deleted.
struct DeleteSheet: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    let doomed: Doomed
    @State private var files: [Item] = []
    @State private var status: String? = "Finding files…"
    @State private var confirming = false
    @State private var busy = false

    var body: some View {
        NavigationStack {
            List {
                if let status { Text(status) }
                ForEach(files) { f in Text(f.Media?.first?.Part.first?.file ?? f.title).font(.footnote) }
            }
            .navigationTitle("Delete from server")
            .toolbar { Button("Cancel") { dismiss() }.disabled(busy) }
            .safeAreaInset(edge: .bottom) {
                Button("Delete \(files.count) file\(files.count == 1 ? "" : "s")", role: .destructive) { confirming = true }
                    .buttonStyle(.borderedProminent).tint(.red).disabled(files.isEmpty || busy).padding()
            }
            .alert("Are you sure you want to delete \(doomed.name)?", isPresented: $confirming) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This cannot be undone.") }
        }
        .interactiveDismissDisabled(busy)
        .task {
            do { files = try await doomed.load(); status = files.isEmpty ? "No files found." : nil }
            catch { status = "Couldn’t list the files, so nothing was deleted." }
        }
    }
    private func delete() {
        busy = true; status = "Deleting…"
        player.stop()
        Task {
            var gone = 0
            do {
                for f in files { try await plex.delete(f.id); gone += 1 }
                plex.revision += 1; dismiss()
            } catch {
                status = "Deleted \(gone) of \(files.count). \(error.localizedDescription) Check that Allow media deletion is on in your server’s Library settings."
                files.removeFirst(gone); busy = false; plex.revision += 1
            }
        }
    }
}

// Walks through books one at a time; nothing is saved without a tap.
struct FixAllView: View {
    @Environment(Plex.self) private var plex
    @State private var tab = "review"
    @State private var everything = false
    @State private var queue: [Item] = []
    @State private var suggestion: AudibleBook?
    @State private var status: String?
    @State private var manual: Item?
    @State private var details: Item?
    @State private var before = 0
    // Books skipped, so they aren't suggested again. Kept per server.
    @State private var skipped: [String] = Prefs.d.stringArray(forKey: Scope.key("skippedMatches")) ?? []
    @State private var selected: Set<String> = []
    // Skipped books being worked through one at a time, and which one is open.
    private enum Step: Identifiable {
        case find(Item), edit(Item)
        var book: Item { switch self { case .find(let b), .edit(let b): return b } }
        var id: String { switch self { case .find(let b): return "find-" + b.id; case .edit(let b): return "edit-" + b.id } }
    }
    @State private var step: Step?
    @State private var line: [Step] = []
    @State private var openedRevision = 0

    private var skippedBooks: [Item] { skipped.compactMap { plex.known[$0] }.sorted { $0.title < $1.title } }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("To review").tag("review")
                Text("Skipped (\(skippedBooks.count))").tag("skipped")
            }
            .pickerStyle(.segmented).padding([.horizontal, .top]).padding(.bottom, 8)
            if tab == "review" { review } else { skippedList }
        }
        .navigationTitle("Fix matches")
        .sheet(item: $manual, onDismiss: { if plex.revision != before && !queue.isEmpty { queue.removeFirst() } }) { MatchSheet(book: $0) }
        .sheet(item: $details) { BookInfoView(book: $0) }
        .sheet(item: $step, onDismiss: stepClosed) { s in
            switch s {
            case .find(let b): MatchSheet(book: b)
            case .edit(let b): NavigationStack { EditBook(book: b) }
            }
        }
        .task(id: "\(everything)-\(plex.known.count)-\(skipped.count)") {   // again once the library has loaded
            queue = plex.known.values.filter { !skipped.contains($0.id) && (everything || ($0.summary ?? "").isEmpty || $0.thumb == nil) }
                .sorted { $0.title < $1.title }
        }
        .task(id: queue.first?.id) {
            suggestion = nil
            guard let book = queue.first else { return }
            status = "Searching…"
            // Wait for the file names: without them the search goes by the title alone, which can be wrong.
            var found: [Item]?
            for _ in 0..<3 where found == nil { found = try? await plex.tracks(book) }
            let name = searchName(found ?? [])
            var results: [AudibleBook] = []
            for source in ["Audible", "Apple Books", "Open Library"] where results.isEmpty {
                results = (try? await AudibleBook.find(source, title: name.isEmpty ? book.title : name, author: "")) ?? []
            }
            if Task.isCancelled { return }
            suggestion = results.first
            status = suggestion == nil ? "No suggestion. Search yourself or skip." : nil
        }
    }

    private var review: some View {
        List {
            Toggle("Include books that already have details", isOn: $everything)
            if let book = queue.first {
                Section("\(queue.count) to review · current") {
                    HStack { Cover(book: book).frame(width: 64); VStack(alignment: .leading) { Text(book.title); Text(book.author).font(.caption) }; Spacer(); Button { details = book } label: { Image(systemName: "info.circle") }.buttonStyle(.borderless) }
                }
                Section("Suggested match") {
                    if let s = suggestion {
                        HStack {
                            AsyncImage(url: s.product_images?["500"].flatMap(URL.init(string:))) { $0.resizable().scaledToFit() } placeholder: { Color.clear }
                                .frame(width: 64, height: 64)
                            VStack(alignment: .leading) { Text(s.title ?? "Untitled"); Text(s.byline).font(.caption) }
                        }
                        Button("Save this match") { save(s, book) }
                    }
                    if let status { Text(status).foregroundStyle(.secondary) }
                    Button("Search myself") { before = plex.revision; manual = book }
                    // Skipped books stay out of the review until you bring them back from the Skipped tab.
                    Button("Skip") { skip(book) }
                }
                .disabled(status == "Saving…")
            } else {
                Text(skipped.isEmpty ? "Nothing left to review." : "Nothing left to review. \(skippedBooks.count) skipped.")
            }
        }
    }

    // MARK: Skipped

    private var skippedList: some View {
        List(selection: $selected) {
            if skippedBooks.isEmpty {
                Text("Books you skip show up here, and won’t be suggested again.").foregroundStyle(.secondary)
            }
            ForEach(skippedBooks) { book in
                HStack(spacing: 12) {
                    Cover(book: book).frame(width: 48)
                    VStack(alignment: .leading) { Text(book.title); Text(book.author).font(.caption).foregroundStyle(.secondary) }
                }
                .tag(book.id)
            }
        }
        .environment(\.editMode, .constant(.active))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !skippedBooks.isEmpty {
                    Button(selected.count == skippedBooks.count ? "Select none" : "Select all") {
                        selected = selected.count == skippedBooks.count ? [] : Set(skippedBooks.map(\.id))
                    }
                }
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Remove") { unskip(Array(selected)) }.disabled(selected.isEmpty)
                Spacer()
                Button("Find match") { work(selectedBooks.map { .find($0) }) }.disabled(selected.isEmpty)
                Spacer()
                Button("Edit manually") { work(selectedBooks.map { .edit($0) }) }.disabled(selected.isEmpty)
            }
        }
    }
    private var selectedBooks: [Item] { skippedBooks.filter { selected.contains($0.id) } }

    private func skip(_ book: Item) {
        if !skipped.contains(book.id) { skipped.append(book.id) }
        saveSkipped()
        queue.removeAll { $0.id == book.id }
    }
    // Puts books back in the review.
    private func unskip(_ ids: [String]) {
        skipped.removeAll { ids.contains($0) }
        selected.subtract(ids)
        saveSkipped()
    }
    private func saveSkipped() { Prefs.d.set(skipped, forKey: Scope.key("skippedMatches")) }

    // Opens the first of the chosen books; the rest follow as each is closed.
    private func work(_ steps: [Step]) {
        guard let first = steps.first else { return }
        line = Array(steps.dropFirst())
        openedRevision = plex.revision
        lastOpened = first.book.id
        step = first
    }
    private func stepClosed() {
        // A book that was matched or edited has its details now, so it leaves the skipped group.
        if plex.revision != openedRevision, let done = lastOpened { unskip([done]) }
        guard !line.isEmpty else { return }
        let next = line.removeFirst()
        openedRevision = plex.revision
        // A moment, so the first sheet is gone before the next one opens.
        Task { try? await Task.sleep(for: .milliseconds(400)); lastOpened = next.book.id; step = next }
    }
    @State private var lastOpened: String?

    private func save(_ s: AudibleBook, _ book: Item) {
        status = "Saving…"
        Task {
            do {
                if let problem = try await plex.save(s, to: book.id) { status = problem }
                else { queue.removeFirst() }
                plex.revision += 1
            } catch { status = error.localizedDescription }
        }
    }
}
