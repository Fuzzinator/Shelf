import AVFoundation

struct Chapter: Codable, Hashable { var title: String; var start: Double }   // seconds into its file

// The stretch of the current file being listened to: a chapter inside it, or the whole file if it has none.
struct ChapterSpan { var title: String; var start, end: Double; var number: Int }

// Where each book's chapters are, by track. Kept on the phone so they work offline,
// and for smaller downloads, which lose the chapters in conversion.
@MainActor enum ChapterStore {
    private static func file(_ book: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "chapters/" + (Scope.server + "-" + book).filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".json")
    }
    static func load(_ book: String) -> [String: [Chapter]] {
        (try? Data(contentsOf: file(book))).flatMap { try? JSONDecoder().decode([String: [Chapter]].self, from: $0) } ?? [:]
    }
    private static func save(_ chapters: [String: [Chapter]], to url: URL) {
        guard !chapters.isEmpty else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(chapters).write(to: url, options: .atomic)
    }
    // Fills in what isn't known yet. `network`: whether it's OK to read from the server.
    @discardableResult static func fetch(_ book: Item, tracks: [Item], server: any BookServer, network: Bool) async -> [String: [Chapter]] {
        let url = file(book.id)   // the library could be switched while this runs
        var found = load(book.id)
        if network, tracks.contains(where: { found[$0.id] == nil }),
           let served = try? await server.chapters(book, tracks: tracks) {
            found.merge(served) { _, new in new }
        }
        for track in tracks where found[track.id] == nil {
            // Opening every file of a 100-part MP3 book to look would be slow and pointless.
            let ext = ((track.Media?.first?.Part.first?.key ?? "") as NSString).pathExtension.lowercased()
            guard tracks.count <= 3 || ["m4b", "m4a", "mp4"].contains(ext) else { continue }
            let local = Downloads.file(book.id, track)
            let source = FileManager.default.fileExists(atPath: local.path) ? local : (network ? server.streamURL(track, kbps: 0) : nil)
            if let source, let list = await read(source) { found[track.id] = list }
        }
        save(found, to: url)
        return found
    }
    // nil: couldn't read the file, so try again another time. Empty: it has no chapters.
    private static func read(_ url: URL) async -> [Chapter]? {
        let asset = AVURLAsset(url: url)
        do {
            let locales = try await asset.load(.availableChapterLocales)
            if locales.isEmpty { return [] }
            let groups = try await asset.loadChapterMetadataGroups(
                bestMatchingPreferredLanguages: Locale.preferredLanguages + locales.map { $0.identifier(.bcp47) })
            var chapters: [Chapter] = []
            for group in groups {
                var title: String?
                if let item = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first {
                    title = try? await item.load(.stringValue)
                }
                let start = group.timeRange.start.seconds
                if start.isFinite { chapters.append(Chapter(title: title ?? "", start: start)) }
            }
            return chapters.sorted { $0.start < $1.start }
        } catch { return nil }
    }
}

extension Player {
    // The chapters of the current file. Fewer than two means the file is the chapter.
    var fileChapters: [Chapter] {
        guard tracks.indices.contains(index), let list = chapters[tracks[index].id], list.count > 1 else { return [] }
        return list
    }
    var span: ChapterSpan {
        let list = fileChapters
        if !list.isEmpty {
            // A little slack, since seeking can land just short of where it was aimed.
            let i = list.lastIndex { $0.start <= time + 0.75 } ?? 0
            let start = i == 0 ? 0 : list[i].start
            let end = i + 1 < list.count ? list[i + 1].start : max(length, start)
            return ChapterSpan(title: list[i].title.isEmpty ? "Chapter \(i + 1)" : list[i].title, start: start, end: end, number: i)
        }
        guard tracks.indices.contains(index) else { return ChapterSpan(title: "", start: 0, end: length, number: 0) }
        let track = tracks[index]
        return ChapterSpan(title: book?.folder == nil ? track.label(index + 1) : track.title, start: 0, end: length, number: 0)
    }
    func nextChapter() {
        remember()
        let list = fileChapters, i = span.number
        if i + 1 < list.count { seek(list[i + 1].start) } else { load(index + 1) }
    }
    // Back to the start of this chapter, or to the one before if you're already there.
    func previousChapter() {
        remember()
        let current = span, list = fileChapters
        if time - current.start > 3 { seek(current.start) }
        else if current.number > 0 { seek(list[current.number - 1].start) }
        else if index > 0 {
            load(index - 1)
            if let last = fileChapters.last { seek(last.start) }
        } else { seek(0) }
    }
    // Plays from a spot picked in a chapter list.
    func jump(to track: Int, at seconds: Double) {
        remember()
        if track == index { paused = false; seek(seconds) } else { load(track, at: seconds) }
        if !playing { resume() }
    }
}
