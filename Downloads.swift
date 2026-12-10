import SwiftUI

struct SavedBook: Codable { let book: Item; let tracks: [Item]; var quality: Int? }   // quality: kbps, nil or 0 = original file
struct Failure: Identifiable { let book: Item; let tracks: [Item]; let message: String; var id: String { book.id } }

@MainActor @Observable final class Downloads {
    var saved: [String: SavedBook] = [:]
    var progress: [String: Double] = [:]
    var error: String?
    var active: [String: Item] = [:]     // downloads in progress
    var failed: [String: Failure] = [:]  // downloads that stopped
    private var jobs: [String: Task<Void, Never>] = [:]
    static weak var current: Downloads?   // lets the player find saved track lists

    nonisolated static var store: URL { URL.applicationSupportDirectory.appending(path: "Books") }   // every server
    nonisolated static var root: URL { Scope.server.isEmpty ? store : store.appending(path: "servers/\(Scope.server)") }
    nonisolated static func folder(_ id: String) -> URL { root.appending(path: id) }
    nonisolated static func cover(_ id: String) -> URL { folder(id).appending(path: "cover.jpg") }
    nonisolated static func file(_ book: String, _ track: Item) -> URL {
        let ext = ((track.Media?.first?.Part.first?.key ?? "") as NSString).pathExtension
        return folder(book).appending(path: "\(track.id).\(ext.isEmpty ? "mp3" : ext)")
    }
    // A smaller copy converted by the server.
    nonisolated static func small(_ book: String, _ track: Item) -> URL { folder(book).appending(path: "\(track.id).small.mp3") }
    // The downloaded file for a track, whichever version is on the phone.
    nonisolated static func local(_ book: String, _ track: Item) -> URL? {
        [file(book, track), small(book, track)].first { FileManager.default.fileExists(atPath: $0.path) }
    }
    init() {
        load()
        Downloads.current = self
        NotificationCenter.default.addObserver(forName: .bookFinished, object: nil, queue: .main) { [weak self] note in
            guard let id = note.object as? String else { return }
            MainActor.assumeIsolated {
                if Prefs.d.bool(forKey: "removeFinished"), self?.saved[id] != nil { self?.remove(id) }
            }
        }
    }
    func start(_ book: Item, tracks: [Item], plex: Plex) {
        guard jobs[book.id] == nil, !tracks.isEmpty else { return }
        progress[book.id] = 0; error = nil; active[book.id] = book; failed[book.id] = nil
        let kbps = Prefs.d.integer(forKey: "downloadQuality")   // 0 = original file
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
                    let target = kbps > 0 ? Self.small(book.id, t) : Self.file(book.id, t)
                    let start = before
                    if Self.local(book.id, t) == nil {   // either version already here counts
                        guard let key = t.Media?.first?.Part.first?.key else { throw URLError(.fileDoesNotExist) }
                        // A converted file's size isn't known in advance, so estimate it for the progress bar.
                        let estimate = kbps > 0 ? Int64(Double(t.duration ?? 0) / 1000 * Double(kbps) * 125) : 0
                        if kbps > 0 { try await plex.prepareSmallCopy(t, kbps: kbps) }
                        try await Fetcher.shared.download({
                            var request = URLRequest(url: kbps > 0 ? plex.smallCopy(t, kbps: kbps) : plex.media(key))
                            request.allowsExpensiveNetworkAccess = Prefs.d.bool(forKey: "cellDownloads")
                            request.setValue(plex.clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
                            request.setValue("Shelf", forHTTPHeaderField: "X-Plex-Product")
                            return request
                        }, to: target, estimate: estimate, beforeRetry: { attempt in
                            if attempt >= 2 { try? await plex.reconnect() }
                            if kbps > 0 { try? await plex.prepareSmallCopy(t, kbps: kbps) }
                        }) { fraction in
                            Task { @MainActor in self.progress[book.id] = (start + fraction * lengths[i]) / total }
                        }
                    }
                    before += lengths[i]
                    progress[book.id] = before / total
                }
                if let art = plex.art(book) { try? await fetch(art, to: Self.cover(book.id)) }
                try Task.checkCancellation()
                saved[book.id] = SavedBook(book: book, tracks: tracks, quality: kbps)
                persist()
            } catch {
                if !Task.isCancelled {
                    var message = Self.explain(error)
                    if kbps > 0, error is PlexError || error is TitleError { message += " You can switch to Original in Settings › Downloads." }
                    failed[book.id] = Failure(book: book, tracks: tracks, message: message)
                    self.error = "Download stopped: \(message)"
                }
            }
            progress[book.id] = nil; jobs[book.id] = nil; active[book.id] = nil
            if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
    static func explain(_ e: Error) -> String {
        if let p = e as? PlexError { return p.status == 401 || p.status == 403 ? "Plex refused access (\(p.status))." : "Plex returned error \(p.status)." }
        switch (e as? URLError)?.code {
        case .timedOut: return "The server stopped responding. Partial files are kept, so retry continues."
        case .networkConnectionLost, .notConnectedToInternet: return "The connection dropped. Retry continues where it stopped."
        case .cannotConnectToHost, .cannotFindHost: return "Couldn’t reach your server."
        default: return e.localizedDescription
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
            saved[id] = SavedBook(book: fresh, tracks: old.tracks, quality: old.quality)
            if let art = plex.art(fresh) { Task { try? await fetch(art, to: Self.cover(id)) } }
        }
        persist()
    }
    func remove(_ id: String) {
        jobs[id]?.cancel(); failed[id] = nil
        try? FileManager.default.removeItem(at: Self.folder(id))
        saved[id] = nil; persist()
    }
    // Reads the downloads of the current server (after switching servers too).
    func load() {
        saved = (try? Data(contentsOf: Self.root.appending(path: "index.json")))
            .flatMap { try? JSONDecoder().decode([String: SavedBook].self, from: $0) } ?? [:]
        progress = [:]; active = [:]; failed = [:]
    }
    // Stops every download in progress; their partial files are kept for a retry.
    func stopAll() { jobs.values.forEach { $0.cancel() }; jobs = [:]; progress = [:]; active = [:] }
    func removeAll() { Set(saved.keys).union(jobs.keys).forEach { remove($0) } }
    private func persist() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: Self.root.appending(path: "index.json"), options: .atomic)
    }
}

// Resumable downloads. A background session can't reach servers on your local network,
// so this uses a normal session, and continues partial files with HTTP Range requests.
final class Fetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = Fetcher()
    private final class Job {
        let part: URL; let dest: URL; let progress: (Double) -> Void; let done: CheckedContinuation<Void, Error>
        var handle: FileHandle?; var offset: Int64; var total: Int64 = 0; var failure: Error?; var complete = false; var reported = -1.0
        var estimate: Int64 = 0   // used for progress only when the server doesn't send a size
        init(_ p: URL, _ d: URL, _ o: Int64, _ pr: @escaping (Double) -> Void, _ c: CheckedContinuation<Void, Error>) { part = p; dest = d; offset = o; progress = pr; done = c }
    }
    private var jobs: [Int: Job] = [:]
    private let lock = NSLock()
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30   // no data for 30 s counts as a failure, which resumes below
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    // Tries up to four times, continuing the partial file each time.
    func download(_ make: @MainActor () -> URLRequest, to dest: URL, estimate: Int64 = 0, beforeRetry: @MainActor (Int) async -> Void, progress: @escaping (Double) -> Void) async throws {
        let part = dest.appendingPathExtension("part")
        var last: Error = URLError(.unknown)
        for attempt in 0..<4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(Double(attempt) * 2)); await beforeRetry(attempt) }
            do { try await once(await make(), dest, part, estimate, progress); return }
            catch {
                if (error as? URLError)?.code == .cancelled || Task.isCancelled { throw error }
                if let e = error as? PlexError, [401, 403, 404].contains(e.status) { throw error }
                last = error
            }
        }
        throw last
    }
    private func once(_ request: URLRequest, _ dest: URL, _ part: URL, _ estimate: Int64, _ progress: @escaping (Double) -> Void) async throws {
        var request = request
        let have = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0
        if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let task = session.dataTask(with: request)
                task.taskDescription = part.path
                let job = Job(part, dest, have, progress, cont)
                job.estimate = estimate
                lock.lock(); jobs[task.taskIdentifier] = job; lock.unlock()
                task.resume()
            }
        } onCancel: {
            session.getAllTasks { $0.filter { $0.taskDescription == part.path }.forEach { $0.cancel() } }
        }
    }
    private func job(_ t: URLSessionTask) -> Job? { lock.lock(); defer { lock.unlock() }; return jobs[t.taskIdentifier] }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let job = job(dataTask), let http = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        let range = (http.value(forHTTPHeaderField: "Content-Range") ?? "")   // "bytes 100-999/1000" or "bytes */1000"
        let total = Int64(range.split(separator: "/").last ?? "") ?? 0
        switch http.statusCode {
        case 206:   // the server is continuing where we stopped
            job.total = total
            let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "") ?? job.offset
            job.offset = min(start, job.offset)
        case 200:   // the server ignored the range, so start the file again
            job.offset = 0; job.total = http.expectedContentLength
        case 416:   // asked for bytes past the end: the file may already be whole
            if total > 0 && total == job.offset { job.complete = true } else { try? FileManager.default.removeItem(at: job.part); job.failure = URLError(.resourceUnavailable) }
            return completionHandler(.cancel)
        default:
            job.failure = PlexError(status: http.statusCode); return completionHandler(.cancel)
        }
        do {
            if !FileManager.default.fileExists(atPath: job.part.path) { FileManager.default.createFile(atPath: job.part.path, contents: nil) }
            let h = try FileHandle(forWritingTo: job.part)
            try h.truncate(atOffset: UInt64(job.offset))
            try h.seekToEnd()
            job.handle = h
            completionHandler(.allow)
        } catch { job.failure = error; completionHandler(.cancel) }
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let job = job(dataTask) else { return }
        do { try job.handle?.write(contentsOf: data) } catch { job.failure = error; dataTask.cancel(); return }
        job.offset += Int64(data.count)
        if job.total > 0 || job.estimate > 0 {
            let f = job.total > 0 ? Double(job.offset) / Double(job.total) : min(Double(job.offset) / Double(job.estimate), 0.99)
            if f - job.reported >= 0.005 || f >= 1 { job.reported = f; job.progress(f) }
        }
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let job = jobs.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let job else { return }
        try? job.handle?.close()
        if job.failure == nil && !job.complete {
            if let error { return job.done.resume(throwing: error) }
            if job.total > 0 && job.offset != job.total { return job.done.resume(throwing: URLError(.networkConnectionLost)) }
        }
        if let f = job.failure { return job.done.resume(throwing: f) }
        do {
            try? FileManager.default.removeItem(at: job.dest)
            try FileManager.default.moveItem(at: job.part, to: job.dest)
            job.done.resume()
        } catch { job.done.resume(throwing: error) }
    }
}

extension Notification.Name { static let bookFinished = Notification.Name("bookFinished") }
