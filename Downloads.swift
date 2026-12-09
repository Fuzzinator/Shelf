import SwiftUI

struct SavedBook: Codable { let book: Item; let tracks: [Item] }
struct Failure: Identifiable { let book: Item; let tracks: [Item]; let message: String; var id: String { book.id } }

@MainActor @Observable final class Downloads {
    var saved: [String: SavedBook] = [:]
    var progress: [String: Double] = [:]
    var error: String?
    var active: [String: Item] = [:]     // downloads in progress
    var failed: [String: Failure] = [:]  // downloads that stopped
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
        progress[book.id] = 0; error = nil; active[book.id] = book; failed[book.id] = nil
        UIApplication.shared.isIdleTimerDisabled = true
        jobs[book.id] = Task {
            do {
                var dir = Self.folder(book.id)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try dir.setResourceValues(values)
                // Progress is weighted by each file's length, so one huge file still moves the bar.
                let lengths = tracks.map { Double($0.duration ?? 1) }
                let total = max(lengths.reduce(0, +), 1)
                var before = 0.0
                for (i, t) in tracks.enumerated() {
                    let target = Self.file(book.id, t)
                    let start = before
                    if !FileManager.default.fileExists(atPath: target.path) {
                        guard let key = t.Media?.first?.Part.first?.key else { throw URLError(.fileDoesNotExist) }
                        var request = URLRequest(url: plex.media(key))
                        request.allowsExpensiveNetworkAccess = Prefs.d.bool(forKey: "cellDownloads")
                        try await Fetcher.shared.download(request, to: target) { fraction in
                            Task { @MainActor in self.progress[book.id] = (start + fraction * lengths[i]) / total }
                        }
                    }
                    before += lengths[i]
                    progress[book.id] = before / total
                }
                if let art = plex.art(book) { try? await fetch(art, to: Self.cover(book.id)) }
                try Task.checkCancellation()
                saved[book.id] = SavedBook(book: book, tracks: tracks)
                persist()
            } catch {
                if !Task.isCancelled {
                    failed[book.id] = Failure(book: book, tracks: tracks, message: error.localizedDescription)
                    self.error = "Download stopped: \(error.localizedDescription) Tap Download to try again. Downloads on mobile data can be allowed in Settings."
                }
            }
            progress[book.id] = nil; jobs[book.id] = nil; active[book.id] = nil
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
        jobs[id]?.cancel(); failed[id] = nil
        try? FileManager.default.removeItem(at: Self.folder(id))
        saved[id] = nil; persist()
    }
    func removeAll() { Set(saved.keys).union(jobs.keys).forEach { remove($0) } }
    private func persist() {
        try? JSONEncoder().encode(saved).write(to: Self.root.appending(path: "index.json"), options: .atomic)
    }
}

// Downloads through a background session, so big files report their progress
// and keep going when you leave the app.
final class Fetcher: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = Fetcher()
    private final class Job {
        let dest: URL; let progress: (Double) -> Void; let done: CheckedContinuation<Void, Error>; var failure: Error?
        init(_ d: URL, _ p: @escaping (Double) -> Void, _ c: CheckedContinuation<Void, Error>) { dest = d; progress = p; done = c }
    }
    private var jobs: [Int: Job] = [:]
    private let lock = NSLock()
    private var session: URLSession!

    override init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: "shelf.downloads")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }
    func download(_ request: URLRequest, to dest: URL, progress: @escaping (Double) -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = session.downloadTask(with: request)
                task.taskDescription = dest.path
                lock.lock(); jobs[task.taskIdentifier] = Job(dest, progress, cont); lock.unlock()
                task.resume()
            }
        } onCancel: {
            session.getAllTasks { $0.filter { $0.taskDescription == dest.path }.forEach { $0.cancel() } }
        }
    }
    private func job(_ task: URLSessionTask) -> Job? { lock.lock(); defer { lock.unlock() }; return jobs[task.taskIdentifier] }

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { job(downloadTask)?.progress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let job = job(downloadTask) else { return }
        if let code = (downloadTask.response as? HTTPURLResponse)?.statusCode, code != 200 { job.failure = PlexError(status: code); return }
        do {   // the file must be moved before this method returns
            try? FileManager.default.removeItem(at: job.dest)
            try FileManager.default.moveItem(at: location, to: job.dest)
        } catch { job.failure = error }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let job = jobs.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let job else { return }
        if let e = error ?? job.failure { job.done.resume(throwing: e) } else { job.done.resume() }
    }
}
