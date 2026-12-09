import SwiftUI
import Network

enum Prefs {
    static let d = UserDefaults.standard
    static func register() {
        d.register(defaults: ["cellStream": true, "cellQuality": 0, "cellDownloads": false, "skipBack": 15,
                              "skipForward": 30, "rewind": 0, "speed": 1.0, "syncProgress": true])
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
    @AppStorage("highlight") private var highlight = "Orange"
    @AppStorage("coverSize") private var coverSize = 150.0
    @AppStorage("boost") private var boost = 1.0
    @AppStorage("level") private var level = false
    @AppStorage("spatial") private var spatial = false
    @State private var libraries: [Library] = []
    @State private var confirm: String?

    private var used: String {
        let files = FileManager.default.enumerator(at: Downloads.root, includingPropertiesForKeys: [.fileSizeKey])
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
                }
            }
            Section("Customize") {
                Picker("Accent color", selection: $accent) { ForEach(palette.keys.sorted(), id: \.self) { Text($0) } }
                Picker("Secondary color", selection: $highlight) { ForEach(palette.keys.sorted(), id: \.self) { Text($0) } }
                Picker("Cover size", selection: $coverSize) { Text("Small").tag(100.0); Text("Medium").tag(150.0); Text("Large").tag(220.0) }
            }
            Section("Mobile data") {
                Toggle("Stream on mobile data", isOn: $cellStream)
                if cellStream {
                    Picker("Streaming quality", selection: $quality) {
                        Text("Original").tag(0)
                        ForEach([128, 96, 64], id: \.self) { Text("\($0) kbps").tag($0) }
                    }
                }
                Toggle("Download on mobile data", isOn: $cellDownloads)
            }
            Section("Playback") {
                Picker("Skip back", selection: $back) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }
                Picker("Skip forward", selection: $forward) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }
                Picker("Rewind after pausing", selection: $rewind) { ForEach([0, 5, 10, 30], id: \.self) { Text($0 == 0 ? "Off" : "\($0) s").tag($0) } }
                Picker("Speed", selection: Binding(get: { player.speed }, set: { player.setSpeed($0) })) {
                    ForEach([0.8, 1, 1.15, 1.25, 1.5, 1.75, 2] as [Float], id: \.self) { Text("\($0.formatted())×").tag($0) }
                }
                Toggle("Sync progress with Plex", isOn: $sync)
            }
            Section("Sound") {
                Picker("Volume boost", selection: $boost) {
                    Text("Off").tag(1.0); Text("Low").tag(1.5); Text("Medium").tag(2.0); Text("High").tag(3.0)
                }
                Toggle("Even out volume", isOn: $level)
                Toggle("Spatial audio", isOn: $spatial)
            }
            .onChange(of: "\(boost) \(level) \(spatial)") { player.reload() }
            Section("Downloads") {
                LabeledContent("Storage used", value: used)
                Button("Remove all downloads", role: .destructive) { confirm = "Remove all downloads" }
            }
            Section("Server") {
                ForEach(libraries) { l in
                    Button {
                        guard l.id != plex.library else { return }
                        player.stop(); plex.choose(l); plex.revision += 1
                    } label: {
                        HStack {
                            Text(l.title).foregroundStyle(.primary); Spacer()
                            if l.id == plex.library { Image(systemName: "checkmark") }
                        }
                    }
                }
                Button("Refresh library") { plex.revision += 1 }
                Button("Change server") { confirm = "Change server" }
                Button("Sign out", role: .destructive) { confirm = "Sign out" }
            }
        }
        .navigationTitle("Settings")
        .task { libraries = (try? await plex.libraries()) ?? [] }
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
