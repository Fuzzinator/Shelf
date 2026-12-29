import SwiftUI

// Sizes, free space, and making room. Downloads can be several gigabytes each, so these help you see where
// the space went, and can clear finished books on their own when the phone runs low.
extension Downloads {
    // Bytes in a book's downloaded files.
    nonisolated static func bytes(_ id: String) -> Int64 {
        let files = FileManager.default.enumerator(at: folder(id), includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let url = files?.nextObject() as? URL { total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }
    // What iOS says it could free up for something important, which is more than what's plainly unused.
    nonisolated static var freeBytes: Int64 {
        (try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
    }
    nonisolated static var capacityBytes: Int64 {
        Int64((try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity ?? 0)
    }
    // About how big a download will be: the files' own sizes, or length times bitrate for a smaller copy.
    nonisolated static func expectedBytes(_ tracks: [Item], kbps: Int) -> Int64 {
        if kbps > 0 { return Int64(tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 } * Double(kbps) * 125) }
        return tracks.reduce(0) { $0 + ($1.Media?.first?.Part.first?.size ?? 0) }
    }

    // Finished books, the ones listened to longest ago first. Never the one playing or downloading.
    func finishedBooks(_ player: Player) -> [SavedBook] {
        saved.values
            .filter { player.finished($0.book) && $0.book.id != player.book?.id && active[$0.book.id] == nil }
            .sorted { (player.marks[$0.book.id]?.date ?? .distantPast) < (player.marks[$1.book.id]?.date ?? .distantPast) }
    }
    // Removes finished books, oldest first, until there's `target` bytes free or none are left.
    @discardableResult func freeUpSpace(_ player: Player, until target: Int64) -> (count: Int, bytes: Int64) {
        var free = Self.freeBytes, count = 0, gained: Int64 = 0
        for saved in finishedBooks(player) where free < target {
            let size = Self.bytes(saved.book.id)
            remove(saved.book.id)
            free += size; gained += size; count += 1
        }
        return (count, gained)
    }
    // If "Free up space automatically" is on and the phone is running low, makes room. `extra` is a download about to start.
    func trimIfLow(_ player: Player, extra: Int64 = 0) {
        guard Prefs.d.bool(forKey: "autoClean") else { return }
        let floor = Int64(Prefs.d.integer(forKey: "autoCleanGB")) * 1_000_000_000
        freeUpSpace(player, until: floor + extra)
    }
}

struct StorageView: View {
    @Environment(Downloads.self) private var downloads
    @Environment(Player.self) private var player
    @AppStorage("autoClean") private var autoClean = false
    @AppStorage("autoCleanGB") private var autoCleanGB = 5
    @State private var sizes: [String: Int64] = [:]
    @State private var free = Downloads.freeBytes
    @State private var sort = "Largest first"
    @State private var selection = Set<String>()
    @State private var editing = EditMode.inactive
    @State private var confirmFinished = false
    @State private var confirmSelected = false

    private func size(_ b: String) -> Int64 { sizes[b] ?? 0 }
    private var total: Int64 { sizes.values.reduce(0, +) }
    private var finished: [SavedBook] { downloads.finishedBooks(player) }
    private var finishedBytes: Int64 { finished.reduce(0) { $0 + size($1.book.id) } }
    private func fmt(_ n: Int64) -> String { n.formatted(.byteCount(style: .file)) }
    private var books: [SavedBook] {
        let all = Array(downloads.saved.values)
        switch sort {
        case "Least recently played":
            return all.sorted { (player.marks[$0.book.id]?.date ?? .distantPast) < (player.marks[$1.book.id]?.date ?? .distantPast) }
        case "Title": return all.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
        default: return all.sorted { size($0.book.id) > size($1.book.id) }
        }
    }

    var body: some View {
        List(selection: $selection) {
            Section {
                bar
                LabeledContent("Downloads on this server", value: fmt(total))
                LabeledContent("Free on this iPhone", value: fmt(free))
            }
            Section {
                Toggle("Free up space automatically", isOn: $autoClean)
                if autoClean {
                    Picker("When less than", selection: $autoCleanGB) {
                        ForEach([1, 2, 5, 10], id: \.self) { Text("\($0) GB free").tag($0) }
                    }.accentRefresh()
                }
            } header: { Text("Automatic") } footer: {
                Text("When the phone is running low, finished books are removed, the ones you listened to longest ago first, never the one you’re playing. It checks when you open Talehold and before each download.")
            }
            Section {
                Button { confirmFinished = true } label: {
                    HStack {
                        Text("Remove finished books")
                        Spacer()
                        if !finished.isEmpty { Text("\(finished.count) · \(fmt(finishedBytes))").foregroundStyle(.secondary) }
                    }
                }.disabled(finished.isEmpty)
            }
            Section {
                ForEach(books, id: \.book.id) { saved in
                    HStack(spacing: 12) {
                        Cover(book: saved.book).frame(width: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(saved.book.title).lineLimit(2)
                            HStack(spacing: 6) {
                                Text(saved.book.author).lineLimit(1)
                                if player.finished(saved.book) { Text("Finished").foregroundStyle(.tint) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(sizes[saved.book.id] == nil ? "" : fmt(size(saved.book.id))).font(.callout).foregroundStyle(.secondary)
                    }
                    .tag(saved.book.id)
                    .swipeActions { Button("Remove", role: .destructive) { remove([saved.book.id]) } }
                }
            } header: {
                HStack {
                    Text("Downloaded books")
                    Spacer()
                    Menu {
                        Picker("Sort by", selection: $sort) {
                            ForEach(["Largest first", "Least recently played", "Title"], id: \.self) { Text($0) }
                        }
                    } label: { Label(sort, systemImage: "arrow.up.arrow.down").font(.caption).textCase(nil) }
                }
            } footer: {
                if downloads.saved.isEmpty { Text("Nothing is downloaded yet.") }
            }
        }
        .navigationTitle("Storage").navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, $editing)
        .toolbar {
            if !downloads.saved.isEmpty { ToolbarItem(placement: .topBarTrailing) { EditButton() } }
            ToolbarItem(placement: .bottomBar) {
                if editing.isEditing { Button("Remove \(selection.count) selected", role: .destructive) { confirmSelected = true }.disabled(selection.isEmpty) }
            }
        }
        .confirmationDialog("Remove \(finished.count) finished books?", isPresented: $confirmFinished, titleVisibility: .visible) {
            Button("Remove and free \(fmt(finishedBytes))", role: .destructive) { remove(finished.map(\.book.id)) }
        } message: { Text("They’re deleted from this phone. You can download them again any time.") }
        .confirmationDialog("Remove \(selection.count) downloads?", isPresented: $confirmSelected, titleVisibility: .visible) {
            Button("Remove and free \(fmt(selection.reduce(0) { $0 + size($1) }))", role: .destructive) { remove(Array(selection)); selection = [] }
        } message: { Text("They’re deleted from this phone. You can download them again any time.") }
        .task(id: downloads.saved.count) {
            let ids = Array(downloads.saved.keys)
            sizes = await Task.detached { Dictionary(uniqueKeysWithValues: ids.map { ($0, Downloads.bytes($0)) }) }.value
            free = Downloads.freeBytes
        }
    }

    private func remove(_ ids: [String]) {
        ids.forEach { downloads.remove($0); sizes[$0] = nil }
        free = Downloads.freeBytes
    }

    // Downloads, everything else, and free space, on one bar.
    private var bar: some View {
        let capacity = max(Double(Downloads.capacityBytes), 1)
        let mine = Double(total) / capacity
        let other = max(capacity - Double(free) - Double(total), 0) / capacity
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    Capsule().fill(.tint).frame(width: max(geo.size.width * mine, mine > 0 ? 4 : 0))
                    Capsule().fill(Color.secondary.opacity(0.5)).frame(width: geo.size.width * other)
                    Capsule().fill(Color.secondary.opacity(0.15))
                }
            }.frame(height: 12)
            HStack(spacing: 14) {
                legend(.accentColor, "Talehold")
                legend(Color.secondary.opacity(0.5), "Everything else")
                legend(Color.secondary.opacity(0.15), "Free")
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }
    private func legend(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 8, height: 8); Text(name) }
    }
}
