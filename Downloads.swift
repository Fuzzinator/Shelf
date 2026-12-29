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
    // Downloads still to finish, kept on disk so they carry on after Talehold is closed or the phone restarts.
    private struct Pending: Codable { let book: Item; let tracks: [Item]; let kbps: Int }
    private var pending: [String: Pending] = [:]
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
        _ = Fetcher.shared   // picks up downloads iOS kept going while Talehold was closed
        NotificationCenter.default.addObserver(forName: .bookFinished, object: nil, queue: .main) { [weak self] note in
            guard let id = note.object as? String else { return }
            MainActor.assumeIsolated {
                if Prefs.d.bool(forKey: "removeFinished"), self?.saved[id] != nil { self?.remove(id) }
            }
        }
    }
    // kbps: the quality to download at, for picking up an earlier download; otherwise the setting.
    func start(_ book: Item, tracks: [Item], server: any BookServer, kbps: Int? = nil) {
        guard jobs[book.id] == nil, !tracks.isEmpty else { return }
        if Mode.offline { error = "Offline mode is on. Turn it off in Settings to download."; return }
        // Make sure there's room first, clearing finished books if that's turned on. A book already partly
        // downloaded only needs the rest.
        // 0 = original file, which is all some servers offer.
        let kbps = server.canShrink(book.id) ? kbps ?? Prefs.d.integer(forKey: "downloadQuality") : 0
        let need = max(Self.expectedBytes(tracks, kbps: kbps) - Self.bytes(book.id), 0)
        trimIfLow(Services.player, extra: need)
        if need > 0, Self.freeBytes < need + 300_000_000 {
            error = "There isn’t enough space on this iPhone for “\(book.title)”. It needs about \(need.formatted(.byteCount(style: .file))) and \(Self.freeBytes.formatted(.byteCount(style: .file))) is free. Remove some downloads in Settings › Downloads › Storage."
            return
        }
        let quality = kbps == 0 ? "original" : "\(kbps) kbps"
        let link = Net.shared.expensive ? "mobile data" : "Wi‑Fi or wired"
        Log.info(.download, "Download started: book \(book.id), \(tracks.count) files, \(quality), \(link), \(Self.freeBytes.formatted(.byteCount(style: .file))) free")
        progress[book.id] = 0; error = nil; active[book.id] = book; failed[book.id] = nil
        pending[book.id] = Pending(book: book, tracks: tracks, kbps: kbps); persistPending()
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
                        // A converted file's size isn't known in advance, so estimate it for the progress bar.
                        let estimate = kbps > 0 ? Int64(Double(t.duration ?? 0) / 1000 * Double(kbps) * 125) : 0
                        try await server.prepareDownload(t, kbps: kbps)
                        try await Fetcher.shared.download({
                            var request = try server.downloadRequest(t, kbps: kbps)
                            request.allowsExpensiveNetworkAccess = Prefs.d.bool(forKey: "cellDownloads") && !Mode.lowData
                            return request
                        }, to: target, estimate: estimate, beforeRetry: { attempt in
                            if attempt >= 2 { try? await server.reconnect() }
                            try? await server.prepareDownload(t, kbps: kbps)
                        }) { fraction in
                            Task { @MainActor in self.progress[book.id] = (start + fraction * lengths[i]) / total }
                        }
                    }
                    before += lengths[i]
                    progress[book.id] = before / total
                }
                if let art = server.artURL(book) { try? await fetch(art, to: Self.cover(book.id)) }
                try Task.checkCancellation()
                saved[book.id] = SavedBook(book: book, tracks: tracks, quality: kbps)
                Log.info(.download, "Download finished: book \(book.id)")
                persist()
                pending[book.id] = nil; persistPending()
                // Get the chapters now, so they're there offline.
                Task { await ChapterStore.fetch(book, tracks: tracks, server: server, network: true) }
            } catch {
                if !Task.isCancelled {
                    Log.error(.download, "Download failed: book \(book.id): \(Log.describe(error))")
                    pending[book.id] = nil; persistPending()
                    var message = Self.explain(error)
                    if kbps > 0, error is ServerError || error is TitleError { message += " You can switch to Original in Settings › Downloads." }
                    failed[book.id] = Failure(book: book, tracks: tracks, message: message)
                    self.error = "Download stopped: \(message)"
                }
            }
            progress[book.id] = nil; jobs[book.id] = nil; active[book.id] = nil
            if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
    static func explain(_ e: Error) -> String {
        if let p = e as? ServerError { return p.status == 401 || p.status == 403 ? "Your server refused access (\(p.status))." : "Your server returned error \(p.status)." }
        switch (e as? URLError)?.code {
        case .timedOut: return "The server stopped responding. Partial files are kept, so retry continues."
        case .networkConnectionLost, .notConnectedToInternet: return "The connection dropped. Retry continues where it stopped."
        case .cannotConnectToHost, .cannotFindHost: return "Couldn’t reach your server."
        default: return e.localizedDescription
        }
    }
    private func fetch(_ from: URL, to: URL) async throws {
        var request = URLRequest(url: from)
        request.allowsExpensiveNetworkAccess = Prefs.d.bool(forKey: "cellDownloads") && !Mode.lowData
        let (temp, response) = try await URLSession.shared.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        try? FileManager.default.removeItem(at: to)
        try FileManager.default.moveItem(at: temp, to: to)
    }
    func update(_ books: [String: Item], server: any BookServer) {
        for (id, old) in saved {
            guard let fresh = books[id], fresh.title != old.book.title || fresh.thumb != old.book.thumb else { continue }
            saved[id] = SavedBook(book: fresh, tracks: old.tracks, quality: old.quality)
            if !Mode.lowData, let art = server.artURL(fresh) { Task { try? await fetch(art, to: Self.cover(id)) } }
        }
        persist()
    }
    func remove(_ id: String) {
        jobs[id]?.cancel(); failed[id] = nil
        pending[id] = nil; persistPending()
        try? FileManager.default.removeItem(at: Self.folder(id))
        saved[id] = nil; persist()
    }
    // Reads the downloads of the current server (after switching servers too).
    func load() {
        saved = (try? Data(contentsOf: Self.root.appending(path: "index.json")))
            .flatMap { try? JSONDecoder().decode([String: SavedBook].self, from: $0) } ?? [:]
        pending = (try? Data(contentsOf: Self.root.appending(path: "queue.json")))
            .flatMap { try? JSONDecoder().decode([String: Pending].self, from: $0) } ?? [:]
        progress = [:]; active = [:]; failed = [:]
    }
    // Carries on downloads that hadn't finished when Talehold was last closed.
    func resume(server: any BookServer) {
        for p in pending.values where saved[p.book.id] == nil { start(p.book, tracks: p.tracks, server: server, kbps: p.kbps) }
    }
    private func persistPending() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(pending).write(to: Self.root.appending(path: "queue.json"), options: .atomic)
    }
    // Stops every download in progress; their partial files are kept for a retry.
    func stopAll() { jobs.values.forEach { $0.cancel() }; jobs = [:]; progress = [:]; active = [:] }
    func removeAll() { Set(saved.keys).union(jobs.keys).forEach { remove($0) } }
    private func persist() {
        try? FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: Self.root.appending(path: "index.json"), options: .atomic)
    }
}

// Resumable downloads that keep going after you leave Talehold.
// While Talehold is open, files come through a normal session: it reaches servers on your local network
// reliably and continues partial files with HTTP Range requests. When you leave the app, each download in
// progress moves to a background session, which iOS keeps running while Talehold is suspended, and which wakes
// Talehold when a file is done so it can start the next one. If the background session can't reach the server
// (this happens on some local networks), that file waits and carries on the next time Talehold is open.
final class Fetcher: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = Fetcher()
    private struct Handoff: Error {}        // moved to the background session
    private struct Unreachable: Error {}    // the background session couldn't get through

    private final class Job {
        let part: URL; let dest: URL; let progress: (Double) -> Void; let done: CheckedContinuation<Void, Error>
        var handle: FileHandle?; var offset: Int64; var total: Int64 = 0; var failure: Error?; var complete = false; var reported = -1.0
        var estimate: Int64 = 0   // used for progress only when the server doesn't send a size
        var handoff = false
        init(_ p: URL, _ d: URL, _ o: Int64, _ pr: @escaping (Double) -> Void, _ c: CheckedContinuation<Void, Error>) { part = p; dest = d; offset = o; progress = pr; done = c }
    }
    // What a background download needs to finish on its own, even after Talehold was closed: kept in the task.
    // Paths are relative to Application Support, which can move when the app is updated.
    private struct Info: Codable { let dest, part: String; let estimate: Int64 }
    private final class Waiter {
        let progress: (Double) -> Void; let done: CheckedContinuation<Void, Error>; var reported = -1.0
        init(_ p: @escaping (Double) -> Void, _ d: CheckedContinuation<Void, Error>) { progress = p; done = d }
    }
    private var jobs: [Int: Job] = [:]               // foreground downloads, by task
    private var waiters: [String: Waiter] = [:]       // background downloads Talehold is waiting on, by destination
    private var failures: [Int: Error] = [:]         // background downloads whose file couldn't be put in place
    private var resumeOnForeground: [CheckedContinuation<Void, Never>] = []
    private var inBackground = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    var systemCompletion: (() -> Void)?              // from iOS, called once background events are handled
    private let lock = NSLock()

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30   // no data for 30 s counts as a failure, which resumes below
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    private lazy var background: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "talehold.downloads")
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
        inBackground = MainActor.assumeIsolated { UIApplication.shared.applicationState == .background }
        let center = NotificationCenter.default
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.enteredBackground() }
        }
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.enteringForeground()
        }
        _ = background   // reconnects to downloads that kept going while Talehold was closed
    }

    private static let base = URL.applicationSupportDirectory.path
    private static func relative(_ u: URL) -> String { u.path.hasPrefix(base) ? "~" + u.path.dropFirst(base.count) : u.path }
    private static func absolute(_ p: String) -> URL { URL(fileURLWithPath: p.hasPrefix("~") ? base + p.dropFirst() : p) }
    private static func size(_ u: URL) -> Int64 { (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int64) ?? 0 }
    private func info(_ t: URLSessionTask) -> Info? { t.taskDescription.flatMap { try? JSONDecoder().decode(Info.self, from: Data($0.utf8)) } }
    private var isBackground: Bool { lock.lock(); defer { lock.unlock() }; return inBackground }

    // MARK: Moving between the app and the background

    @MainActor private func enteredBackground() {
        lock.lock(); inBackground = true; let running = !jobs.isEmpty; lock.unlock()
        guard running else { return }
        // A little time to hand the downloads over before iOS suspends Talehold.
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Continue downloads") { [weak self] in self?.endBackgroundTask() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.endBackgroundTask() }
        session.getAllTasks { tasks in
            for t in tasks { if let job = self.job(t) { job.handoff = true; t.cancel() } }
        }
    }
    private func endBackgroundTask() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.backgroundTask != .invalid else { return }
                UIApplication.shared.endBackgroundTask(self.backgroundTask)
                self.backgroundTask = .invalid
            }
        }
    }
    private func enteringForeground() {
        lock.lock(); inBackground = false; let waiting = resumeOnForeground; resumeOnForeground = []; lock.unlock()
        waiting.forEach { $0.resume() }
    }
    private func waitForForeground() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if inBackground { resumeOnForeground.append(c); lock.unlock() } else { lock.unlock(); c.resume() }
        }
    }

    // MARK: Downloading

    // Tries up to four times, continuing the partial file each time. Moving to the background session, or
    // waiting for Talehold to be opened again, doesn't use up a try.
    func download(_ make: @MainActor () throws -> URLRequest, to dest: URL, estimate: Int64 = 0, beforeRetry: @MainActor (Int) async -> Void, progress: @escaping (Double) -> Void) async throws {
        let part = dest.appendingPathExtension("part")
        var last: Error = URLError(.unknown)
        var attempt = 0
        var refresh = false   // set the request up again, as after a retry (a smaller copy needs a fresh start)
        while attempt < 4 {
            if attempt > 0 { try await Task.sleep(for: .seconds(Double(attempt) * 2)); await beforeRetry(attempt) }
            else if refresh { await beforeRetry(1) }
            refresh = false
            do {
                if isBackground { try await later(try await make(), dest, part, estimate, progress) }
                else { try await once(try await make(), dest, part, estimate, progress) }
                return
            } catch is Handoff {
                Log.debug(.download, "Download handed to the background session")
                refresh = true
            } catch is Unreachable {
                Log.info(.download, "Background download couldn’t reach the server; waiting for Talehold to open")
                await waitForForeground()
                try Task.checkCancellation()
                refresh = true
            } catch {
                if (error as? URLError)?.code == .cancelled || Task.isCancelled { throw error }
                if let e = error as? ServerError, [401, 403, 404].contains(e.status) { throw error }
                last = error
                attempt += 1
                Log.warn(.download, "Download attempt \(attempt) of 4 failed: \(Log.describe(error))")
            }
        }
        throw last
    }
    private func once(_ request: URLRequest, _ dest: URL, _ part: URL, _ estimate: Int64, _ progress: @escaping (Double) -> Void) async throws {
        var request = request
        let have = Self.size(part)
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
            cancelTasks(for: dest)
        }
    }
    // The same download through the background session. If iOS is already running one for this file
    // (Talehold was closed and reopened), it waits for that one instead of starting again.
    private func later(_ request: URLRequest, _ dest: URL, _ part: URL, _ estimate: Int64, _ progress: @escaping (Double) -> Void) async throws {
        var request = request
        let have = Self.size(part)
        if have > 0 { request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range") }
        let key = Self.relative(dest)
        let running = await background.allTasks.contains { info($0)?.dest == key && $0.state == .running }
        let description = String(decoding: (try? JSONEncoder().encode(Info(dest: key, part: Self.relative(part), estimate: estimate))) ?? Data(), as: UTF8.self)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.lock(); waiters[key] = Waiter(progress, cont); lock.unlock()
                if running {
                    // It may have finished just now, before Talehold started waiting.
                    if FileManager.default.fileExists(atPath: dest.path) {
                        lock.lock(); let w = waiters.removeValue(forKey: key); lock.unlock()
                        w?.done.resume()
                    }
                } else {
                    let task = background.downloadTask(with: request)
                    task.taskDescription = description
                    task.resume()
                }
            }
        } onCancel: {
            cancelTasks(for: dest)
        }
    }
    private func cancelTasks(for dest: URL) {
        let part = dest.appendingPathExtension("part").path, key = Self.relative(dest)
        session.getAllTasks { $0.filter { $0.taskDescription == part }.forEach { $0.cancel() } }
        background.getAllTasks { $0.filter { self.info($0)?.dest == key }.forEach { $0.cancel() } }
    }
    private func job(_ t: URLSessionTask) -> Job? { lock.lock(); defer { lock.unlock() }; return jobs[t.taskIdentifier] }

    // MARK: Foreground session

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
            job.failure = ServerError(status: http.statusCode); return completionHandler(.cancel)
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
        if s === background { return finishedLater(task, error) }
        lock.lock(); let job = jobs.removeValue(forKey: task.taskIdentifier); lock.unlock()
        guard let job else { return }
        try? job.handle?.close()
        if job.handoff { return job.done.resume(throwing: Handoff()) }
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

    // MARK: Background session

    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten written: Int64, totalBytesExpectedToWrite expected: Int64) {
        guard let info = info(downloadTask) else { return }
        lock.lock(); let w = waiters[info.dest]; lock.unlock()
        guard let w else { return }
        let range = downloadTask.originalRequest?.value(forHTTPHeaderField: "Range") ?? ""   // "bytes=100-"
        let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "") ?? 0
        let total = expected > 0 ? start + expected : info.estimate
        guard total > 0 else { return }
        let f = min(Double(start + written) / Double(total), expected > 0 ? 1 : 0.99)
        if f - w.reported >= 0.005 || f >= 1 { w.reported = f; w.progress(f) }
    }
    // Puts the file in place right away, since iOS deletes it once this returns.
    func urlSession(_ s: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let info = info(downloadTask) else { return }
        let dest = Self.absolute(info.dest), part = Self.absolute(info.part)
        let fm = FileManager.default
        let http = downloadTask.response as? HTTPURLResponse
        let range = http?.value(forHTTPHeaderField: "Content-Range") ?? ""
        let total = Int64(range.split(separator: "/").last ?? "") ?? 0
        do {
            switch http?.statusCode ?? 0 {
            case 200:   // the whole file
                try? fm.removeItem(at: part); try? fm.removeItem(at: dest)
                try fm.moveItem(at: location, to: dest)
            case 206:   // the rest of a partial file
                let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "") ?? 0
                guard start <= Self.size(part) else { throw URLError(.networkConnectionLost) }
                if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
                let out = try FileHandle(forWritingTo: part)
                let input = try FileHandle(forReadingFrom: location)
                do {
                    try out.truncate(atOffset: UInt64(start))
                    try out.seekToEnd()
                    while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
                } catch { try? out.close(); try? input.close(); throw error }
                try? out.close(); try? input.close()
                if total > 0 && Self.size(part) != total { throw URLError(.networkConnectionLost) }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: part, to: dest)
            case 416:   // asked for bytes past the end: the file may already be whole
                guard total > 0, Self.size(part) == total else { try? fm.removeItem(at: part); throw URLError(.resourceUnavailable) }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: part, to: dest)
            case let status:
                throw ServerError(status: status)
            }
        } catch {
            lock.lock(); failures[downloadTask.taskIdentifier] = error; lock.unlock()
        }
    }
    private func finishedLater(_ task: URLSessionTask, _ error: Error?) {
        guard let info = info(task) else { return }
        lock.lock()
        let failure = failures.removeValue(forKey: task.taskIdentifier)
        let w = waiters.removeValue(forKey: info.dest)
        lock.unlock()
        guard let w else { return }   // Talehold was closed: the file is in place, and the book finishes when Talehold opens
        if let error {
            let unreachable: [URLError.Code] = [.cannotConnectToHost, .cannotFindHost, .timedOut, .networkConnectionLost,
                                                .notConnectedToInternet, .secureConnectionFailed, .dnsLookupFailed]
            if let code = (error as? URLError)?.code, unreachable.contains(code) { w.done.resume(throwing: Unreachable()) }
            else { w.done.resume(throwing: error) }
        } else if let failure {
            w.done.resume(throwing: failure)
        } else {
            w.done.resume()
        }
    }
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Leave a moment for Talehold to start the next file before iOS suspends it again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            let done = self?.systemCompletion
            self?.systemCompletion = nil
            done?()
        }
    }
}

// Lets iOS wake Talehold when background downloads finish.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        Fetcher.shared.systemCompletion = completionHandler
    }
}

extension Notification.Name { static let bookFinished = Notification.Name("bookFinished") }
