import SwiftUI
import PDFKit

extension ReadAlongSource {
    // A PDF's contents list comes from its outline. Its words come from the text layer.
    static func pdf(url: URL, outline: [PDFModel.OutlineEntry]) -> ReadAlongSource? {
        guard let doc = PDFDocument(url: url) else { return nil }
        return ReadAlongSource(pages: doc.pageCount,
                               points: outline.map { Point(title: $0.title, page: $0.page, offset: { 0 }) },
                               makeCounter: {
            let own = PDFDocument(url: url)   // each background task opens its own copy
            return { own?.page(at: $0)?.string.map(ReadAlong.plainWords) ?? 0 }
        }, makeWords: {
            let own = PDFDocument(url: url)
            return { own?.page(at: $0)?.string.map(ReadAlong.tokens(plain:)) ?? [] }
        })
    }
}

@MainActor @Observable final class PDFModel: NSObject, UIGestureRecognizerDelegate {
    struct OutlineEntry: Identifiable { let id = UUID(); let title: String; let page: Int; let level: Int }
    let view = PDFView()
    let document: PDFDocument
    var following = true
    var tapped: (page: Int, fraction: Double)?
    private(set) var outline: [OutlineEntry] = []

    init?(url: URL) {
        guard let document = PDFDocument(url: url) else { return nil }
        self.document = document
        super.init()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.pageShadowsEnabled = false
        view.backgroundColor = .systemBackground
        let tap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
        let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
        for g in [tap, pan] { g.cancelsTouchesInView = false; g.delegate = self; view.addGestureRecognizer(g) }
        if let root = document.outlineRoot { walk(root, level: 0) }
    }
    private func walk(_ node: PDFOutline, level: Int) {
        for i in 0..<node.numberOfChildren {
            guard let child = node.child(at: i) else { continue }
            if let page = child.destination?.page {
                outline.append(OutlineEntry(title: child.label ?? "", page: document.index(for: page), level: level))
            }
            walk(child, level: level + 1)
        }
    }
    nonisolated func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func didTap(_ g: UITapGestureRecognizer) {
        let point = g.location(in: view)
        guard let page = view.page(for: point, nearest: true), let text = page.string as NSString?, text.length > 0 else { return }
        let index = page.characterIndex(at: view.convert(point, to: page))
        guard index >= 0 else { return }
        tapped = (document.index(for: page), Double(index) / Double(text.length))
    }
    @objc private func didPan(_ g: UIPanGestureRecognizer) {
        if g.state == .began { following = false }
    }

    func go(toPage index: Int) {
        if let page = document.page(at: index) { view.go(to: page) }
    }
    func clearHighlight() { view.highlightedSelections = nil }

    // Marks the sentence at this point in the page's text.
    func highlight(page index: Int, fraction: Double, scroll: Bool) {
        guard fraction.isFinite, let page = document.page(at: index), let string = page.string, !string.isEmpty else { return }
        let text = string as NSString
        let at = min(max(Int(Double(text.length) * fraction), 0), text.length - 1)
        func ends(_ c: unichar) -> Bool { c == 0x2E || c == 0x21 || c == 0x3F || c == 0x2026 }
        var s = at
        while s > 0, !ends(text.character(at: s - 1)) { s -= 1 }
        while s < text.length, UnicodeScalar(text.character(at: s)).map({ CharacterSet.whitespacesAndNewlines.contains($0) }) ?? false { s += 1 }
        var e = at
        while e < text.length, !ends(text.character(at: e)) { e += 1 }
        e = min(text.length, e + 1)
        guard e > s, let selection = page.selection(for: NSRange(location: s, length: e - s)) else { return }
        selection.color = UIColor.systemYellow.withAlphaComponent(0.5)
        view.highlightedSelections = [selection]
        if scroll {
            let rect = view.convert(selection.bounds(for: page), from: page)
            if !view.bounds.insetBy(dx: 0, dy: 90).contains(rect) { view.go(to: selection) }
        }
    }
}

struct PDFContainer: UIViewRepresentable {
    let view: PDFView
    func makeUIView(context: Context) -> PDFView { view }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}

// Reads a PDF, and follows the narration through its text when it has any.
struct PDFReaderView: View {
    let book: Item
    let url: URL
    @Environment(Player.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var model: PDFModel?
    @State private var along: ReadAlong?
    @State private var failed = false
    @State private var noText = false
    @State private var showContents = false
    @State private var shown = ""
    @State private var signature = ""
    @State private var sync = SpeechSync()
    @State private var showSync = false
    @AppStorage(HighlightTiming.key) private var delay = HighlightTiming.standard   // seconds later (or earlier) than the narration
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
    private var listening: Bool { player.book?.id == book.id }
    private var locale: Locale { Hearing.locale(for: BookLanguage.normalize(book.language)) }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemBackground).ignoresSafeArea()
                if let model { PDFContainer(view: model.view) }
                else if failed {
                    ContentUnavailableView("Couldn’t open this PDF", systemImage: "doc", description: Text("It may be damaged or locked."))
                } else { ProgressView() }
            }
            .navigationBarTitleDisplayMode(.inline).navigationTitle(book.title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { save(); dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSync = true } label: { Image(systemName: "waveform") }.disabled(noText).accessibilityLabel("Sync to the narration")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showContents = true } label: { Image(systemName: "list.bullet") }
                        .disabled(model?.outline.isEmpty ?? true).accessibilityLabel("Contents")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let model {
                    VStack(spacing: 0) {
                        if noText {
                            Text("These page pictures can’t be highlighted. Recognize the text to follow along in the text view.")
                                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal).padding(.top, 8)
                        }
                        ReadAlongBar(book: book, hasTap: model.tapped != nil,
                                     following: Binding(get: { model.following }, set: { model.following = $0; shown = "" }),
                                     playFrom: { if let t = model.tapped { playFrom(t) } },
                                     mark: { if let t = model.tapped { markHere(t) } },
                                     dismissTap: { model.tapped = nil },
                                     syncing: sync.busy, syncStatus: sync.status,
                                     sync: noText ? nil : { if let along { Task { await sync.syncNow(book: book, player: player, along: along, locale: locale) } } })
                    }.background(.bar)
                }
            }
        }
        .task { await start() }
        .onReceive(tick) { _ in followAudio() }
        .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { _ in save() }
        .sheet(isPresented: $showSync) {
            NavigationStack {
                Form {
                    Section { HighlightDelayRow() } header: { Text("Highlight timing") }
                    SyncSection(book: book, along: along, locale: locale, sync: sync)
                    if let along, along.hasMarks {
                        Section { Button("Forget the spots I marked", role: .destructive) { along.resetMarks(); shown = "" } }
                    }
                }
                .navigationTitle("Sync").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { showSync = false } }
            }.presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showContents) {
            if let model {
                NavigationStack {
                    List(model.outline) { entry in
                        Button { model.go(toPage: entry.page); showContents = false } label: {
                            Text(entry.title).padding(.leading, CGFloat(entry.level) * 16).foregroundStyle(.primary)
                        }
                    }
                    .navigationTitle("Contents").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showContents = false } }
                }
            }
        }
    }

    private func start() async {
        guard let model = PDFModel(url: url) else { failed = true; return }
        self.model = model
        let saved = (Prefs.d.dictionary(forKey: Scope.key("pdfPagePosition")) as? [String: [Double]])?[book.id]
        if let page = saved?.first { model.go(toPage: Int(page)) }
        guard let source = ReadAlongSource.pdf(url: url, outline: model.outline) else { return }
        let along = ReadAlong(source: source, bookID: book.id)
        self.along = along
        await along.prepare()
        noText = along.total < 40
        followAudio()
    }
    private func save() {
        guard let model, let page = model.view.currentPage else { return }
        var all = Prefs.d.dictionary(forKey: Scope.key("pdfPagePosition")) as? [String: [Double]] ?? [:]
        all[book.id] = [Double(model.document.index(for: page)), 0]
        Prefs.d.set(all, forKey: Scope.key("pdfPagePosition"))
    }

    private func followAudio() {
        guard let model, let along, along.isReady, !noText, listening, let seconds = player.bookSeconds else { return }
        Task { await sync.auto(book: book, player: player, along: along, locale: locale) }
        let sig = "\(along.lead)-\(player.tracks.count)-\(player.chapters.count)-\(Int(player.bookDuration))"
        if sig != signature { along.rebuild(audio: player.audioChapters(), duration: player.bookDuration, tracks: player.trackSpans()); signature = sig; shown = "" }
        guard model.following else { return }
        let target = along.page(forWord: along.word(at: seconds - delay))
        let key = "\(target.index)-\(Int(target.fraction * 4000))"
        guard key != shown else { return }
        shown = key
        model.highlight(page: target.index, fraction: target.fraction, scroll: true)
    }
    private func playFrom(_ spot: (page: Int, fraction: Double)) {
        guard let along, let model else { return }
        player.jump(toBookSeconds: along.seconds(atWord: along.word(page: spot.page, fraction: spot.fraction)))
        model.tapped = nil; model.following = true; shown = ""
    }
    private func markHere(_ spot: (page: Int, fraction: Double)) {
        guard let along, let model, let seconds = player.bookSeconds else { return }
        along.mark(seconds: seconds, word: along.word(page: spot.page, fraction: spot.fraction))
        model.tapped = nil; model.following = true; shown = ""
    }
}

// Picks the reader for the kind of file.
struct ReaderView: View {
    let book: Item
    let url: URL
    var body: some View {
        if url.pathExtension.lowercased() == "pdf" { PDFBookView(book: book, url: url) } else { TextReaderView(book: book, url: url) }
    }
}
