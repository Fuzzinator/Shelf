import SwiftUI
import UniformTypeIdentifiers
import PDFKit

enum EbookError: LocalizedError {
    case notEpub, unreadable, unavailable, failed
    var errorDescription: String? {
        switch self {
        case .notEpub: return "Talehold can’t read that kind of file. It reads EPUB, PDF, Word, FB2, RTF, HTML and text."
        case .unreadable: return "Talehold couldn’t open that file. It may be damaged or locked."
        case .unavailable: return "This server has no EPUB for the book."
        case .failed: return "The download didn’t finish. Try again."
        }
    }
}

// The ebooks linked to books, kept on the phone. Each book has at most one.
@MainActor @Observable final class EbookLibrary {
    static let shared = EbookLibrary()
    private(set) var files: [String: String] = [:]   // book id → file name
    private init() { reload() }

    private var folder: URL { URL.applicationSupportDirectory.appending(path: "ebooks") }
    // Ebooks belong to a library, like the reading list does.
    func reload() { files = Prefs.d.dictionary(forKey: Scope.key("ebooks")) as? [String: String] ?? [:] }
    private func save() { Prefs.d.set(files, forKey: Scope.key("ebooks")) }

    func url(for id: String) -> URL? {
        files[id].map { folder.appending(path: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
    func has(_ id: String) -> Bool { url(for: id) != nil }

    // A file picked from Files.
    func add(from source: URL, for book: Item) throws {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard BookOpener.canOpen(source.pathExtension) else { throw EbookError.notEpub }
        try store(copying: source, for: book)
    }
    // A file downloaded from a server.
    func add(downloaded temp: URL, for book: Item) throws { try store(copying: temp, for: book) }

    private func store(copying source: URL, for book: Item) throws {
        defer { if has(book.id) { LiveText.setPreferred(false, book.id) } }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = source.pathExtension.lowercased()
        let name = UUID().uuidString + "." + ext
        let destination = folder.appending(path: name)
        // A narrated book carries its own audio, often hundreds of megabytes. Talehold plays your audiobook, so it's left out.
        if ext == "epub", let zip = EpubArchive(url: source), zip.audioBytes > 20_000_000 {
            try zip.writeCopy(to: destination, dropping: EpubArchive.isAudio)
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let readable = ext == "pdf" ? PDFDocument(url: destination) != nil : BookOpener.open(destination) != nil
        guard readable else {
            try? FileManager.default.removeItem(at: destination)
            throw EbookError.unreadable
        }
        remove(book.id)
        files[book.id] = name
        if ext == "pdf" { Task.detached(priority: .utility) { _ = PDFText.hasText(destination) } }
        save()
        CloudSync.shared.later()
    }
    // `everywhere` also removes it from your other devices; signing out leaves them alone.
    func remove(_ id: String, everywhere: Bool = true) {
        if everywhere, let name = files[id] {
            let gone = UserDefaults.standard.stringArray(forKey: "ebookGone") ?? []
            UserDefaults.standard.set(gone + [name], forKey: "ebookGone")
            CloudSync.shared.later()
        }
        if let url = url(for: id) { try? FileManager.default.removeItem(at: url); PDFText.removeCaches(url) }
        if files.removeValue(forKey: id) != nil { save() }
    }
    func removeAll(everywhere: Bool = true) { for id in Array(files.keys) { remove(id, everywhere: everywhere) } }
    var size: Int64 {
        files.values.reduce(0) { total, name in
            total + Int64((try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)[.size] as? Int) ?? 0)
        }
    }

    // From the server, when it has an EPUB attached to the book.
    func fetch(for book: Item, from server: any BookServer) async throws {
        guard let url = server.ebookURL(book) else { throw EbookError.unavailable }
        let (temp, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw EbookError.failed }
        // Audiobookshelf says the format, and the file needs it for a name.
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".epub")
        try FileManager.default.moveItem(at: temp, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try add(downloaded: file, for: book)
    }

    // From one of your ebook servers.
    func add(_ candidate: EbookCandidate, for book: Item) async throws {
        let file = try await EbookFinder.download(candidate)
        defer { try? FileManager.default.removeItem(at: file) }
        try add(downloaded: file, for: book)
    }
    // When the setting's on, a confident match is linked without asking.
    func autoLink(_ book: Item) async {
        let servers = OPDSServers.shared.list
        guard !servers.isEmpty, !has(book.id), !Mode.offline, !Net.shared.expensive else { return }
        guard let top = await EbookFinder.search(for: book, in: servers).first, top.score >= 0.85 else { return }
        try? await add(top, for: book)
    }
}

struct ReaderTarget: Identifiable { let url: URL; var id: URL { url } }

// The button on a book's page: opens the ebook, or offers to add one.
struct EbookButton: View {
    let book: Item
    @State private var reading: ReaderTarget?
    @State private var setup = false
    @State private var live = false
    @Environment(LibraryStore.self) private var store
    private let library = EbookLibrary.shared

    var body: some View {
        let url = library.url(for: book.id)
        let _ = (reading == nil, setup, live)   // look again after any of these closes
        let useLive = LiveText.preferred(book.id)
        Menu {
            Button(url == nil ? "Add ebook…" : "Manage ebook…", systemImage: "books.vertical") { setup = true }
            if useLive, let url { Button("Read the ebook", systemImage: "book") { LiveText.setPreferred(false, book.id); reading = ReaderTarget(url: url) } }
        } label: {
            Label(url == nil && !useLive ? "Add ebook" : "Read along", systemImage: url == nil && !useLive ? "book.closed" : "book")
        } primaryAction: {
            if useLive { live = true } else if let url { reading = ReaderTarget(url: url) } else { setup = true }
        }
        .buttonStyle(.borderless)
        .sheet(isPresented: $setup) { EbookSetup(book: book) { url in setup = false; reading = ReaderTarget(url: url) } }
        .fullScreenCover(item: $reading) { ReaderView(book: book, url: $0.url) }
        .fullScreenCover(isPresented: $live) { LiveTextView(book: book, locale: Hearing.locale(for: BookLanguage.normalize(book.language) ?? store.languages[book.id])) }
    }
}

// Link an EPUB to a book: from the server that has the book, or from a file on this device.
struct EbookSetup: View {
    let book: Item
    let opened: (URL) -> Void
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var working = false
    @State private var error: String?
    @State private var found: [EbookCandidate] = []
    @State private var searching = false
    @State private var searched = false
    @State private var showLive = false
    private var locale: Locale { Hearing.locale(for: BookLanguage.normalize(book.language) ?? store.languages[book.id]) }
    private let library = EbookLibrary.shared
    private let servers = OPDSServers.shared

    var body: some View {
        NavigationStack {
            Form {
                if let url = library.url(for: book.id) {
                    Section { Button("Read along", systemImage: "book") { LiveText.setPreferred(false, book.id); opened(url) } }
                }
                Section {
                    if store.server.ebookURL(book) != nil {
                        Button { Task { await fetch() } } label: { Label("Get it from \(store.server.kind.name)", systemImage: "arrow.down.circle") }
                            .disabled(working)
                    }
                    Button { importing = true } label: { Label("Choose a file from Files", systemImage: "folder") }.disabled(working)
                    if working { HStack { ProgressView(); Text("Getting the ebook…").foregroundStyle(.secondary) } }
                } header: { Text(library.has(book.id) ? "Replace the ebook" : "Add an ebook") } footer: {
                    Text("The ebook has to be the same edition as the recording for the text to line up with the narration. A book with narration built in, like one made by Storyteller, lines up exactly, and is kept without its audio.")
                }
                Section {
                    if servers.list.isEmpty {
                        Text("Add Storyteller, Kavita or another ebook server in Settings › Ebooks to find it there.").font(.footnote).foregroundStyle(.secondary)
                    } else if searching {
                        HStack { ProgressView(); Text("Searching…").foregroundStyle(.secondary) }
                    } else if found.isEmpty {
                        Text(searched ? "Nothing close to this book on your servers." : "").foregroundStyle(.secondary)
                    }
                    ForEach(Array(found.enumerated()), id: \.element.id) { i, c in
                        Button { Task { await use(c) } } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(c.title).foregroundStyle(.primary).lineLimit(2)
                                    if i == 0 && c.score >= 0.8 { Text("Best match").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2).background(.tint.opacity(0.2), in: Capsule()) }
                                }
                                Text([c.author, c.narrated ? "READ-ALONG" : c.format.uppercased(), c.server.name].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            }
                        }.disabled(working)
                    }
                } header: { Text("On your ebook servers") }
                TranscribeSection(book: book, locale: locale, showLive: $showLive)
                if library.has(book.id) {
                    Section { Button("Remove ebook", role: .destructive) { library.remove(book.id); dismiss() } }
                }
            }
            .task { if !library.has(book.id), !servers.list.isEmpty { await search() } }
            .fullScreenCover(isPresented: $showLive) { LiveTextView(book: book, locale: locale) }
            .navigationTitle("Ebook").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $importing, allowedContentTypes: BookOpener.contentTypes) { result in
                do {
                    try library.add(from: try result.get(), for: book)
                    if let url = library.url(for: book.id) { opened(url) }
                } catch { Log.error(.reader, "Adding an ebook from a file failed: \(Log.describe(error))"); self.error = error.localizedDescription }
            }
            .alert("Couldn’t add the ebook", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: { Text(error ?? "") }
        }
    }
    private func search() async {
        searching = true
        found = await EbookFinder.search(for: book, in: servers.list)
        searching = false; searched = true
    }
    private func use(_ c: EbookCandidate) async {
        working = true
        defer { working = false }
        do {
            try await library.add(c, for: book)
            if let url = library.url(for: book.id) { opened(url) }
        } catch { Log.error(.reader, "Adding an ebook from a catalog failed: \(Log.describe(error))"); self.error = error.localizedDescription }
    }
    private func fetch() async {
        working = true
        defer { working = false }
        do {
            try await library.fetch(for: book, from: store.server)
            if let url = library.url(for: book.id) { opened(url) }
        } catch { Log.error(.reader, "Fetching the ebook from the server failed: \(Log.describe(error))"); self.error = error.localizedDescription }
    }
}

struct ReaderLaunch: Identifiable { let book: Item; let url: URL; var id: URL { url } }

// Text Talehold is part of the way through making, or has been making as you listen. Not a finished ebook yet.
enum GeneratedText {
    enum Kind { case preprocessing(Double), live }
    struct Entry: Identifiable { let book: Item; let kind: Kind; var id: String { book.id + (isLive ? "-live" : "-pre") }
        var isLive: Bool { if case .live = kind { return true }; return false } }

    private static func clean(_ id: String) -> String { id.filter { $0.isLetter || $0.isNumber || $0 == "-" } }
    // Files are named after the book with odd characters taken out, so books are matched the same way.
    @MainActor static func entries(books: [Item]) -> [Entry] {
        let prefix = clean(Scope.server + "-")
        var byName: [String: Item] = [:]
        for b in books { byName[clean(b.id)] = b }
        var out: [Entry] = []
        for live in [false, true] {
            let folder = URL.applicationSupportDirectory.appending(path: live ? "live" : "transcribing")
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
                let name = url.deletingPathExtension().lastPathComponent
                guard name.hasPrefix(prefix), let book = byName[String(name.dropFirst(prefix.count))] else { continue }
                if live { out.append(Entry(book: book, kind: .live)) }
                else if let done = Transcriber.saved(book.id) { out.append(Entry(book: book, kind: .preprocessing(done))) }
            }
        }
        return out.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
    }
}

struct EbookSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Downloads.self) private var downloads
    @State private var confirm = false
    @State private var reading: ReaderLaunch?
    @State private var refresh = 0   // nudged after deleting text, since those files aren't observed
    @AppStorage("autoEbooks") private var auto = false
    private let servers = OPDSServers.shared
    private let library = EbookLibrary.shared

    private func detail(_ id: String) -> String {
        guard let url = library.url(for: id) else { return "" }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
        let kind = url.pathExtension == "taleholdtranscript" ? "Made from the audio" : url.pathExtension.uppercased()
        return kind + " · " + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    var body: some View {
        let books = store.all(downloads)
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let linked = library.files.keys.sorted { (byID[$0]?.title ?? $0) < (byID[$1]?.title ?? $1) }
        let generated = linked.filter { library.url(for: $0)?.pathExtension == "taleholdtranscript" }
        let unfinished = GeneratedText.entries(books: books)
        let _ = refresh
        Form {
            Section {
                ForEach(servers.list) { server in
                    NavigationLink { OPDSServerEditor(server: server) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name)
                            Text((URL(string: server.address)?.host ?? server.address) + (server.kind == .storyteller ? " · Storyteller" : "")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                NavigationLink { OPDSServerEditor(server: OPDSServer()) } label: { Label("Add a server", systemImage: "plus.circle") }
                Toggle("Link ebooks automatically", isOn: $auto)
            } header: { Text("Ebook servers") } footer: {
                Text("Talehold can search Storyteller, Kavita, Calibre-Web, Komga and other OPDS servers for the ebook of a book. Storyteller’s read-along editions make the text follow the narration exactly. With automatic linking on, a close match is added when you open a book, on Wi-Fi.")
            }
            Section {
                if linked.isEmpty { Text("No ebooks yet. Add one from a book’s page.").foregroundStyle(.secondary) }
                ForEach(linked, id: \.self) { id in
                    Button {
                        if let book = byID[id], let url = library.url(for: id) { reading = ReaderLaunch(book: book, url: url) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(byID[id]?.title ?? "Book from another library").foregroundStyle(.primary)
                            Text([byID[id]?.author ?? "", detail(id)].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                    }.disabled(byID[id] == nil)
                }
                .onDelete { for i in $0 { library.remove(linked[i]) } }
            } header: {
                Text(linked.isEmpty ? "Ebooks" : "\(linked.count) \(linked.count == 1 ? "ebook" : "ebooks") · \(ByteCountFormatter.string(fromByteCount: library.size, countStyle: .file))")
            } footer: { Text("Ebooks are kept on this \(UIDevice.current.model) so you can read along offline. Swipe to delete one.") }
            if !unfinished.isEmpty {
                Section {
                    ForEach(unfinished) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.book.title)
                            Text({ () -> String in
                                switch entry.kind {
                                case .preprocessing(let done): return "Preprocessing, \(Int(done * 100))% done"
                                case .live: return "Live text written as you listened"
                                }
                            }()).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { for i in $0 {
                        let e = unfinished[i]
                        if e.isLive { LiveText.shared.clear(e.book) } else { Transcriber.shared.abandon(e.book.id) }
                        refresh += 1
                    } }
                } header: { Text("Text in progress") } footer: { Text("Text Talehold has started writing out from the audio. Swipe to delete it. To carry on, open the book’s ebook setup.") }
            }
            if !linked.isEmpty {
                Section {
                    if !generated.isEmpty { Button("Delete text made from audio (\(generated.count))", role: .destructive) { generated.forEach { library.remove($0) }; refresh += 1 } }
                    Button("Remove all ebooks", role: .destructive) { confirm = true }
                }
            }
        }
        .navigationTitle("Ebooks").navigationBarTitleDisplayMode(.inline)
        .toolbar { if !linked.isEmpty || !unfinished.isEmpty { EditButton() } }
        .fullScreenCover(item: $reading) { ReaderView(book: $0.book, url: $0.url) }
        .confirmationDialog("Remove all ebooks", isPresented: $confirm, titleVisibility: .visible) {
            Button("Remove all ebooks", role: .destructive) { library.removeAll() }
        } message: { Text("Your audiobooks aren’t affected.") }
    }
}
