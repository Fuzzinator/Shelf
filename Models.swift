import Foundation

// What the app works with, whichever server it came from. These are also what's saved on the phone (downloads
// and positions), so the stored names stay as they were, which is why some are Plex's words. A server fills in:
//   ratingKey        its own id for the book or file
//   parentTitle      the author
//   Media[0].Part[0] key: whatever the server needs to stream the file, ending in the file's extension
//                    (downloads are named after it); file: its path, if known

struct Item: Codable, Identifiable, Hashable {
    var ratingKey: String
    var title: String
    var parentTitle, thumb, summary: String?
    var parentRatingKey: String?   // the author's entry in Plex
    var duration, addedAt, year: Int?
    var Media: [Medium]?
    var studio: String?
    var Style, Mood: [Tag]?
    var folder: String?
    var place: String?
    var guid: String?
    var language: String?   // when the server says
    var ebook: String?      // the format of an ebook the server has for this book, like "epub"
    var originallyAvailableAt: String?
    var rating, userRating: Double?
    var leafCount, viewedLeafCount: Int?
    var viewOffset, viewCount, lastViewedAt: Int?
    struct Tag: Codable, Hashable { let tag: String }
    // Audiobook agents store narrators as styles and series as "Series: …" moods.
    var narrators: String { (Style ?? []).map(\.tag).joined(separator: ", ") }
    var series: String { (Mood ?? []).map(\.tag).filter { $0.hasPrefix("Series:") }.joined(separator: "\n") }
    // Unmatched tracks are often titled after their file; show a part number instead.
    func label(_ n: Int) -> String {
        let name = Media?.first?.Part.first?.file.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
        return title == name ? "Part \(n)" : title
    }
    var id: String { ratingKey }
    var author: String { parentTitle ?? "Unknown author" }
    struct Medium: Codable, Hashable { let Part: [FilePart] }
    struct FilePart: Codable, Hashable { let key: String; var file: String?; var size: Int64? }
}
struct Library: Identifiable, Hashable { let id, title: String }
// A library you've added: which server it's on, how to reach it, and which section holds the books.
struct Source: Codable, Identifiable, Hashable {
    var server, serverName, library, libraryTitle: String
    var base: URL
    var token: String
    var owned: Bool
    var kind: ServerKind?   // nil for libraries saved before other kinds existed, which are all Plex
    var id: String { server + "/" + library }
}
// One row of a collection or folder listing. Folders have no ratingKey.
struct Node: Decodable, Identifiable {
    var key: String
    let title: String
    var ratingKey, type, parentTitle, parentRatingKey, thumb: String?
    var duration, childCount: Int?
    var Media: [Item.Medium]?
    var id: String { key }
    var item: Item? {
        ratingKey.map { Item(ratingKey: $0, title: title, parentTitle: parentTitle, thumb: thumb, duration: duration, Media: Media) }
    }
    var fileName: String { Media?.first?.Part.first?.file.map { ($0 as NSString).lastPathComponent } ?? title }
}

struct TitleError: LocalizedError { var errorDescription: String? }
struct ServerError: LocalizedError {
    let status: Int
    var errorDescription: String? { "Your server returned error \(status)." }
}
struct UnsupportedError: LocalizedError {
    var errorDescription: String? { "This server doesn’t support that." }
}

extension Item {
    // Has the details a match brings: a summary and a cover.
    var isMatched: Bool { !(summary ?? "").isEmpty && thumb != nil }
}
