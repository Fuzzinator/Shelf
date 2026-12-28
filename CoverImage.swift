import SwiftUI
import UIKit

// Cover art, kept decoded in memory, so scrolling back to a book doesn't load and decode it again.
enum CoverCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 80_000_000
        return cache
    }()

    // A downloaded cover can be replaced under the same name, so its date is part of the key.
    static func key(_ url: URL) -> String {
        guard url.isFileURL else { return url.absoluteString }
        let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.absoluteString)-\(changed)"
    }

    static func load(_ url: URL, key: String) async -> UIImage? {
        var data: Data?
        if url.isFileURL {
            data = await Task.detached { try? Data(contentsOf: url) }.value
        } else if let answer = try? await URLSession.shared.data(from: url),
                  (answer.1 as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true {
            data = answer.0
        }
        guard let data else { return nil }
        let image = await Task.detached { () -> UIImage? in
            guard let full = UIImage(data: data) else { return nil }
            // Some servers send the original art, far bigger than a tile needs.
            let side = max(full.size.width, full.size.height) * full.scale
            if side > 700 {
                let shrink = 600 / side
                return full.preparingThumbnail(of: CGSize(width: full.size.width * full.scale * shrink,
                                                          height: full.size.height * full.scale * shrink))
            }
            return full.preparingForDisplay() ?? full
        }.value
        if let image { images.setObject(image, forKey: key as NSString, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)) }
        return image
    }
}

struct CoverImage: View {
    let url: URL?
    @State private var loaded: (key: String, image: UIImage)?

    var body: some View {
        let key = url.map(CoverCache.key) ?? ""
        ZStack {
            if let image = CoverCache.images.object(forKey: key as NSString) ?? (loaded?.key == key ? loaded?.image : nil) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "book.closed").font(.title).foregroundStyle(.secondary)
            }
        }
        .task(id: key) {
            guard let url, CoverCache.images.object(forKey: key as NSString) == nil else { return }
            if let image = await CoverCache.load(url, key: key) { loaded = (key, image) }
        }
    }
}
