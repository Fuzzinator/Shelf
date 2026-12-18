import SwiftUI

extension Player {
    // Swaps in fresh details for the playing book and saved positions.
    func update(_ books: [String: Item]) {
        if let id = book?.id, let fresh = books[id] { book = fresh }
        for (id, mark) in marks where books[id] != nil {
            var m = mark
            m.book = books[id]!
            marks[id] = m
        }
        persist()
    }

    // Takes the server's position when it is newer than the phone's. Returns true if the phone's is newer.
    @discardableResult func adopt(_ book: Item, tracks: [Item], server: any BookServer) async -> Bool {
        var busy: Bool { self.book?.id == book.id && playing }
        if busy { return false }
        let remote: RemotePosition?
        // A failed request says nothing about which side is newer, so nothing is sent or taken.
        do { remote = try await server.position(of: book, in: tracks) } catch {
            Log.warn(.sync, "Couldn’t get the server’s position for book \(book.id): \(Log.describe(error))")
            return false
        }
        if busy { return false }   // started while we were asking
        let mark = marks[book.id]
        guard let remote else { return mark != nil }
        let hidden = Prefs.d.dictionary(forKey: Scope.key("hidden"))?[book.id] as? Double ?? 0
        if remote.date.timeIntervalSince1970 < hidden + 120 { return mark != nil }
        // A minute of slack covers clock differences and the app's own reports.
        if let mark, remote.date < mark.date.addingTimeInterval(60) { return mark.date > remote.date.addingTimeInterval(60) }
        guard let place = remote.place else { return false }
        Log.info(.sync, "Took the server’s position for book \(book.id): file \(place.track + 1) of \(tracks.count), \(Int(place.seconds)) s")

        let finished = place.track >= tracks.count
        // Keep where the phone was in the listening log, so you can get back.
        if let mark, mark.track != place.track || abs(mark.seconds - place.seconds) > 60 {
            record(Spot(track: mark.track, seconds: mark.seconds, date: Date()), for: book.id)
        }
        if self.book?.id == book.id {
            if finished { unload() } else { move(to: place.track, at: place.seconds) }
        }
        if finished { marks[book.id] = nil }
        else {
            let at = PlaybackUpdate(book: book, tracks: tracks, index: place.track, seconds: place.seconds)
            marks[book.id] = Bookmark(book: book, track: place.track, seconds: place.seconds,
                                      progress: at.bookDuration > 0 ? min(at.bookSeconds / at.bookDuration, 1) : 0, date: remote.date)
        }
        persist()
        return false
    }

    func dismiss(_ id: String) {
        if book?.id == id { stop() }
        marks[id] = nil; persist()
        var hidden = Prefs.d.dictionary(forKey: Scope.key("hidden")) ?? [:]
        hidden[id] = Date().timeIntervalSince1970
        Prefs.d.set(hidden, forKey: Scope.key("hidden"))
    }

    // Asks the server where you are before playing, but never keeps you waiting longer than `seconds`.
    func catchUp(_ book: Item, store: LibraryStore, wait seconds: Double) async {
        pausedAt = nil
        guard Prefs.d.bool(forKey: "syncProgress"), !Mode.offline, Net.shared.online else { return }
        let server = store.server
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var waiting: CheckedContinuation<Void, Never>? = done
            func finish() { waiting?.resume(); waiting = nil }
            Task { @MainActor in
                if let fresh = try? await server.tracks(book) { await adopt(book, tracks: fresh, server: server) }
                finish()
            }
            Task { @MainActor in try? await Task.sleep(for: .seconds(seconds)); finish() }
        }
    }

    // Brings in recent listening from other devices and sends up anything heard offline.
    // Coming back to the app syncs at most every 10 minutes; each sync downloads recent listening for many books.
    func sync(_ store: LibraryStore, books: [Item], force: Bool) async {
        guard Prefs.d.bool(forKey: "syncProgress"), !Mode.offline, !books.isEmpty else { return }
        let last = Prefs.d.double(forKey: Scope.key("lastSync"))
        if !force && Date().timeIntervalSince1970 - last < 600 { return }
        Prefs.d.set(Date().timeIntervalSince1970, forKey: Scope.key("lastSync"))
        let server = store.server
        let recent = (try? await server.recentlyPlayed()) ?? []
        let local = marks.values.filter { $0.book.folder == nil }.map(\.book.id)
        for id in Set(recent).union(local) {
            guard let book = books.first(where: { $0.id == id }),
                  let tracks = try? await server.tracks(book) else { continue }
            if await adopt(book, tracks: tracks, server: server), let mark = marks[id], tracks.indices.contains(mark.track) {
                server.report(PlaybackUpdate(book: book, tracks: tracks, index: mark.track, seconds: mark.seconds, state: .stopped))
            }
        }
    }
}
