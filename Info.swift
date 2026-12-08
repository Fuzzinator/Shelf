import SwiftUI

struct FileInfo: Decodable {
    struct Medium: Decodable {
        var container, audioCodec: String?
        var bitrate, audioChannels: Int?
        var Part: [FilePart]?
    }
    struct FilePart: Decodable { var file: String?; var size: Int?; var Stream: [Audio]? }
    struct Audio: Decodable { var samplingRate: Int? }
    var title, parentTitle, grandparentTitle, parentRatingKey: String?
    var index, duration, addedAt: Int?
    var Media: [Medium]?

    var rows: [(String, String)] {
        let m = Media?.first, p = m?.Part?.first
        let all: [(String, String?)] = [
            ("Title", title), ("Album", parentTitle), ("Artist", grandparentTitle),
            ("Track", index.map(String.init)),
            ("Duration", duration.map { clock(Double($0) / 1000) }),
            ("File", p?.file),
            ("Size", p?.size.map { Int64($0).formatted(.byteCount(style: .file)) }),
            ("Container", m?.container), ("Codec", m?.audioCodec),
            ("Bitrate", m?.bitrate.map { "\($0) kbps" }),
            ("Channels", m?.audioChannels.map(String.init)),
            ("Sample rate", p?.Stream?.compactMap(\.samplingRate).first.map { "\($0) Hz" }),
            ("Added", addedAt.map { Date(timeIntervalSince1970: Double($0)).formatted(date: .abbreviated, time: .shortened) })]
        return all.compactMap { name, value in value.map { (name, $0) } }
    }
}

struct InfoView: View {
    @Environment(Plex.self) private var plex
    @Environment(\.dismiss) private var dismiss
    let track: Item
    @State private var rows: [(String, String)] = []
    @State private var bookID: String?
    @State private var fileName = ""
    @State private var status: String? = "Loading…"

    var body: some View {
        NavigationStack {
            List {
                if let status { Text(status) }
                if let bookID { MatchSection(bookID: bookID, fileName: fileName) }
                ForEach(rows, id: \.0) { name, value in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.caption).foregroundStyle(.secondary)
                        Text(value).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("File info").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task {
            do { let file = try await plex.info(track.id); bookID = file?.parentRatingKey; fileName = ((file?.Media?.first?.Part?.first?.file ?? "") as NSString).lastPathComponent; rows = file?.rows ?? []; status = rows.isEmpty ? "No info found." : nil }
            catch { status = "Connect to your server to see file info." }
        }
    }
}
