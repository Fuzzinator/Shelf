import SwiftUI
import AVKit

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
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let book: Item
    @State private var title = ""
    @State private var narrator = ""
    @State private var series = ""
    @State private var publisher = ""
    @State private var summary = ""
    @State private var original: Item?
    @State private var message: String?

    var body: some View {
        Form {
            Section("Title") { TextField("Title", text: $title) }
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
            guard let i = try? await plex.details(book) else { message = "Couldn’t load this book."; return }
            original = i; title = i.title; narrator = i.narrators; publisher = i.studio ?? ""; summary = i.summary ?? ""
            series = i.series.replacingOccurrences(of: "Series: ", with: "")
        }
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
        Task {
            do {
                if let problem = try await plex.save(b, to: book.id) { message = problem; plex.revision += 1 }
                else { plex.revision += 1; dismiss() }
            } catch { message = error.localizedDescription }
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
        let spots = Array(([Spot(track: index, seconds: time, date: Date(), started: started ? true : nil)] + log).prefix(50))
        Prefs.d.set(try? JSONEncoder().encode(spots), forKey: Scope.key("log-" + id))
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
    @AppStorage("skipBack") private var back = 15
    @AppStorage("skipForward") private var forward = 30
    var body: some View {
        VStack(spacing: 20) {
            Text(player.book?.title ?? "").font(.title.bold()).multilineTextAlignment(.center).lineLimit(3)
            big(player.playing ? "pause.fill" : "play.fill") { player.toggle() }
            HStack(spacing: 20) {
                big("gobackward.\(back)") { player.remember(); player.skip(-Double(back)) }
                big("goforward.\(forward)") { player.remember(); player.skip(Double(forward)) }
            }
            Button("Exit car mode") { dismiss() }.font(.title2).padding()
        }
        .padding().preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
    private func big(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).font(.system(size: 64)).frame(maxWidth: .infinity, maxHeight: .infinity) }
            .buttonStyle(.bordered)
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView { AVRoutePickerView() }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
