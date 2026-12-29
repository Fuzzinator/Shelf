import SwiftUI
import ActivityKit
import WidgetKit

// Keeps the Live Activity and the widgets matching the player, and carries out their buttons.
@MainActor final class WidgetSync {
    static let shared = WidgetSync()
    private var lastState: NowPlayingAttributes.ContentState?
    private var lastKey = ""
    private var lastProgress = 0.0
    private var wasPlaying = false
    private var lastBook: String?
    private var work: Task<Void, Never>?
    private var covers: [String: (small: Data, large: Data)] = [:]
    private var loading: Set<String> = []
    private var ended: Set<String> = []   // activities on their way out

    // A fresh start after the Live Activity was turned back on mid-playback.
    func restart(_ player: Player) { wasPlaying = false; refresh(player) }
    func refresh(_ player: Player) {
        updateActivity(player)
        updateWidgets(player)
    }
    // Waits for Live Activity changes to land, so iOS doesn't suspend Talehold halfway through a button press.
    func flush() async { await work?.value }

    private var tint: [Double] {
        let color = palette[UserDefaults.standard.string(forKey: "accent") ?? "Plum"] ?? .blue
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [Double(r), Double(g), Double(b)]
    }

    // MARK: Live Activity

    private var activities: [Activity<NowPlayingAttributes>] {
        Activity<NowPlayingAttributes>.activities.filter { ($0.activityState == .active || $0.activityState == .stale) && !ended.contains($0.id) }
    }
    private func enqueue(_ job: @escaping @MainActor () async -> Void) {
        let before = work
        work = Task { await before?.value; await job() }
    }
    func end() {
        lastState = nil; wasPlaying = false
        let old = activities
        ended.formUnion(old.map(\.id))
        enqueue { for a in old { await a.end(nil, dismissalPolicy: .immediate) } }
    }
    private func updateActivity(_ player: Player) {
        guard Prefs.d.object(forKey: "liveActivity") as? Bool ?? true else {
            if !activities.isEmpty { end() }
            return
        }
        guard let book = player.book, player.tracks.indices.contains(player.index) else { return }
        let chapter = player.span
        let speed = Double(max(player.speed, 0.1))
        // The chapter or the whole book, as set in Settings › Playback › Use Chapter Time.
        let shown = player.shownTimes
        let length = max(shown.length, 1), elapsed = min(max(shown.elapsed, 0), length)
        let start = Date().addingTimeInterval(-elapsed / speed)
        let left: Double? = Prefs.d.bool(forKey: "lockTimeLeft") ? (player.bookLeftAtSpeed / 60).rounded(.down) * 60 : nil
        let state = NowPlayingAttributes.ContentState(
            title: String(book.title.prefix(80)), author: String(book.author.prefix(60)),
            chapter: String(chapter.title.prefix(80)),
            playing: player.playing, start: start, end: start.addingTimeInterval(length / speed),
            elapsed: elapsed, length: length, back: player.skipBack, forward: player.skipForward,
            cover: cover(book, player)?.small, tint: tint, left: left)
        let started = player.playing && (!wasPlaying || lastBook != book.id)
        wasPlaying = player.playing; lastBook = book.id
        if !player.playing && !(Prefs.d.object(forKey: "liveActivityPaused") as? Bool ?? true) { return end() }

        let live = activities
        if live.isEmpty {
            // Only when playback starts, so swiping it away isn't undone a moment later.
            guard started, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            do {
                _ = try Activity.request(attributes: NowPlayingAttributes(), content: .init(state: state, staleDate: nil))
                lastState = state
            } catch {   // iOS may refuse in the background; try again next time
                Log.warn(.app, "Live Activity couldn’t start: \(Log.describe(error))")
                wasPlaying = false
            }
        } else if differs(state) {
            lastState = state
            enqueue { for a in live { await a.update(.init(state: state, staleDate: nil)) } }
        }
    }
    private func differs(_ new: NowPlayingAttributes.ContentState) -> Bool {
        guard var old = lastState else { return true }
        // Small drifts in time aren't worth an update; iOS counts the timer itself.
        let moved = new.playing ? abs(new.start.timeIntervalSince(old.start)) > 2 : abs(new.elapsed - old.elapsed) > 1
        old.start = new.start; old.end = new.end; old.elapsed = new.elapsed
        return moved || old != new
    }

    // MARK: Widgets

    private func updateWidgets(_ player: Player) {
        guard let file = WidgetSnapshot.file else { return }
        var books: [WidgetSnapshot.Book] = []
        var items: [Item] = []
        if let book = player.book {
            let total = player.tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 }
            let done = player.tracks.prefix(player.index).reduce(player.time) { $0 + Double($1.duration ?? 0) / 1000 }
            books.append(.init(id: book.id, title: book.title, author: book.author,
                               progress: total > 0 ? min(done / total, 1) : 0, remaining: max(total - done, 0)))
            items.append(book)
        }
        for mark in player.marks.values.sorted(by: { $0.date > $1.date }) where books.count < 4 {
            guard mark.book.id != player.book?.id, !player.finished(mark.book) else { continue }
            books.append(.init(id: mark.book.id, title: mark.book.title, author: mark.book.author,
                               progress: mark.progress, remaining: max((1 - mark.progress) * (mark.length ?? 0), 0)))
            items.append(mark.book)
        }
        for item in items {
            guard let url = WidgetSnapshot.cover(item.id), !FileManager.default.fileExists(atPath: url.path),
                  let art = cover(item, player) else { continue }
            try? art.large.write(to: url, options: .atomic)
            lastKey = ""   // a new cover is worth a redraw
        }
        let snapshot = WidgetSnapshot(books: books, playing: player.playing, tint: tint)
        let key = "\(books.map { $0.id + $0.title })\(snapshot.playing)\(snapshot.tint)"
        let progress = books.first?.progress ?? 0
        // iOS limits how often widgets redraw, so only for changes you'd notice.
        guard key != lastKey || abs(progress - lastProgress) >= 0.01 else { return }
        lastKey = key; lastProgress = progress
        try? JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Covers

    // Returns what's ready now. Otherwise loads it and refreshes when it arrives.
    private func cover(_ book: Item, _ player: Player) -> (small: Data, large: Data)? {
        if let ready = covers[book.id] { return ready }
        let local = Downloads.cover(book.id)
        let downloaded = FileManager.default.fileExists(atPath: local.path)
        guard !loading.contains(book.id),
              let url = downloaded ? local : (Mode.offline ? nil : Services.store.server.artURL(book)) else { return nil }
        loading.insert(book.id)
        Task {
            defer { loading.remove(book.id) }
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = UIImage(data: data),
                  let small = Self.jpeg(image, side: 84, limit: 2200), let large = Self.jpeg(image, side: 300, limit: 60_000) else { return }
            covers[book.id] = (small, large)
            refresh(player)
        }
        return nil
    }
    private static func jpeg(_ image: UIImage, side: CGFloat, limit: Int) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        let small = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let scale = side / max(min(image.size.width, image.size.height), 1)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
        for quality in [0.7, 0.5, 0.3, 0.15, 0.05] {
            if let data = small.jpegData(compressionQuality: quality), data.count <= limit { return data }
        }
        return nil
    }

    // MARK: Buttons

    static func connect() {
        WidgetActions.toggle = {
            let player = Services.player
            if player.playing { player.pause() }
            else {
                if let book = player.book { await player.catchUp(book, store: Services.store, wait: 4) }
                if player.book != nil { player.resume() } else { try await WidgetSync.resumeLast() }
            }
            await WidgetSync.shared.flush()
        }
        WidgetActions.skip = { forward in
            let player = Services.player
            player.skip(forward ? Double(player.skipForward) : -Double(player.skipBack))
            await WidgetSync.shared.flush()
        }
        WidgetActions.play = { id in
            let player = Services.player
            if player.book?.id == id { player.toggle() }
            else {
                guard let book = Services.book(id) else { throw TaleholdError.notFound }
                try await Services.start(book)
            }
            await WidgetSync.shared.flush()
        }
    }
    private static func resumeLast() async throws {
        let player = Services.player
        guard let mark = player.marks.values.sorted(by: { $0.date > $1.date }).first(where: { !player.finished($0.book) }) else {
            throw TaleholdError.nothingToResume
        }
        try await Services.start(Services.book(mark.book.id) ?? mark.book)
    }
}
