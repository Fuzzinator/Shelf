import SwiftUI
import Network

enum Prefs {
    static let d = UserDefaults.standard
    static func register() {
        d.register(defaults: ["cellStream": true, "cellQuality": 0, "cellDownloads": false, "skipBack": 15,
                              "skipForward": 30, "rewind": 0, "speed": 1.0, "syncProgress": true,
                              "downloadQuality": 0, "removeFinished": false])
    }
}

// Tracks whether the phone is on mobile data (or a hotspot).
final class Net {
    static let shared = Net()
    private(set) var expensive = false
    var changed: (() -> Void)?
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self, self.expensive != path.isExpensive else { return }
                self.expensive = path.isExpensive
                self.changed?()
            }
        }
        monitor.start(queue: .global())
    }
}

struct SettingsView: View {
    @Environment(Plex.self) private var plex
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("theme") private var theme = "system"
    @AppStorage("cellStream") private var cellStream = true
    @AppStorage("cellQuality") private var quality = 0
    @AppStorage("cellDownloads") private var cellDownloads = false
    @AppStorage("skipBack") private var back = 15
    @AppStorage("skipForward") private var forward = 30
    @AppStorage("rewind") private var rewind = 0
    @AppStorage("syncProgress") private var sync = true
    @AppStorage("accent") private var accent = "Plum"
    @AppStorage("coverSize") private var coverSize = 150.0
    @AppStorage("finishMinutes") private var finishMinutes = 3
    @AppStorage("boost") private var boost = 1.0
    @AppStorage("level") private var level = false
    @AppStorage("spatial") private var spatial = false
    @AppStorage("downloadQuality") private var downloadQuality = 0
    @AppStorage("removeFinished") private var removeFinished = false
    @State private var adding = false
    @State private var confirm: String?

    private var used: String {
        let files = FileManager.default.enumerator(at: Downloads.store, includingPropertiesForKeys: [.fileSizeKey])
        var total = 0
        while let url = files?.nextObject() as? URL { total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return Int64(total).formatted(.byteCount(style: .file))
    }

    var body: some View {
        Form {
            if plex.isOwner { Section { NavigationLink("Suggested collections") { SuggestedView() }; NavigationLink("Fix matches") { FixAllView() } } }
            Section("Appearance") {
                Picker("Theme", selection: $theme) {
                    Text("Match system").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark")
                }.accentRefresh()
                VStack(alignment: .leading) { Text("Accent color"); ColorRow(selection: $accent) }
                Picker("Cover size", selection: $coverSize) { Text("Small").tag(100.0); Text("Medium").tag(150.0); Text("Large").tag(220.0) }.accentRefresh()
            }
            Section("Mobile data") {
                Toggle("Stream on mobile data", isOn: $cellStream)
                if cellStream {
                    Picker("Streaming quality", selection: $quality) {
                        Text("Original").tag(0)
                        ForEach([128, 96, 64], id: \.self) { Text("\($0) kbps").tag($0) }
                    }.accentRefresh()
                }
            }
            Section("Playback") {
                Picker("Skip back", selection: $back) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }.accentRefresh()
                Picker("Skip forward", selection: $forward) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }.accentRefresh()
                Picker("Rewind after pausing", selection: $rewind) { ForEach([0, 5, 10, 30], id: \.self) { Text($0 == 0 ? "Off" : "\($0) s").tag($0) } }.accentRefresh()
                Picker("Speed", selection: Binding(get: { player.speed }, set: { player.setSpeed($0) })) {
                    ForEach([0.8, 1, 1.15, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { Text("\($0.formatted())×").tag($0) }
                }.accentRefresh()
                Toggle("Sync progress with Plex", isOn: $sync)
                Picker("Count as finished with", selection: $finishMinutes) {
                    ForEach([1, 2, 3, 5, 10], id: \.self) { Text("\($0) min left").tag($0) }
                }.accentRefresh()
            }
            Section("Sound") {
                Picker("Volume boost", selection: $boost) {
                    Text("Off").tag(1.0); Text("Low").tag(1.5); Text("Medium").tag(2.0); Text("High").tag(3.0)
                }.accentRefresh()
                Toggle("Even out volume", isOn: $level)
                Toggle("Spatial audio", isOn: $spatial)
            }
            .onChange(of: "\(boost) \(level) \(spatial)") { player.reload() }
            Section {
                Picker("Download quality", selection: $downloadQuality) {
                    Text("Original file").tag(0)
                    ForEach([128, 96, 64], id: \.self) { Text("Smaller · \($0) kbps").tag($0) }
                }.accentRefresh()
                Toggle("Download on mobile data", isOn: $cellDownloads)
                Toggle("Remove after finishing", isOn: $removeFinished)
                LabeledContent("Downloaded books", value: "\(downloads.saved.count)")
                LabeledContent("Storage used", value: used)
                Button("Remove all downloads", role: .destructive) { confirm = "Remove all downloads" }
            } header: { Text("Downloads") } footer: {
                Text(downloadQuality == 0
                     ? "Downloads are an exact copy of the file on your server."
                     : "Your Plex server converts each file to a smaller MP3 while downloading. At \(downloadQuality) kbps, an hour of audio is about \(downloadQuality * 450 / 1000) MB. Applies to new downloads; books already downloaded keep their current version.")
            }
            Section {
                ForEach(plex.sources) { s in
                    Button { switchLibrary(to: s, plex: plex, player: player, downloads: downloads) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(s.libraryTitle).foregroundStyle(.primary)
                                Text(s.serverName).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if s.id == plex.sourceID { Image(systemName: "checkmark") }
                        }
                    }
                    .swipeActions { if s.id != plex.sourceID { Button("Remove", role: .destructive) { plex.sources.removeAll { $0.id == s.id } } } }
                }
                Button("Add a library or server") { adding = true }
            } header: { Text("Libraries") } footer: {
                Text("Each server keeps its own listening positions and downloads on this phone. Swipe left to remove a library; its downloads stay in case you add it again.")
            }
            Section("Account") {
                Button("Refresh library") { plex.revision += 1 }
                Button("Sign out", role: .destructive) { confirm = "Sign out" }
            }
        }
        .navigationTitle("Settings")
        .tint(palette[accent])
        .sheet(isPresented: $adding) { AddSourceView() }
        .confirmationDialog(confirm ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { action in
            Button(action, role: .destructive) { run(action) }
        } message: { Text($0 == "Remove all downloads" ? "Downloaded audio is deleted from this phone." : "This also removes downloads and saved positions from this phone.") }
    }
    private func run(_ action: String) {
        if action == "Remove all downloads" { downloads.removeAll(); return }
        player.stop(); downloads.removeAll(); player.marks = [:]; player.persist()
        if action == "Sign out" { plex.signOut() } else { plex.changeServer() }
    }
}

// Menu pickers keep the color they were drawn with, so redraw them when the accent color changes.
struct AccentRefresh: ViewModifier {
    @AppStorage("accent") private var accent = "Plum"
    func body(content: Content) -> some View { content.id(accent) }
}
extension View { func accentRefresh() -> some View { modifier(AccentRefresh()) } }

// Plex book ids are only unique within one server, so everything saved per book (positions, finished marks,
// listen logs, downloads) is kept apart per server. The first server keeps the original names, so nothing
// saved before multi-server support moves.
enum Scope {
    static var server = name(for: UserDefaults.standard.string(forKey: "server") ?? "")   // "" for the first server
    static func name(for serverID: String) -> String {
        guard !serverID.isEmpty else { return "" }
        let first = UserDefaults.standard.string(forKey: "firstServer") ?? {
            UserDefaults.standard.set(serverID, forKey: "firstServer"); return serverID
        }()
        return serverID == first ? "" : String(serverID.prefix(16))
    }
    static func key(_ k: String) -> String { server.isEmpty ? k : "\(k)@\(server)" }
}
