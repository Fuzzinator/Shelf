import Foundation

// The server layer. The app asks a `BookServer` for books, audio and progress; which kind of server answers is
// decided in one place, `LibraryStore.implementation(for:)`.
//
// To add another kind:
//   1. Add a case to `ServerKind`. The compiler then points at what needs a new branch.
//   2. Write a class that conforms to `BookServer`. Admin features are optional (see the bottom of this file).
//   3. Give it its own sign-in screen. Signing in differs too much between servers to share.

enum ServerKind: String, Codable {
    case plex, audiobooktalehold, storyteller
    var name: String {
        switch self {
        case .plex: return "Plex"
        case .audiobooktalehold: return "Audiobooktalehold"
        case .storyteller: return "Storyteller"
        }
    }
}

// Where the server says you are in a book, in terms of the app's track list.
struct RemotePosition: Equatable {
    struct Place: Equatable { var track: Int; var seconds: Double }   // track == tracks.count: the book is finished
    var date: Date       // when you were last there
    var place: Place?    // nil: the server saw the book but has no usable position
}

enum PlaybackState: String { case playing, paused, stopped }

// A moment in playback, with enough for servers that track progress per file or across the whole book.
struct PlaybackUpdate {
    let book: Item
    let tracks: [Item]
    let index: Int
    let seconds: Double   // within the current file
    var state = PlaybackState.playing

    var current: Item? { tracks.indices.contains(index) ? tracks[index] : nil }
    var bookSeconds: Double { tracks.prefix(index).reduce(seconds) { $0 + Double($1.duration ?? 0) / 1000 } }
    var bookDuration: Double { tracks.reduce(0) { $0 + Double($1.duration ?? 0) / 1000 } }
}

@MainActor protocol BookServer: AnyObject {
    // Who this is
    var kind: ServerKind { get }
    var serverID: String { get }
    var libraryID: String { get }
    var isReady: Bool { get }    // signed in, with a library chosen
    var isOwner: Bool { get }    // may change what's on the server

    // Connection
    func use(_ source: Source)
    func source(libraryTitle: String?, previous: Source?) -> Source?
    func libraries() async throws -> [Library]
    func refreshAccount() async
    func stale()                 // the network changed
    func validate(force: Bool) async
    func reconnect() async throws
    func signOut()

    // What this kind of server can do
    var canMakeSmallCopies: Bool { get }    // convert files for smaller downloads
    func canShrink(_ id: String) -> Bool     // the same, for one book
    var canLockDetails: Bool { get }        // lock edited details against the server's own matching
    var hasCollectionCovers: Bool { get }

    // Sign-ins that expire. When the links from streamURL stop working, nil for never.
    var linkExpiry: Date? { get }
    func renewLinks() async

    // Books. A `path` is whatever this server handed out; the app only passes it back.
    func books() async throws -> [Item]
    func tracks(_ book: Item) async throws -> [Item]
    func details(_ id: String) async throws -> Item?
    func paths() async throws -> [String: [(file: String, title: String)]]   // book id → its files
    func browse(_ path: String) async throws -> [Node]   // nodes have type "collection", "album" (a book) or "track"
    var collectionsPath: String { get }
    var foldersPath: String? { get }
    func collectionID(in path: String) -> String?

    // Audio and pictures
    func artURL(_ book: Item) -> URL?
    func streamURL(_ track: Item, kbps: Int) -> URL?     // kbps 0: the original file
    // Chapters by track id, if the server knows them. Otherwise they're read from the files.
    func chapters(_ book: Item, tracks: [Item]) async throws -> [String: [Chapter]]
    func prepareDownload(_ track: Item, kbps: Int) async throws
    func downloadRequest(_ track: Item, kbps: Int) throws -> URLRequest

    // Progress. `tracks` must be freshly fetched; Plex reads positions from them.
    func position(of book: Item, in tracks: [Item]) async throws -> RemotePosition?
    func recentlyPlayed() async throws -> [String]       // book ids
    func report(_ update: PlaybackUpdate)
    func finishedPart(_ update: PlaybackUpdate)          // played one file to the end
    func setPlayed(_ played: Bool, book: Item, tracks: [Item]) async throws
    // A reading list kept on the server, as ids in order. Only a server with somewhere to put one says yes.
    var syncsReadingList: Bool { get }
    func readingList() async throws -> [String]
    func saveReadingList(_ ids: [String]) async throws
    // Whether the server can hold this book on its list. Some, like a folder you play, can't, and stay on the phone.
    func canKeepOnServer(_ id: String) -> Bool
    // A link to an EPUB the server holds for this book.
    func ebookURL(_ book: Item) -> URL?

    // Admin (optional)
    func fileInfo(_ id: String) async throws -> [(String, String)]
    func save(_ details: AudibleBook, to id: String) async throws -> String?   // returns what failed
    func unlock(_ id: String) async throws
    func moveBook(_ id: String, toAuthor authorID: String) async throws
    func moveBook(_ id: String, toNewAuthor name: String) async throws
    func createCollection(_ name: String, books: [String]) async throws
    func add(_ books: [String], toCollection id: String) async throws
    func remove(_ book: String, fromCollection id: String) async throws
    func renameCollection(_ id: String, to name: String) async throws
    func deleteCollection(_ id: String) async throws
    func setCover(_ id: String, jpeg: Data) async throws
    func setCover(_ id: String, link: String) async throws
    func delete(_ id: String) async throws
    // Telling the server to look for new and changed files. `isScanning` is nil when the server can't say.
    var canScan: Bool { get }
    func scanLibrary() async throws
    func isScanning() async -> Bool?
}

extension BookServer {
    func validate() async { await validate(force: false) }
}

// A new server gets these for free until it can do better.
extension BookServer {
    var foldersPath: String? { nil }
    var canMakeSmallCopies: Bool { false }
    func canShrink(_ id: String) -> Bool { canMakeSmallCopies }
    var canLockDetails: Bool { false }
    var syncsReadingList: Bool { false }
    func readingList() async throws -> [String] { [] }
    func saveReadingList(_ ids: [String]) async throws {}
    func canKeepOnServer(_ id: String) -> Bool { true }
    func ebookURL(_ book: Item) -> URL? { nil }
    var hasCollectionCovers: Bool { false }
    var linkExpiry: Date? { nil }
    func renewLinks() async {}
    func collectionID(in path: String) -> String? { nil }
    func prepareDownload(_ track: Item, kbps: Int) async throws {}
    func finishedPart(_ update: PlaybackUpdate) {}
    func chapters(_ book: Item, tracks: [Item]) async throws -> [String: [Chapter]] { [:] }
    func fileInfo(_ id: String) async throws -> [(String, String)] { throw UnsupportedError() }
    func save(_ details: AudibleBook, to id: String) async throws -> String? { throw UnsupportedError() }
    func unlock(_ id: String) async throws { throw UnsupportedError() }
    func moveBook(_ id: String, toAuthor authorID: String) async throws { throw UnsupportedError() }
    func moveBook(_ id: String, toNewAuthor name: String) async throws { throw UnsupportedError() }
    func createCollection(_ name: String, books: [String]) async throws { throw UnsupportedError() }
    func add(_ books: [String], toCollection id: String) async throws { throw UnsupportedError() }
    func remove(_ book: String, fromCollection id: String) async throws { throw UnsupportedError() }
    func renameCollection(_ id: String, to name: String) async throws { throw UnsupportedError() }
    func deleteCollection(_ id: String) async throws { throw UnsupportedError() }
    func setCover(_ id: String, jpeg: Data) async throws { throw UnsupportedError() }
    func setCover(_ id: String, link: String) async throws { throw UnsupportedError() }
    func delete(_ id: String) async throws { throw UnsupportedError() }
    var canScan: Bool { false }
    func scanLibrary() async throws { throw UnsupportedError() }
    func isScanning() async -> Bool? { nil }
}
