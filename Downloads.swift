import SwiftUI

struct SavedBook: Codable { let book: Item; let tracks: [Item] }

@MainActor @Observable final class Downloads {
    var saved: [String: SavedBook] = [:]
    var progress: [String: Double] = [:]
    var error: String?
    private var jobs: [String: Task<Void, Never>] = [:]

    nonisolated static var root: URL { URL.applicationSupportDirectory.appending(path: "Books") }
    nonisolated static func folder(_ id: String) -> URL { root.appending(path: id) }
    nonisolated static func cover(_ id: String) -> URL { folder(id).appending(path: "cover.jpg") }
    nonisolated static func file(_ book: String, _ track: Item) -> URL {
        let ext = ((track.Media?.first?.Part.first?.key ?? "") as NSString).pathExtension
        return folder(book).appending(path: "\(track.id).\(ext.isEmpty ? "mp3" : ext)")
    }
    init() {
        if let d = try? Data(contentsOf: Self.root.appending(path: "index.json")) {
            saved = (try? JSONDecoder().decode([String: SavedBook].self, from: d)) ?? [:]
        }
    }
    func start(_ book: Item, tracks: [Item], plex: Plex) {
        guard jobs[book.id] == nil, !tracks.isEmpty else { return }
        progress[book.id] = 0; error = nil
        UIApplication.shared.isIdleTimerDisabled = true
        jobs[book.id] = Task {
            do {
                var dir = Self.folder(book.id)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try dir.setResourceValues(values)
                for (i, t) in tracks.enumerated() {
                    let target = Self.file(book.id, t)
                    if !FileManager.default.fileExists(atPath: target.path) {
                        guard let key = t.Media?.first?.Part.first?.key else { throw URLError(.fileDoesNotExist) }
                        try await fetch(plex.media(key), to: target)
                    }
                    progress[book.id] = Double(i + 1) / Double(tracks.count)
                }
                if let art = plex.art(book) { try? await fetch(art, to: Self.cover(book.id)) }
                try Task.checkCancellation()
                saved[book.id] = SavedBook(book: book, tracks: tracks)
                persist()
            } catch {
                if !Task.isCancelled { self.error = "Download stopped. Tap Download to continue. Mobile data downloads can be allowed in Settings." }
            }
            progress[book.id] = nil; jobs[book.id] = nil
            if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
    private func fetch(_ from: URL, to: URL) async throws {
        var request = URLRequest(url: from)
        request.allowsExpensiveNetworkAccess = Prefs.d.bool(forKey: "cellDownloads")
        let (temp, response) = try await URLSession.shared.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: to)
        try FileManager.default.moveItem(at: temp, to: to)
    }
    func update(_ books: [String: Item], plex: Plex) {
        for (id, old) in saved {
            guard let fresh = books[id], fresh.title != old.book.title || fresh.thumb != old.book.thumb else { continue }
            saved[id] = SavedBook(book: fresh, tracks: old.tracks)
            if let art = plex.art(fresh) { Task { try? await fetch(art, to: Self.cover(id)) } }
        }
        persist()
    }
    func remove(_ id: String) {
        jobs[id]?.cancel()
        try? FileManager.default.removeItem(at: Self.folder(id))
        saved[id] = nil; persist()
    }
    func removeAll() { Set(saved.keys).union(jobs.keys).forEach { remove($0) } }
    private func persist() {
        try? JSONEncoder().encode(saved).write(to: Self.root.appending(path: "index.json"), options: .atomic)
    }
}
