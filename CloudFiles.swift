import Foundation

// Carries linked ebooks and finished transcripts between devices through the app's iCloud container.
// Which book each file belongs to travels with the rest of the settings (CloudSync).
@MainActor enum CloudFiles {
    private static var running = false
    private static var again = false

    static func sync() {
        if running { again = true; return }
        running = true
        var linked: Set<String> = []
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key == "ebooks" || key.hasPrefix("ebooks@") {
            linked.formUnion((value as? [String: String] ?? [:]).values)
        }
        let gone = Set(UserDefaults.standard.stringArray(forKey: "ebookGone") ?? [])
        let download = !Mode.offline
        Task {
            // A file still on its way down is checked again for a couple of minutes.
            for _ in 0..<24 {
                let (arrived, waiting) = await Task.detached(priority: .utility) {
                    mirror(linked: linked.subtracting(gone), gone: gone, download: download)
                }.value
                if arrived { EbookLibrary.shared.reload() }
                if !waiting { break }
                try? await Task.sleep(for: .seconds(5))
            }
            running = false
            if again { again = false; sync() }
        }
    }

    // Off the main thread: reaching iCloud can be slow.
    private nonisolated static func mirror(linked: Set<String>, gone: Set<String>, download: Bool) -> (arrived: Bool, waiting: Bool) {
        let fm = FileManager.default
        // Nil when you're not signed in to iCloud, or in a build without iCloud.
        guard let container = fm.url(forUbiquityContainerIdentifier: nil) else { return (false, false) }
        let cloud = container.appending(path: "ebooks")
        let local = URL.applicationSupportDirectory.appending(path: "ebooks")
        try? fm.createDirectory(at: cloud, withIntermediateDirectories: true)
        try? fm.createDirectory(at: local, withIntermediateDirectories: true)

        for name in gone {
            try? fm.removeItem(at: local.appending(path: name))
            var error: NSError?
            let target = cloud.appending(path: name)
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forDeleting, error: &error) { url in
                try? fm.removeItem(at: url)
            }
        }
        var arrived = false, waiting = false
        for name in linked {
            let here = local.appending(path: name), there = cloud.appending(path: name)
            let listed = fm.fileExists(atPath: there.path) || fm.fileExists(atPath: cloud.appending(path: "." + name + ".icloud").path)
            if fm.fileExists(atPath: here.path) {
                if !listed { copy(there, from: here) }
            } else if download {
                try? fm.startDownloadingUbiquitousItem(at: there)
                let status = try? URL(fileURLWithPath: there.path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
                if status == .current {
                    copy(here, from: there)
                    arrived = true
                } else {
                    waiting = true
                }
            }
        }
        return (arrived, waiting)
    }

    // Copies by way of a temporary file, so a half-written ebook is never left behind.
    private nonisolated static func copy(_ destination: URL, from source: URL) {
        let fm = FileManager.default
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], writingItemAt: destination, options: .forReplacing,
                                       error: &error) { from, to in
            let temporary = fm.temporaryDirectory.appending(path: UUID().uuidString)
            do {
                try fm.copyItem(at: from, to: temporary)
                try? fm.removeItem(at: to)
                try fm.moveItem(at: temporary, to: to)
            } catch { try? fm.removeItem(at: temporary) }
        }
    }
}
