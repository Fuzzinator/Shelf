import SwiftUI
import PDFKit
import Vision

// Turns a PDF into paragraphs of text, so it can be read in the same reader as an EPUB. Pages that are only
// pictures can be read with the iPhone's text recognition, if you ask for it.
enum PDFText {
    // A line of print, placed on the page as fractions of it, measured from the top left.
    struct Line { let text: String; let box: CGRect }
    typealias Page = [String]   // paragraphs

    static func cache(_ pdf: URL) -> URL { pdf.appendingPathExtension("ocr") }                // finished recognition
    static func partial(_ pdf: URL) -> URL { pdf.appendingPathExtension("ocr-partial") }      // stopped part way
    static func removeCaches(_ pdf: URL) {
        TextCache.remove(pdf)
        for url in [cache(pdf), partial(pdf)] { try? FileManager.default.removeItem(at: url) }
    }
    private static func load(_ url: URL) -> [Page]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Page].self, from: $0) }
    }

    // The answer is remembered for each file, so its pages are only looked through once.
    private static func key(_ pdf: URL) -> String {
        let values = try? pdf.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "pdfText-\(pdf.lastPathComponent)-\(values?.fileSize ?? 0)-\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }
    // What's already known, without opening the PDF. Nil if it hasn't been looked at.
    static func knownHasText(_ pdf: URL) -> Bool? {
        if FileManager.default.fileExists(atPath: cache(pdf).path) { return true }
        return UserDefaults.standard.object(forKey: key(pdf)) as? Bool
    }
    // Whether there's text to read: recognized earlier, or on at least half of a spread of pages.
    // Looks through the file the first time, so call it off the main thread.
    static func hasText(_ pdf: URL) -> Bool {
        if let known = knownHasText(pdf) { return known }
        guard let doc = PDFDocument(url: pdf), doc.pageCount > 0 else { return false }
        let step = max(doc.pageCount / 20, 1)
        let sample = Array(stride(from: 0, to: doc.pageCount, by: step))
        let readable = sample.filter { words(doc.page(at: $0)?.string) >= 5 }.count
        let result = readable * 2 >= sample.count
        UserDefaults.standard.set(result, forKey: key(pdf))
        return result
    }
    private static func words(_ s: String?) -> Int { s.map(ReadAlong.plainWords) ?? 0 }

    // The book as chapters of pages: by the PDF's own outline, or else ten pages at a time.
    static func chapters(_ pdf: URL) -> [BookOpener.Chapter] {
        guard let doc = PDFDocument(url: pdf) else { return [] }
        var pages = load(cache(pdf)) ?? TextCache.value(for: pdf, kind: "pdf") {
            tidy((0..<doc.pageCount).map { i in autoreleasepool { doc.page(at: i).map(lines(of:)) ?? [] } })
        }
        guard !pages.isEmpty else { return [] }
        // A paragraph that runs over a page break is put back together.
        for i in 1..<max(pages.count, 1) {
            guard let tail = pages[i - 1].last, let head = pages[i].first,
                  let last = tail.last, !".!?…\"”".contains(last), head.first?.isLowercase == true else { continue }
            pages[i - 1][pages[i - 1].count - 1] = join(tail, head)
            pages[i].removeFirst()
        }
        var starts: [(page: Int, title: String)] = []
        if let root = doc.outlineRoot {
            for i in 0..<root.numberOfChildren {
                guard let child = root.child(at: i), let page = child.destination?.page else { continue }
                let n = doc.index(for: page)
                if n > (starts.last?.page ?? -1) { starts.append((n, child.label ?? "")) }
            }
        }
        if starts.count < 2 {
            starts = stride(from: 0, to: pages.count, by: 10).map { ($0, "Pages \($0 + 1)–\(min($0 + 10, pages.count))") }
        } else if starts[0].page > 0 {
            starts.insert((0, "Beginning"), at: 0)
        }
        return starts.indices.map { i in
            let end = i + 1 < starts.count ? starts[i + 1].page : pages.count
            let range = min(starts[i].page, pages.count)..<min(max(end, starts[i].page), pages.count)
            let html = pages[range].flatMap { $0 }.map { "<p>\(BookOpener.escape($0))</p>" }.joined()
            return BookOpener.Chapter(title: starts[i].title, html: html)
        }
    }

    private static func lines(of page: PDFPage) -> [Line] {
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width > 0, bounds.height > 0, let all = page.selection(for: bounds) else { return [] }
        return all.selectionsByLine().compactMap { selection in
            guard let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            let r = selection.bounds(for: page)
            return Line(text: text, box: CGRect(x: (r.minX - bounds.minX) / bounds.width, y: (bounds.maxY - r.maxY) / bounds.height,
                                                width: r.width / bounds.width, height: r.height / bounds.height))
        }
    }

    // Drops page numbers and the headings repeated at the top or bottom of pages, then groups lines into paragraphs.
    private static func tidy(_ pages: [[Line]]) -> [Page] {
        func edge(_ l: Line) -> Bool { l.box.minY < 0.09 || l.box.maxY > 0.91 }
        func key(_ l: Line) -> String { l.text.lowercased().filter { $0.isLetter } }
        var seen: [String: Int] = [:]
        for page in pages { for line in page where edge(line) { seen[key(line), default: 0] += 1 } }
        return pages.map { page in
            paragraphs(page.filter { !(edge($0) && (key($0).isEmpty || seen[key($0), default: 0] >= 3)) })
        }
    }

    // A new paragraph starts after a bigger gap than usual, at an indent, or after a short line that ends a sentence.
    private static func paragraphs(_ lines: [Line]) -> Page {
        guard !lines.isEmpty else { return [] }
        let heights = lines.map(\.box.height).sorted()
        let height = heights[heights.count / 2]
        let lefts = lines.map(\.box.minX).sorted()
        let left = lefts[lefts.count / 4]
        let widths = lines.map(\.box.width).sorted()
        let width = widths[widths.count * 3 / 4]
        var out: Page = []
        var previous: Line?
        for line in lines {
            var fresh = previous == nil
            if let p = previous {
                let gap = line.box.minY - p.box.maxY
                let indented = line.box.minX - left > height * 1.2 && p.box.minX - left <= height * 1.2
                let ended = p.box.width < width * 0.8 && p.text.last.map { ".!?…\"”".contains($0) } == true
                fresh = gap > height * 0.9 || gap < -height * 2 || indented || ended
            }
            if fresh { out.append(line.text) }
            else { out[out.count - 1] = join(out[out.count - 1], line.text) }
            previous = line
        }
        return out
    }
    // Joins two lines, mending a word split by a hyphen.
    private static func join(_ a: String, _ b: String) -> String {
        if a.hasSuffix("-"), b.first?.isLowercase == true { return String(a.dropLast()) + b }
        return a + " " + b
    }

    // MARK: Recognition

    // Reads every page that has no text of its own. What's done is kept, so stopping and starting again carries on.
    static func recognize(_ pdf: URL, progress: @escaping @Sendable (Int, Int) -> Void) async throws {
        guard let doc = PDFDocument(url: pdf), doc.pageCount > 0 else { throw EbookError.unreadable }
        var done = load(partial(pdf)) ?? []
        while done.count < doc.pageCount {
            try Task.checkCancellation()
            let page: Page = try autoreleasepool {
                guard let page = doc.page(at: done.count) else { return [] }
                if words(page.string) >= 5 { return paragraphs(lines(of: page)) }
                return paragraphs(try see(page))
            }
            done.append(page)
            if done.count % 5 == 0 { try JSONEncoder().encode(done).write(to: partial(pdf), options: .atomic) }
            progress(done.count, doc.pageCount)
        }
        guard done.joined().reduce(0, { $0 + ReadAlong.plainWords($1) }) >= 40 else {
            try? FileManager.default.removeItem(at: partial(pdf))
            throw EbookError.unreadable
        }
        try JSONEncoder().encode(done).write(to: cache(pdf), options: .atomic)
        try? FileManager.default.removeItem(at: partial(pdf))
    }

    private static func see(_ page: PDFPage) throws -> [Line] {
        let bounds = page.bounds(for: .cropBox)
        let turned = page.rotation % 180 != 0
        let width = turned ? bounds.height : bounds.width, height = turned ? bounds.width : bounds.height
        guard width > 0, height > 0 else { return [] }
        let scale = 2400 / max(width, height)
        let picture = page.thumbnail(of: CGSize(width: width * scale, height: height * scale), for: .cropBox)
        guard let image = picture.cgImage else { return [] }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { found in
            guard let text = found.topCandidates(1).first?.string else { return nil }
            let r = found.boundingBox   // measured from the bottom left
            return Line(text: text, box: CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height))
        }
    }
}

// Opens a PDF in the usual reader, offering to recognize the text first when its pages are only pictures.
struct PDFBookView: View {
    let book: Item
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var readable: Bool?
    @State private var pages = false
    @State private var job: Task<Void, Never>?
    @State private var done = 0
    @State private var total = 0
    @State private var error: String?

    var body: some View {
        Group {
            switch readable {
            case .some(true): TextReaderView(book: book, url: url, originalPages: { pages = true })
            case .some(false): offer
            case .none: ProgressView()
            }
        }
        .task {
            let url = url
            readable = await Task.detached(priority: .userInitiated) { PDFText.hasText(url) }.value
        }
        .fullScreenCover(isPresented: $pages) { PDFReaderView(book: book, url: url) }
        .onDisappear { if !pages { stop() } }
    }

    private var offer: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "text.viewfinder").font(.system(size: 52)).foregroundStyle(.tint)
                Text("This PDF is pictures of pages").font(.title2.bold())
                Text("Your iPhone can try to read the text from them, so it can follow along with the audiobook. It can take a while for a long book, and some words may come out wrong. Keep Talehold open while it works.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                if job != nil {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                    Text(total > 0 ? "Page \(done) of \(total)" : "Starting…").font(.footnote).foregroundStyle(.secondary)
                    Button("Stop", role: .cancel) { stop() }
                } else {
                    Button("Recognize the text") { start() }.buttonStyle(.borderedProminent)
                    Button("Just view the pages") { pages = true }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
            }
            .padding(32)
            .navigationTitle(book.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Done") { stop(); dismiss() } } }
        }
    }

    private func start() {
        error = nil; done = 0; total = 0
        UIApplication.shared.isIdleTimerDisabled = true
        let url = url
        job = Task {
            let work = Task.detached(priority: .userInitiated) {
                try await PDFText.recognize(url) { n, of in Task { @MainActor in done = n; total = of } }
            }
            do {
                try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                readable = true
            } catch is CancellationError {
            } catch {
                Log.error(.reader, "Recognizing a PDF's text failed: \(Log.describe(error))")
                self.error = "Couldn’t read any text from these pages."
            }
            job = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }
    private func stop() {
        job?.cancel()
        UIApplication.shared.isIdleTimerDisabled = false
    }
}
