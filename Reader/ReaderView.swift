import SwiftUI
import WebKit

struct WebContainer: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// Reads the book's EPUB, and while the audiobook plays, follows along with it.
struct TextReaderView: View {
    let book: Item
    let url: URL
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @AppStorage("readerSize") private var size = 20.0
    @AppStorage("readerTheme") private var theme = "system"
    @AppStorage("readerFont") private var font = "publisher"
    @State private var model: ReaderModel?
    @State private var along: ReadAlong?
    @State private var failed = false
    @State private var panel: String?
    @State private var shown = ""          // what the page was last told to highlight
    @State private var signature = ""      // what the chapter matching was last worked out from
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var look: ReaderLook { ReaderLook(size: size, theme: theme, font: font, dark: scheme == .dark) }
    private var listening: Bool { player.book?.id == book.id }

    var body: some View {
        NavigationStack {
            ZStack {
                look.background.ignoresSafeArea()
                if let model { WebContainer(view: model.webView) }
                else if failed {
                    ContentUnavailableView("Couldn’t open this ebook", systemImage: "book.closed",
                                           description: Text("It may be damaged. Try adding it again."))
                } else { ProgressView() }
            }
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(model.flatMap(chapterTitle) ?? book.title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { savePosition(); dismiss() } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { panel = "toc" } label: { Image(systemName: "list.bullet") }.disabled(model == nil).accessibilityLabel("Contents")
                    Button { panel = "look" } label: { Image(systemName: "textformat.size") }.accessibilityLabel("Text settings")
                }
            }
            .safeAreaInset(edge: .bottom) { if let model { bar(model) } }
        }
        .task { await start() }
        .onReceive(tick) { _ in followAudio() }
        .onChange(of: look) { model?.look = look; model?.restyle(); shown = "" }
        .onChange(of: model?.frac) { savePosition() }
        .sheet(isPresented: Binding(get: { panel == "toc" }, set: { if !$0 { panel = nil } })) {
            if let model { ContentsList(model: model) { panel = nil } }
        }
        .sheet(isPresented: Binding(get: { panel == "look" }, set: { if !$0 { panel = nil } })) {
            ReaderLookSheet(size: $size, theme: $theme, font: $font, along: along) { shown = "" }
                .presentationDetents([.medium])
        }
    }

    // MARK: Opening

    private func start() async {
        guard let epub = BookOpener.open(url) else { failed = true; return }
        let model = ReaderModel(epub), along = ReadAlong(source: .epub(epub), bookID: book.id)
        model.look = look
        self.model = model; self.along = along
        let saved = savedPosition()
        model.open(saved?.page ?? firstPage(epub), fraction: saved?.fraction)
        await along.prepare()
        followAudio()
    }
    // Past the cover and the copyright page.
    private func firstPage(_ epub: Epub) -> Int {
        epub.toc.first.flatMap { epub.index(of: $0.path) } ?? 0
    }
    private func chapterTitle(_ model: ReaderModel) -> String? {
        model.epub.toc.last { (model.epub.index(of: $0.path) ?? 0) <= model.spine }?.title
    }

    private func savedPosition() -> (page: Int, fraction: Double)? {
        let all = Prefs.d.dictionary(forKey: Scope.key("readerPosition")) as? [String: [Double]] ?? [:]
        guard let p = all[book.id], p.count == 2 else { return nil }
        return (Int(p[0]), p[1])
    }
    private func savePosition() {
        guard let model, !model.loading else { return }
        var all = Prefs.d.dictionary(forKey: Scope.key("readerPosition")) as? [String: [Double]] ?? [:]
        all[book.id] = [Double(model.spine), model.frac]
        Prefs.d.set(all, forKey: Scope.key("readerPosition"))
    }

    // MARK: Following the narration

    private func followAudio() {
        guard let model, let along, along.isReady, listening, let seconds = player.bookSeconds else { return }
        let sig = "\(player.tracks.count)-\(player.chapters.count)-\(Int(player.bookDuration))"
        if sig != signature {
            along.rebuild(audio: player.audioChapters(), duration: player.bookDuration)
            signature = sig; shown = ""
        }
        guard model.following, !model.loading else { return }
        let target = along.page(forWord: along.word(at: seconds))
        if target.index != model.spine { model.open(target.index, fraction: target.fraction); shown = ""; return }
        let key = "\(target.index)-\(Int(target.fraction * 4000))"
        guard key != shown else { return }
        shown = key
        model.highlight(target.fraction, scroll: true)
    }

    private func playFrom(_ model: ReaderModel, _ fraction: Double) {
        guard let along else { return }
        player.jump(toBookSeconds: along.seconds(atWord: along.word(page: model.spine, fraction: fraction)))
        model.tapped = nil; model.following = true; shown = ""
    }
    // The narrator is at the tapped spot right now. Corrects the estimate from here on.
    private func markHere(_ model: ReaderModel, _ fraction: Double) {
        guard let along, let seconds = player.bookSeconds else { return }
        along.mark(seconds: seconds, word: along.word(page: model.spine, fraction: fraction))
        model.tapped = nil; model.following = true; shown = ""
    }

    // MARK: Bottom bar

    private func bar(_ model: ReaderModel) -> some View {
        ReadAlongBar(book: book, hasTap: model.tapped != nil,
                     following: Binding(get: { model.following }, set: { model.following = $0; shown = "" }),
                     playFrom: { if let t = model.tapped { playFrom(model, t) } },
                     mark: { if let t = model.tapped { markHere(model, t) } },
                     dismissTap: { model.tapped = nil })
    }
}

// The strip along the bottom of either reader: play and pause, following the audio, and what to do with a tapped spot.
struct ReadAlongBar: View {
    let book: Item
    let hasTap: Bool
    @Binding var following: Bool
    let playFrom: () -> Void
    let mark: () -> Void
    let dismissTap: () -> Void
    @Environment(Player.self) private var player
    private var listening: Bool { player.book?.id == book.id }

    var body: some View {
        HStack(spacing: 12) {
            if hasTap {
                if listening {
                    Button(action: playFrom) { Label("Play from here", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
                    Button(action: mark) { Label("Narrator is here", systemImage: "mappin") }.buttonStyle(.bordered)
                } else {
                    Text("Start the audiobook to jump to a spot.").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: dismissTap) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.accessibilityLabel("Dismiss")
            } else if listening {
                Button { player.toggle() } label: { Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.title3).frame(width: 36, height: 36) }
                    .accessibilityLabel(player.playing ? "Pause" : "Play")
                Text(player.span.title).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !following { Button("Follow audio") { following = true }.buttonStyle(.borderedProminent) }
            } else {
                Button { Task { try? await Services.start(book) } } label: { Label("Listen to this book", systemImage: "headphones") }.buttonStyle(.bordered)
                Spacer()
            }
        }
        .font(.subheadline)
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }
}

private struct ContentsList: View {
    let model: ReaderModel
    let close: () -> Void
    var body: some View {
        NavigationStack {
            List(model.epub.toc) { entry in
                Button { model.open(entry); close() } label: {
                    Text(entry.title).padding(.leading, CGFloat(entry.level) * 16).foregroundStyle(.primary)
                }
            }
            .navigationTitle("Contents").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { close() } }
            .overlay { if model.epub.toc.isEmpty { Text("This book has no contents list.").foregroundStyle(.secondary) } }
        }
    }
}

private struct ReaderLookSheet: View {
    @Binding var size: Double
    @Binding var theme: String
    @Binding var font: String
    let along: ReadAlong?
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("Text size: \(Int(size))", value: $size, in: 14...34, step: 1)
                    Picker("Theme", selection: $theme) {
                        Text("Match system").tag("system"); Text("Light").tag("light"); Text("Sepia").tag("sepia"); Text("Dark").tag("dark")
                    }
                    Picker("Font", selection: $font) {
                        Text("Book’s own").tag("publisher"); Text("Serif").tag("serif"); Text("Sans-serif").tag("sans")
                    }
                }
                if let along, along.hasMarks {
                    Section {
                        Button("Forget the spots I marked", role: .destructive) { confirm = true }
                    } footer: {
                        Text("Tap a sentence and choose “Narrator is here” to correct where the text and narration line up.")
                    }
                }
            }
            .navigationTitle("Reading").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Forget the spots I marked", isPresented: $confirm, titleVisibility: .visible) {
                Button("Forget them", role: .destructive) { along?.resetMarks(); changed() }
            }
        }
    }
}
