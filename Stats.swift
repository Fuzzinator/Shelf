import SwiftUI
import Charts

// How much you've listened and what you've finished. Kept only on this phone.
@MainActor @Observable final class Stats {
    static let shared = Stats()
    struct Finished: Codable, Identifiable { var key, title, author: String; var date: Date; var id: String { key + "\(date.timeIntervalSince1970)" } }

    private(set) var days: [String: Double] = UserDefaults.standard.dictionary(forKey: "statDays") as? [String: Double] ?? [:]
    private(set) var books: [Finished] = UserDefaults.standard.data(forKey: "statFinished")
        .flatMap { try? JSONDecoder().decode([Finished].self, from: $0) } ?? []
    @ObservationIgnored private var unsaved = 0.0
    @ObservationIgnored private var last: Date?

    // After iCloud brings in changes.
    func reload() {
        days = UserDefaults.standard.dictionary(forKey: "statDays") as? [String: Double] ?? [:]
        books = UserDefaults.standard.data(forKey: "statFinished").flatMap { try? JSONDecoder().decode([Finished].self, from: $0) } ?? []
    }
    // Called while audio plays. Counts real time, so an hour at 2× is one hour.
    func tick() {
        let now = Date()
        // A long gap means playback stalled, so it doesn't count.
        if let last, now.timeIntervalSince(last) < 3 { unsaved += now.timeIntervalSince(last) }
        last = now
        if unsaved >= 10 { flush() }
    }
    func stopped() { last = nil; flush() }
    private func flush() {
        guard unsaved > 0 else { return }
        days[Self.key(Date()), default: 0] += unsaved
        unsaved = 0
        UserDefaults.standard.set(days, forKey: "statDays")
    }

    func finished(_ book: Item) {
        let key = Scope.server + "/" + book.id
        // Replaying the last few minutes isn't finishing it again.
        guard !books.contains(where: { $0.key == key && $0.date.timeIntervalSinceNow > -30 * 86400 }) else { return }
        books.append(Finished(key: key, title: book.title, author: book.author, date: Date()))
        saveBooks()
    }
    func unfinished(_ id: String) {
        guard let i = books.lastIndex(where: { $0.key == Scope.server + "/" + id }) else { return }
        books.remove(at: i)
        saveBooks()
    }
    private func saveBooks() { UserDefaults.standard.set(try? JSONEncoder().encode(books), forKey: "statFinished") }

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }
    static func key(_ date: Date) -> String {
        let d = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", d.year ?? 0, d.month ?? 0, d.day ?? 0)
    }
    // The last `count` days, oldest first.
    func recent(_ count: Int) -> [(date: Date, seconds: Double)] {
        let today = Self.calendar.startOfDay(for: Date())
        return (0..<count).reversed().compactMap { back in
            Self.calendar.date(byAdding: .day, value: -back, to: today).map { ($0, days[Self.key($0)] ?? 0) }
        }
    }
    var total: Double { days.values.reduce(0, +) }
    var finishedThisYear: [Finished] {
        books.filter { Self.calendar.isDate($0.date, equalTo: Date(), toGranularity: .year) }.sorted { $0.date > $1.date }
    }
    // A day counts toward a streak with at least a minute of listening. Today not counting yet doesn't break it.
    var streaks: (current: Int, best: Int) {
        let history = recent(max(days.count, 1) + 800).map { $0.seconds >= 60 }
        var run = 0, best = 0
        for listened in history.dropLast() {
            run = listened ? run + 1 : 0
            best = max(best, run)
        }
        let current = history.last == true ? run + 1 : run
        return (current, max(best, current))
    }
}

// A series you're partway through.
private struct SeriesProgress: Identifiable {
    let name: String
    let books: [Item]
    var id: String { name }
}

private func hours(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
}

struct StatsView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    // Lengths of books that aren't started or downloaded, which have to be asked for.
    @State private var lengths = UserDefaults.standard.dictionary(forKey: Scope.key("bookLengths")) as? [String: Double] ?? [:]
    private let stats = Stats.shared

    var body: some View {
        let week = stats.recent(7), fortnight = stats.recent(14), streaks = stats.streaks, finished = stats.finishedThisYear
        let series = inProgress
        List {
            Section("Listening") {
                LabeledContent("Today", value: hours(week.last?.seconds ?? 0))
                LabeledContent("Last 7 days", value: hours(week.reduce(0) { $0 + $1.seconds }))
                LabeledContent("All time", value: hours(stats.total))
                Chart(fortnight, id: \.date) { day in
                    BarMark(x: .value("Day", day.date, unit: .day), y: .value("Minutes", day.seconds / 60))
                        .foregroundStyle(.tint)
                }
                .chartYAxisLabel("minutes")
                .frame(height: 160)
            }
            Section("Streak") {
                LabeledContent("Current", value: "\(streaks.current) \(streaks.current == 1 ? "day" : "days")")
                LabeledContent("Best", value: "\(streaks.best) \(streaks.best == 1 ? "day" : "days")")
            }
            Section {
                if finished.isEmpty { Text("None yet.").foregroundStyle(.secondary) }
                ForEach(finished) { b in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(b.title)
                            Text(b.author).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(b.date.formatted(.dateTime.month(.abbreviated).day())).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("Finished this year: \(finished.count)") }
            if !series.isEmpty {
                Section {
                    ForEach(series) { s in
                        let done = s.books.filter { player.finished($0) }.count
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.name)
                            ProgressView(value: Double(done), total: Double(s.books.count))
                            Text("\(done) of \(s.books.count) books · \(timeLeft(s))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: { Text("Series in progress") } footer: {
                    Text("Time left is at your default speed, \(player.defaultSpeed.formatted())×.")
                }
            }
            Section { } footer: { Text("Listening time and finished books are counted on this iPhone, starting from this version of Talehold.") }
        }
        .navigationTitle("Listening stats").navigationBarTitleDisplayMode(.inline)
        .task { await fetchLengths() }
    }

    // Collections stand in for series, plus any series found in titles that isn't a collection yet.
    private var inProgress: [SeriesProgress] {
        var all: [SeriesProgress] = []
        var covered: Set<String> = []
        for (name, ids) in zip(store.collectionNames, store.collectionBooks) {
            let books = ids.compactMap { store.known[$0] }
            if books.count > 1 { all.append(SeriesProgress(name: name, books: books)); covered.formUnion(ids) }
        }
        let loose = store.known.values.filter { !covered.contains($0.id) && ($0.place?.contains(" · Book ") ?? false) }
        for (name, books) in Dictionary(grouping: loose, by: { $0.place?.components(separatedBy: " · Book ").first ?? "" }) where books.count > 1 {
            all.append(SeriesProgress(name: name, books: books))
        }
        // Started, and not yet done.
        return all.filter { s in
            s.books.contains { player.finished($0) || player.marks[$0.id] != nil } && !s.books.allSatisfy { player.finished($0) }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private func remaining(_ book: Item) -> Double? {
        if player.finished(book) { return 0 }
        if let mark = player.marks[book.id], let length = mark.length, length > 0 { return (1 - mark.progress) * length }
        if let saved = downloads.saved[book.id] { return saved.tracks.reduce(0) { $0 + Double($1.duration ?? 0) / 1000 } }
        return lengths[book.id]
    }
    private func timeLeft(_ series: SeriesProgress) -> String {
        let each = series.books.map { remaining($0) }
        let known = each.compactMap { $0 }
        guard known.count == each.count else { return offline ? "time left unknown offline" : "working out time left…" }
        return hours(known.reduce(0, +) / Double(max(player.defaultSpeed, 0.1))) + " left"
    }
    private var offline: Bool { Mode.offline || !Net.shared.online }
    private func fetchLengths() async {
        guard !offline else { return }
        let key = Scope.key("bookLengths"), server = store.server
        for book in inProgress.flatMap(\.books) where remaining(book) == nil {
            if Task.isCancelled { return }
            guard let tracks = try? await server.tracks(book) else { continue }
            lengths[book.id] = tracks.reduce(0) { $0 + Double($1.duration ?? 0) / 1000 }
            UserDefaults.standard.set(lengths, forKey: key)
        }
    }
}
