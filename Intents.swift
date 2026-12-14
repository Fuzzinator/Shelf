import AppIntents
import SwiftUI

// What Siri and the Shortcuts app can do with Shelf. The app's three main objects live here, so an action run
// while Shelf isn't open (Siri starts it in the background) uses the very same ones the app does when it opens.
@MainActor enum Services {
    static let plex = Plex()
    static let player = Player()
    static let downloads = Downloads()

    static func book(_ id: String) -> Item? {
        plex.known[id] ?? downloads.saved[id]?.book ?? player.marks[id]?.book
            ?? Catalog.load(source: plex.sourceID).first { $0.id == id }
                .map { Item(ratingKey: $0.id, title: $0.title, parentTitle: $0.author, thumb: $0.thumb) }
    }
    // Starts a book where you left off. A downloaded one plays from the phone; others need the server.
    static func start(_ book: Item) async throws {
        guard plex.base != nil, plex.library != nil else { throw ShelfError.signedOut }
        let tracks: [Item]
        if let local = downloads.saved[book.id]?.tracks { tracks = local }
        else if Mode.offline { throw ShelfError.offline }
        else {
            do { tracks = try await plex.tracks(book) } catch { throw ShelfError.unreachable }
        }
        player.play(book, tracks: tracks, plex: plex)
    }
    // Every book Siri can offer: ones you've listened to first, then the rest A–Z.
    static func entities() -> [BookEntity] {
        var books: [String: Item] = [:]
        for e in Catalog.load(source: plex.sourceID) { books[e.id] = Item(ratingKey: e.id, title: e.title, parentTitle: e.author, thumb: e.thumb) }
        for b in plex.known.values { books[b.id] = b }
        for s in downloads.saved.values { books[s.book.id] = books[s.book.id] ?? s.book }
        let recent = player.marks.values.sorted { $0.date > $1.date }.map(\.book.id).filter { books[$0] != nil }
        let rest = books.keys.filter { !recent.contains($0) }
            .sorted { books[$0]!.title.localizedStandardCompare(books[$1]!.title) == .orderedAscending }
        return (recent + rest).compactMap { books[$0] }.map { BookEntity(id: $0.id, title: $0.title, author: $0.author) }
    }
}

// A short list of the library, kept on the phone so Siri can find a book by name even when Shelf wasn't open
// and hasn't loaded the library yet.
enum Catalog {
    struct Entry: Codable { let id, title, author: String; let thumb: String? }
    static func file(_ source: String) -> URL {
        URL.applicationSupportDirectory.appending(path: "catalog-" + source.filter { $0.isLetter || $0.isNumber } + ".json")
    }
    static func save(_ books: [Item], source: String) {
        let entries = books.map { Entry(id: $0.id, title: $0.title, author: $0.author, thumb: $0.thumb) }
        DispatchQueue.global(qos: .utility).async { try? JSONEncoder().encode(entries).write(to: file(source), options: .atomic) }
    }
    static func load(source: String) -> [Entry] {
        (try? Data(contentsOf: file(source))).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }
}

enum ShelfError: Error, CustomLocalizedStringResourceConvertible {
    case signedOut, offline, unreachable, nothingToResume, notFound
    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .signedOut: return "Open Shelf and sign in to Plex first."
        case .offline: return "Offline mode is on, and that book isn’t downloaded."
        case .unreachable: return "Shelf can’t reach your Plex server right now."
        case .nothingToResume: return "There’s no book to resume yet. Start one in Shelf first."
        case .notFound: return "Shelf couldn’t find that book."
        }
    }
}

struct BookEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Book"
    static let defaultQuery = BookQuery()
    let id: String
    let title: String
    let author: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)", subtitle: "\(author)") }
}

struct BookQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [BookEntity] {
        await MainActor.run { Services.entities().filter { identifiers.contains($0.id) } }
    }
    func suggestedEntities() async throws -> [BookEntity] {
        await MainActor.run { Array(Services.entities().prefix(40)) }
    }
    func entities(matching string: String) async throws -> [BookEntity] {
        await MainActor.run { Services.entities().filter { $0.title.localizedStandardContains(string) || $0.author.localizedStandardContains(string) } }
    }
}

// Starting a book opens Shelf, since iOS only lets an app begin playing from the foreground.
struct ResumeBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume Listening"
    static let description = IntentDescription("Continues the book you were listening to.")
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = Services.player
        if let book = player.book { player.resume(); return .result(dialog: "Resuming \(book.title).") }
        guard let mark = player.marks.values.sorted(by: { $0.date > $1.date }).first(where: { !player.finished($0.book) }) else {
            throw ShelfError.nothingToResume
        }
        let book = Services.book(mark.book.id) ?? mark.book
        try await Services.start(book)
        return .result(dialog: "Resuming \(book.title).")
    }
}

struct PlayBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Play a Book"
    static let description = IntentDescription("Plays a book from where you left off.")
    static let openAppWhenRun = true
    @Parameter(title: "Book") var book: BookEntity
    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$book)") }
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let item = Services.book(book.id) else { throw ShelfError.notFound }
        try await Services.start(item)
        return .result(dialog: "Playing \(item.title).")
    }
}

struct PauseBookIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause"
    static let description = IntentDescription("Pauses the book that’s playing.")
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = Services.player
        guard player.book != nil, player.playing else { return .result(dialog: "Nothing is playing.") }
        player.pause()
        return .result(dialog: "Paused.")
    }
}

struct SkipBackIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Back"
    static let description = IntentDescription("Goes back by your skip back time.")
    @MainActor func perform() async throws -> some IntentResult {
        let seconds = Prefs.d.object(forKey: "skipBack") as? Int ?? 15
        Services.player.skip(-Double(seconds))
        return .result()
    }
}

struct SkipForwardIntent: AppIntent {
    static let title: LocalizedStringResource = "Skip Forward"
    static let description = IntentDescription("Goes forward by your skip forward time.")
    @MainActor func perform() async throws -> some IntentResult {
        let seconds = Prefs.d.object(forKey: "skipForward") as? Int ?? 30
        Services.player.skip(Double(seconds))
        return .result()
    }
}

struct SleepTimerIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Sleep Timer"
    static let description = IntentDescription("Pauses the book after a number of minutes. Use 0 to turn the timer off.")
    @Parameter(title: "Minutes", requestValueDialog: IntentDialog("How many minutes?")) var minutes: Int
    static var parameterSummary: some ParameterSummary { Summary("Set a sleep timer for \(\.$minutes) minutes") }
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        if minutes <= 0 { Services.player.sleepAt = nil; return .result(dialog: "Sleep timer off.") }
        Services.player.sleepAt = Date() + Double(minutes * 60)
        return .result(dialog: "Sleep timer set for \(minutes) minutes.")
    }
}

struct WhatsPlayingIntent: AppIntent {
    static let title: LocalizedStringResource = "What’s Playing"
    static let description = IntentDescription("Says which book you’re listening to.")
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let player = Services.player
        guard let book = player.book else { return .result(dialog: "Nothing is playing.") }
        return .result(dialog: "\(player.playing ? "You’re listening to" : "You’re paused on") \(book.title) by \(book.author).")
    }
}

struct ShelfShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeBookIntent(),
            phrases: [
                "Resume \(.applicationName)",
                "Resume my book in \(.applicationName)",
                "Continue my book in \(.applicationName)"
            ],
            shortTitle: "Resume Listening",
            systemImageName: "play.circle"
        )

        AppShortcut(
            intent: PlayBookIntent(),
            phrases: [
                "Play \(\.$book) in \(.applicationName)",
                "Listen to \(\.$book) in \(.applicationName)"
            ],
            shortTitle: "Play a Book",
            systemImageName: "book"
        )

        // Apply the same pattern to the remaining shortcuts.
    }
}
struct ShelfShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumeBookIntent(),
            phrases: [
                "Resume \(.applicationName)",
                "Resume my book in \(.applicationName)",
                "Continue my book in \(.applicationName)"
            ],
            shortTitle: "Resume Listening",
            systemImageName: "play.circle"
        )

        AppShortcut(
            intent: PlayBookIntent(),
            phrases: [
                "Play \(\.$book) in \(.applicationName)",
                "Listen to \(\.$book) in \(.applicationName)"
            ],
            shortTitle: "Play a Book",
            systemImageName: "book"
        )

        AppShortcut(
            intent: PauseBookIntent(),
            phrases: [
                "Pause \(.applicationName)",
                "Pause my book in \(.applicationName)"
            ],
            shortTitle: "Pause",
            systemImageName: "pause.circle"
        )

        AppShortcut(
            intent: SleepTimerIntent(),
            phrases: [
                "Set a sleep timer in \(.applicationName)",
                "Start the sleep timer in \(.applicationName)"
            ],
            shortTitle: "Sleep Timer",
            systemImageName: "moon.zzz"
        )

        AppShortcut(
            intent: SkipBackIntent(),
            phrases: [
                "Skip back in \(.applicationName)",
                "Go back in \(.applicationName)"
            ],
            shortTitle: "Skip Back",
            systemImageName: "gobackward.15"
        )

        AppShortcut(
            intent: SkipForwardIntent(),
            phrases: [
                "Skip forward in \(.applicationName)",
                "Skip ahead in \(.applicationName)"
            ],
            shortTitle: "Skip Forward",
            systemImageName: "goforward.30"
        )

        AppShortcut(
            intent: WhatsPlayingIntent(),
            phrases: [
                "What’s playing in \(.applicationName)",
                "What book am I listening to in \(.applicationName)"
            ],
            shortTitle: "What’s Playing",
            systemImageName: "waveform"
        )
    }
}
