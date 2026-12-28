import Foundation

// Text already prepared from a book, saved so opening it again doesn't do the work again. It lives in Caches,
// which iOS may empty; it is simply made again then. Change `version` if the preparing changes.
enum TextCache {
    private static let version = 1
    private static var folder: URL { URL.cachesDirectory.appending(path: "booktext") }

    private static func file(_ book: URL, _ kind: String) -> URL {
        let values = try? book.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let stamp = "\(values?.fileSize ?? 0)-\(Int(values?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
        return folder.appending(path: "\(book.lastPathComponent)-\(kind)-\(version)-\(stamp).json")
    }

    static func value<T: Codable>(for book: URL, kind: String, make: () -> T) -> T {
        let file = file(book, kind)
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(T.self, from: data) { return saved }
        let made = make()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(made).write(to: file, options: .atomic)
        return made
    }

    static func remove(_ book: URL) {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in all where file.lastPathComponent.hasPrefix(book.lastPathComponent + "-") { try? FileManager.default.removeItem(at: file) }
    }
}
