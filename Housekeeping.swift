import SwiftUI

// Talehold's own vibrations, so Settings › Appearance › Reduce Haptics can turn them off in one place.
// Standard iOS controls (sliders, pickers, toggles) follow the iPhone's System Haptics setting instead.
@MainActor enum Haptics {
    static var on: Bool { !Prefs.d.bool(forKey: "reduceHaptics") }
    static func selection(_ generator: UISelectionFeedbackGenerator) { if on { generator.selectionChanged() } }
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        if on { UIImpactFeedbackGenerator(style: style).impactOccurred() }
    }
    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        if on { UINotificationFeedbackGenerator().notificationOccurred(type) }
    }
}

// What is kept on the phone besides downloaded audio, how much room it takes, and clearing the parts that can be rebuilt.
enum StorageTools {
    struct Sizes { var downloads: Int64 = 0, transcriptions: Int64 = 0, images: Int64 = 0, metadata: Int64 = 0 }

    // Bytes in a file, or in everything inside a folder.
    static func size(of url: URL) -> Int64 {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return 0 }
        if !isFolder.boolValue { return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL { total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    // Text written out from audiobooks: live text, jobs in progress, and finished whole-book text.
    static func transcriptionBytes() -> Int64 {
        let support = URL.applicationSupportDirectory
        var total = size(of: support.appending(path: "live")) + size(of: support.appending(path: "transcribing"))
        let ebooks = support.appending(path: "ebooks")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: ebooks.path)) ?? [] where name.hasSuffix(".taleholdtranscript") {
            total += size(of: ebooks.appending(path: name))
        }
        return total
    }

    // Things Talehold learned about your books and can learn again: chapter lists, file lists for finding series,
    // and the short list Siri uses. Never positions, bookmarks, edits, downloads or text.
    static func metadataFiles() -> [URL] {
        let support = URL.applicationSupportDirectory
        var found = [support.appending(path: "chapters")]
        for (folder, prefix) in [(support, "catalog-"), (URL.cachesDirectory, "paths-")] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            found += names.filter { $0.hasPrefix(prefix) }.map { folder.appending(path: $0) }
        }
        return found
    }

    static func measure() -> Sizes {
        Sizes(downloads: size(of: Downloads.store),
              transcriptions: transcriptionBytes(),
              images: Int64(URLCache.shared.currentDiskUsage),
              metadata: metadataFiles().reduce(0) { $0 + size(of: $1) })
    }

    // Covers and other pictures already loaded. They are fetched again when needed.
    static func clearImageCache() { URLCache.shared.removeAllCachedResponses(); CoverCache.images.removeAllObjects() }
    static func clearMetadata() {
        for url in metadataFiles() { try? FileManager.default.removeItem(at: url) }
    }
}

// Settings › Storage: where the space goes, and clearing what can be rebuilt.
struct StorageSettings: View {
    @Environment(LibraryStore.self) private var store
    @State private var sizes = StorageTools.Sizes()
    @State private var confirmMetadata = false
    private func fmt(_ n: Int64) -> String { n.formatted(.byteCount(style: .file)) }

    var body: some View {
        Form {
            Section {
                NavigationLink { StorageView() } label: { LabeledContent("Downloads", value: fmt(sizes.downloads)) }
                NavigationLink { EbookSettings() } label: { LabeledContent("Transcriptions", value: fmt(sizes.transcriptions)) }
            } header: { Text("Books on this iPhone") } footer: {
                Text("Downloads are the audiobooks you saved to listen offline. Transcriptions are text Talehold has written out from the audio, for reading along and for Snap to Sentences.")
            }
            Section {
                LabeledContent("Image cache", value: fmt(sizes.images))
                Button("Clear Cache") { StorageTools.clearImageCache(); measure() }
                    .disabled(sizes.images == 0)
            } header: { Text("Cache") } footer: {
                Text("Covers Talehold has already loaded, kept so they appear right away. Clearing them frees the space, and covers load again as you browse. Downloaded books keep their own covers.")
            }
            Section {
                LabeledContent("Metadata", value: fmt(sizes.metadata))
                Button("Clear Metadata", role: .destructive) { confirmMetadata = true }
                    .disabled(sizes.metadata == 0)
            } header: { Text("Metadata") } footer: {
                Text("Chapter lists, the file lists Talehold uses to find series, and the book list Siri uses. They are loaded again from your server. Your positions, bookmarks, edits, downloads and text are not touched.")
            }
        }
        .navigationTitle("Storage").navigationBarTitleDisplayMode(.inline)
        .task { sizes = await Task.detached { StorageTools.measure() }.value }
        .confirmationDialog("Clear metadata?", isPresented: $confirmMetadata, titleVisibility: .visible) {
            Button("Clear Metadata", role: .destructive) {
                StorageTools.clearMetadata()
                store.revision += 1   // loads the library again, which rebuilds what it can
                measure()
            }
        } message: {
            Text("Talehold loads this again from your server, so it needs a connection. Books you downloaded as smaller copies get their chapters back the next time you play them online.")
        }
    }

    // Measures again off the main thread, after something was cleared.
    private func measure() {
        Task { sizes = await Task.detached { StorageTools.measure() }.value }
    }
}
