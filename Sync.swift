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

    // Takes Plex's position when it is newer than the phone's. Returns true if the phone's is newer.
    @discardableResult func adopt(_ book: Item, tracks: [Item]) -> Bool {
        if self.book?.id == book.id && playing { return false }
        let mark = marks[book.id]
        let latest = tracks.indices.filter { tracks[$0].lastViewedAt != nil }
            .max { tracks[$0].lastViewedAt! < tracks[$1].lastViewedAt! }
        guard let i = latest, let stamp = tracks[i].lastViewedAt else { return mark != nil }
        let hidden = Prefs.d.dictionary(forKey: Scope.key("hidden"))?[book.id] as? Double ?? 0
        if Double(stamp) < hidden + 120 { return mark != nil }
        let date = Date(timeIntervalSince1970: Double(stamp))
        // A minute of slack covers clock differences and the app's own reports.
        if let mark, date < mark.date.addingTimeInterval(60) { return mark.date > date.addingTimeInterval(60) }

        var index = i
        var seconds = Double(tracks[i].viewOffset ?? 0) / 1000
        if seconds == 0 {
            guard (tracks[i].viewCount ?? 0) > 0 else { return false }
            index += 1   // that part was finished
        }
        if index >= tracks.count { marks[book.id] = nil }
        else {
            let total = tracks.reduce(0) { $0 + ($1.duration ?? 0) }
            let done = tracks.prefix(index).reduce(Int(seconds * 1000)) { $0 + ($1.duration ?? 0) }
            marks[book.id] = Bookmark(book: book, track: index, seconds: seconds,
                                      progress: total > 0 ? min(Double(done) / Double(total), 1) : 0, date: date)
        }
        persist()
        return false
    }

    // Brings in recent listening from other devices and sends up anything heard offline.
    func dismiss(_ id: String) {
        if book?.id == id { stop() }
        marks[id] = nil; persist()
        var hidden = Prefs.d.dictionary(forKey: Scope.key("hidden")) ?? [:]
        hidden[id] = Date().timeIntervalSince1970
        Prefs.d.set(hidden, forKey: Scope.key("hidden"))
    }

    // Coming back to the app syncs at most every 10 minutes; each sync downloads recent listening for many books.
    func sync(_ plex: Plex, books: [Item], force: Bool) async {
        guard Prefs.d.bool(forKey: "syncProgress"), !Mode.offline, !books.isEmpty else { return }
        let last = Prefs.d.double(forKey: Scope.key("lastSync"))
        if !force && Date().timeIntervalSince1970 - last < 600 { return }
        Prefs.d.set(Date().timeIntervalSince1970, forKey: Scope.key("lastSync"))
        let recent = (try? await plex.recentlyPlayed()) ?? []
        let local = marks.values.filter { $0.book.folder == nil }.map(\.book.id)
        for id in Set(recent).union(local) {
            guard let book = books.first(where: { $0.id == id }),
                  let tracks = try? await plex.tracks(book) else { continue }
            if adopt(book, tracks: tracks), let mark = marks[id], tracks.indices.contains(mark.track) {
                plex.report(tracks[mark.track], state: "stopped", seconds: mark.seconds)
            }
        }
    }
}
