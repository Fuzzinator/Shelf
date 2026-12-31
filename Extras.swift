import SwiftUI
import AVKit
import PhotosUI

extension AudibleBook {
    // Other catalogs, for books Audible doesn't list.
    static func find(_ source: String, title: String, author: String) async throws -> [AudibleBook] {
        if source == "Audible" { return try await search(title: title, author: author) }
        let apple = source == "Apple Books"
        var c = URLComponents(string: apple ? "https://itunes.apple.com/search" : "https://openlibrary.org/search.json")!
        let words = "\(title) \(author)"
        c.queryItems = apple ? [.init(name: "media", value: "audiobook"), .init(name: "term", value: words)]
                             : [.init(name: "q", value: words), .init(name: "limit", value: "20")]
        let (data, _) = try await URLSession.shared.data(from: c.url!)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let list = json?[apple ? "results" : "docs"] as? [[String: Any]] ?? []
        return list.map { r in
            var b = AudibleBook(asin: UUID().uuidString)
            b.title = r[apple ? "collectionName" : "title"] as? String
            let who = apple ? r["artistName"] as? String : (r["author_name"] as? [String])?.first
            b.authors = who.map { [Person(name: $0)] }
            b.publisher_summary = r["description"] as? String
            b.release_date = (r["releaseDate"] as? String).map { String($0.prefix(10)) }
            let art = apple ? (r["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100", with: "600x600")
                            : (r["cover_i"] as? Int).map { "https://covers.openlibrary.org/b/id/\($0)-L.jpg" }
            b.product_images = art.map { ["500": $0] }
            return b
        }
    }
}

struct EditBook: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var title = ""
    @State private var author = ""
    @State private var originalAuthor = ""
    @State private var narrator = ""
    @State private var series = ""
    @State private var publisher = ""
    @State private var summary = ""
    @State private var original: Item?
    @State private var message: String?

    var body: some View {
        Form {
            Section("Title") { TextField("Title", text: $title) }
            Section {
                TextField("Author", text: $author)
                ForEach(authorMatches, id: \.id) { a in
                    Button { author = a.name } label: { Label(a.name, systemImage: "person.crop.circle") }
                }
            } header: { Text("Author") } footer: {
                Text("Pick an existing author to move just this book to them on your server. A name it doesn’t have yet is saved in Talehold on this phone if the server won’t take it.")
            }
            if store.isOwner { CoverEditor(id: book.id, thumb: original?.thumb ?? book.thumb) }
            Section("Narrators, separated by commas") { TextField("Narrator", text: $narrator) }
            Section("Series") { TextField("Series", text: $series) }
            Section("Publisher") { TextField("Publisher", text: $publisher) }
            Section("Summary") { TextField("Summary", text: $summary, axis: .vertical).lineLimit(4...12) }
            if let message { Text(message) }
        }
        .navigationTitle("Edit").navigationBarBackButtonHidden()
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered)
                Spacer()
                Button("Save") { save() }.buttonStyle(.borderedProminent).disabled(original == nil || title.isEmpty)
            }.padding().background(.bar)
        }
        .task {
            guard let i = try? await store.server.details(book.id) else { message = "Couldn’t load this book."; return }
            original = i; title = i.title
            originalAuthor = store.renamed([i]).first?.parentTitle ?? ""   // as shown in Talehold, including any change made here
            author = originalAuthor; narrator = i.narrators; publisher = i.studio ?? ""; summary = i.summary ?? ""
            series = i.series.replacingOccurrences(of: "Series: ", with: "")
        }
    }
    // Authors already in the library that match what's typed, for picking instead of typing out.
    private var authorMatches: [(name: String, id: String)] {
        let typed = author.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty, typed != originalAuthor else { return [] }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return Array(store.authors.filter {
            $0.name.range(of: typed, options: options) != nil && $0.name.compare(typed, options: options) != .orderedSame
        }.prefix(4))
    }
    // Moves this book to another author in Plex, and checks that it took. When Plex doesn't take it,
    // the author is kept in Talehold on this phone instead, and the answer says so.
    private func moveToAuthor(_ name: String) async -> String? {
        let existing = store.authors.first { $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        var reason = ""
        do {
            if let existing { try await store.server.moveBook(book.id, toAuthor: existing.id) }
            else { try await store.server.moveBook(book.id, toNewAuthor: name) }
            try? await Task.sleep(for: .milliseconds(600))
            let now = try? await store.server.details(book.id)
            if now?.parentTitle?.caseInsensitiveCompare(name) == .orderedSame { store.setAuthor(book.id, ""); return nil }
        } catch { reason = " (\(error.localizedDescription))" }
        store.setAuthor(book.id, name)
        return existing == nil
            ? "\(store.server.kind.name) didn’t take a new author name\(reason), so “\(name)” is saved in Talehold on this phone. Pick an existing author to change it there."
            : "\(store.server.kind.name) didn’t accept the author change\(reason), so “\(name)” is saved in Talehold on this phone."
    }
    // Sends only what changed.
    private func save() {
        guard let o = original else { return }
        var b = AudibleBook(asin: book.id)
        if title != o.title { b.title = title }
        if summary != o.summary ?? "" { b.publisher_summary = summary }
        if publisher != o.studio ?? "" { b.publisher_name = publisher }
        if narrator != o.narrators { b.narrators = narrator.split(separator: ",").map { .init(name: $0.trimmingCharacters(in: .whitespaces)) } }
        if series != o.series.replacingOccurrences(of: "Series: ", with: "") { b.series = [.init(title: series)] }
        let newAuthor = author.trimmingCharacters(in: .whitespaces)
        Task {
            var notes: [String] = []
            if newAuthor != originalAuthor {
                // Blank, or Plex's own name again, just drops any change made only in Talehold.
                if newAuthor.isEmpty || newAuthor == (o.parentTitle ?? "") { store.setAuthor(book.id, "") }
                else if let note = await moveToAuthor(newAuthor) { notes.append(note) }
            }
            do { if let problem = try await store.server.save(b, to: book.id) { notes.append(problem) } }
            catch { notes.append(error.localizedDescription) }
            store.revision += 1
            if notes.isEmpty { dismiss() } else { message = notes.joined(separator: "\n") }
        }
    }
}

// Places you were before a jump, so you can get back, plus each time a book started playing.
struct Spot: Codable, Hashable { let track: Int; let seconds: Double; let date: Date; var started: Bool? }

extension Player {
    var log: [Spot] {
        guard let id = book?.id, let d = Prefs.d.data(forKey: Scope.key("log-" + id)) else { return [] }
        return (try? JSONDecoder().decode([Spot].self, from: d)) ?? []
    }
    // started: the book began playing (not a resume of the same book after pausing). Always logged.
    func remember(started: Bool = false) {
        guard let id = book?.id else { return }
        if !started {
            guard time > 5 else { return }
            if let last = log.first, last.track == index, abs(last.seconds - time) < 20 { return }
        }
        record(Spot(track: index, seconds: time, date: Date(), started: started ? true : nil), for: id)
    }
    // Adds to any book's log, loaded or not.
    func record(_ spot: Spot, for id: String) {
        let old = Prefs.d.data(forKey: Scope.key("log-" + id)).flatMap { try? JSONDecoder().decode([Spot].self, from: $0) } ?? []
        Prefs.d.set(try? JSONEncoder().encode(Array(([spot] + old).prefix(50))), forKey: Scope.key("log-" + id))
    }
}

struct LogView: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List(player.log, id: \.self) { s in
                Button {
                    player.remember()
                    player.load(s.track, at: s.seconds)
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: s.started == true ? "play.circle.fill" : "arrow.uturn.backward.circle")
                            .foregroundStyle(s.started == true ? Color.accentColor : .secondary)
                        VStack(alignment: .leading) {
                            if s.started == true { Text("Started playing").font(.caption.bold()).foregroundStyle(.secondary) }
                            Text("\(player.tracks.indices.contains(s.track) ? player.tracks[s.track].label(s.track + 1) : "Part") · \(clock(s.seconds))")
                            Text(s.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Listening log")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct CarMode: View {
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var saved = false
    var body: some View {
        let back = player.skipBack, forward = player.skipForward
        VStack(spacing: 20) {
            Text(player.book?.title ?? "").font(.title.bold()).multilineTextAlignment(.center).lineLimit(3)
            big(player.playing ? "pause.fill" : "play.fill", busy: player.buffering) { player.toggle() }
            HStack(spacing: 20) {
                big("gobackward.\(back)") { player.remember(); player.skip(-Double(back)) }
                big("goforward.\(forward)") { player.remember(); player.skip(Double(forward)) }
            }
            // One tap, no typing: add the note later.
            Button(saved ? "Bookmarked" : "Bookmark", systemImage: saved ? "bookmark.fill" : "bookmark") {
                guard player.addBookmark() != nil else { return }
                saved = true
                Task { try? await Task.sleep(for: .seconds(2)); saved = false }
            }.font(.title2).buttonStyle(.bordered).controlSize(.large)
            Button("Exit car mode") { dismiss() }.font(.title2).padding()
        }
        .padding().preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
    private func big(_ icon: String, busy: Bool = false, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 64)).buffering(busy).frame(maxWidth: .infinity, maxHeight: .infinity) }
            .buttonStyle(.bordered)
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

// Sets the cover of a book or collection, from a photo or an image link. It's saved to Plex right away.
struct CoverEditor: View {
    @Environment(LibraryStore.self) private var store
    let id: String
    var thumb: String?
    @State private var shown: String?
    @State private var photo: PhotosPickerItem?
    @State private var link = ""
    @State private var status: String?
    @State private var busy = false

    var body: some View {
        Section {
            HStack(spacing: 16) {
                Cover(book: Item(ratingKey: id, title: "", thumb: shown ?? thumb)).frame(width: 90)
                VStack(alignment: .leading, spacing: 12) {
                    PhotosPicker(selection: $photo, matching: .images) { Label("Choose a photo", systemImage: "photo") }
                    if busy { ProgressView() }
                }
            }
            HStack {
                TextField("Or paste an image link", text: $link)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).onSubmit { useLink() }
                if !link.isEmpty { Button("Use") { useLink() }.buttonStyle(.borderless) }
            }
            if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Cover") }
        .disabled(busy)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                busy = true; status = "Uploading…"
                if let data = try? await item.loadTransferable(type: Data.self), let jpeg = Self.jpeg(data) {
                    await change { try await store.server.setCover(id, jpeg: jpeg) }
                } else { status = "Couldn’t read that photo." }
                photo = nil; busy = false
            }
        }
    }
    private func useLink() {
        guard let u = URL(string: link.trimmingCharacters(in: .whitespaces)), u.scheme?.hasPrefix("http") == true else {
            status = "That isn’t a web address for an image."; return
        }
        Task { busy = true; status = "Saving…"; await change { try await store.server.setCover(id, link: u.absoluteString) }; link = ""; busy = false }
    }
    private func change(_ work: () async throws -> Void) async {
        do {
            try await work()
            try? await Task.sleep(for: .seconds(1.5))   // give Plex a moment to store the cover
            store.revision += 1
            shown = (try? await store.server.details(id))?.thumb
            status = "Cover updated."
        } catch { status = "Couldn’t set the cover. \(error.localizedDescription)" }
    }
    // Smaller than a phone photo: covers are shown small, and uploads can be slow away from home.
    private static func jpeg(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let longest = max(image.size.width, image.size.height)
        let scale = min(1, 1400 / longest)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
