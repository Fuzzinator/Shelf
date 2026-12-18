import SwiftUI

// The order of the books in a collection. A series goes in series order until you drag it into your own.
// Your order is kept on this phone, so it works the same with every kind of server.
enum CollectionOrder {
    private static var all: [String: [String]] { Prefs.d.dictionary(forKey: Scope.key("collectionOrder")) as? [String: [String]] ?? [:] }
    static func set(_ ids: [String]?, at path: String) {
        var orders = all
        orders[path] = ids
        Prefs.d.set(orders, forKey: Scope.key("collectionOrder"))
    }
    // Numbered books first, by series and number. The rest stay as the server had them.
    static func standard(_ books: [Item]) -> [Item] {
        func series(_ b: Item) -> (name: String, number: Double)? {
            guard let parts = b.place?.components(separatedBy: " · Book "), parts.count == 2, let n = Double(parts[1]) else { return nil }
            return (parts[0], n)
        }
        return books.enumerated().sorted { a, b in
            switch (series(a.element), series(b.element)) {
            case let (x?, y?):
                if x.name != y.name { return x.name.localizedStandardCompare(y.name) == .orderedAscending }
                return x.number != y.number ? x.number < y.number : a.offset < b.offset
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
    }
    // Books added since you set an order go at the end.
    static func sorted(_ books: [Item], at path: String) -> [Item] {
        let base = standard(books)
        guard let saved = all[path] else { return base }
        let place = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return base.enumerated().sorted {
            (place[$0.element.id] ?? saved.count + $0.offset) < (place[$1.element.id] ?? saved.count + $1.offset)
        }.map(\.element)
    }
}

struct ReorderSheet: View {
    let path: String
    @State var books: [Item]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(books) { book in
                        HStack(spacing: 12) {
                            Cover(book: book).frame(width: 44)
                            VStack(alignment: .leading) {
                                Text(book.title).lineLimit(2)
                                if let place = book.place { Text(place).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    .onMove { from, to in
                        books.move(fromOffsets: from, toOffset: to)
                        CollectionOrder.set(books.map(\.id), at: path)
                    }
                } footer: { Text("Drag the handles. This order is kept on this \(UIDevice.current.model).") }
                Button("Use series order") {
                    CollectionOrder.set(nil, at: path)
                    books = CollectionOrder.standard(books)
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
