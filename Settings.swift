import SwiftUI
import AppIntents
import Network

enum Prefs {
    static let d = UserDefaults.standard
    static func register() {
        d.register(defaults: ["cellStream": true, "cellQuality": 0, "cellDownloads": false, "skipBack": 15,
                              "skipForward": 30, "speed": 1.0, "syncProgress": true,
                              "chapterTime": false, "lockTimeLeft": false, "lockSlider": true,
                              "autoRewindResume": true, "autoRewindInterrupt": 3, "snapSentences": false,
                              "autoRefresh": true, "reduceHaptics": false,
                              "downloadQuality": 0, "removeFinished": false, "offline": false, "lowData": false,
                              "autoNext": false, "autoNextAt": 90, "autoClean": false, "autoCleanGB": 5])
    }
}

// Offline mode: Talehold never touches the network; only downloaded books show and play.
// Low data mode: smaller streams and covers, no downloads on mobile data, and no big background fetches.
// iPhone's own Low Data Mode turns on Talehold's too.
enum Mode {
    static var offline: Bool { Prefs.d.bool(forKey: "offline") }
    static var lowData: Bool { Prefs.d.bool(forKey: "lowData") || Net.shared.constrained }
    static let lowDataKbps = 64
}
struct OfflineError: LocalizedError {
    var errorDescription: String? { "Offline mode is on. Turn it off in Settings to connect." }
}

// Watches the connection: whether there is one, whether it's mobile data (or a hotspot),
// and whether iPhone's Low Data Mode is on.
@Observable final class Net {
    static let shared = Net()
    private(set) var online = true
    private(set) var expensive = false
    private(set) var constrained = false
    private(set) var generation = 0     // goes up whenever the connection changes (Wi‑Fi, mobile data, on or off)
    private var link = ""
    @ObservationIgnored var changed: (() -> Void)?   // when the streaming quality should change
    @ObservationIgnored private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                let quality = self.expensive != path.isExpensive || self.constrained != path.isConstrained
                let kind = path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
                if self.link != kind || self.online != (path.status == .satisfied) {
                    Log.info(.network, "Connection changed: \(path.status == .satisfied ? "online" : "offline"), \(kind)\(path.isExpensive ? ", mobile data or hotspot" : "")\(path.isConstrained ? ", Low Data Mode" : "")")
                    self.link = kind; self.generation += 1
                }
                if self.online != (path.status == .satisfied) { self.online = path.status == .satisfied }
                if self.expensive != path.isExpensive { self.expensive = path.isExpensive }
                if self.constrained != path.isConstrained { self.constrained = path.isConstrained }
                if quality { self.changed?() }
            }
        }
        monitor.start(queue: .global())
    }
}

// Settings, ordered by how often each part is reached for: the library you're in, the connection switches
// you flip on the go, then the everyday listening settings, then Advanced (setup you rarely touch, server
// tools and the log), then account, and support at the bottom.
struct SettingsView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @AppStorage("offline") private var offline = false
    @AppStorage("lowData") private var lowData = false
    @AppStorage("skipBack") private var back = 15
    @AppStorage("skipForward") private var forward = 30
    @AppStorage("cellStream") private var cellStream = true
    @AppStorage("theme") private var theme = "system"
    @AppStorage("simpleView") private var simple = false
    @State private var signingOut = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $simple) { SettingLabel("Simple view", symbol: "textformat.size", color: .green) }
                NavigationLink { AccessibilitySettings() } label: { SettingLabel("Accessibility", symbol: "accessibility", color: .blue) }
            } footer: {
                Text("Simple view keeps only what you need to listen: your current book, your library, large Play and Pause buttons and larger text. Everything else is hidden, not deleted. Turn it off here to get it all back.")
            }
            if !simple || store.sources.count > 1 {
            Section {
                NavigationLink { LibrariesSettings() } label: {
                    HStack(spacing: 12) {
                        SettingIcon(symbol: "books.vertical.fill", color: .accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Libraries").font(.headline)
                            Text(["Current: " + (store.current?.libraryTitle ?? "Library"), store.current?.serverName ?? ""]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            }
            if !simple {
            Section {
                NavigationLink { StatsView() } label: { SettingLabel("Listening stats", symbol: "chart.bar.fill", color: .red) }
            }
            Section {
                Toggle(isOn: $offline) { SettingLabel("Offline mode", symbol: "icloud.slash.fill", color: .gray) }
                Toggle(isOn: $lowData) { SettingLabel("Low data mode", symbol: "arrow.down.circle.fill", color: .green) }
            } header: { Text("Connection") } footer: {
                Text("Offline mode shows and plays only downloaded books, and syncs your progress when you turn it off. Low data mode uses less data on every network."
                     + (Net.shared.constrained && !lowData ? " Your iPhone’s Low Data Mode is on, so Talehold is already saving data." : ""))
            }
            Section {
                NavigationLink { PlaybackSettings() } label: {
                    SettingLabel("Playback", symbol: "play.fill", color: .orange, detail: "\(back) s · \(forward) s")
                }
                NavigationLink { EbookSettings() } label: {
                    SettingLabel("Ebooks", symbol: "book.closed.fill", color: .indigo,
                                 detail: EbookLibrary.shared.files.isEmpty ? nil : "\(EbookLibrary.shared.files.count)")
                }
                NavigationLink { ReadingListSettings() } label: {
                    SettingLabel("Reading list", symbol: "list.star", color: .brown,
                                 detail: ReadingList.shared.ids.isEmpty ? nil : "\(ReadingList.shared.ids.count)")
                }
                NavigationLink { DownloadSettings() } label: {
                    SettingLabel("Downloads", symbol: "arrow.down.to.line", color: .blue, detail: downloads.saved.isEmpty ? nil : "\(downloads.saved.count)")
                }
                NavigationLink { StreamingSettings() } label: {
                    SettingLabel("Streaming", symbol: "antenna.radiowaves.left.and.right", color: .teal,
                                 detail: lowData ? "Low data" : cellStream ? nil : "Wi‑Fi only")
                }
                NavigationLink { SoundSettings() } label: { SettingLabel("Sound", symbol: "speaker.wave.2.fill", color: .pink) }
                NavigationLink { AppearanceSettings() } label: {
                    SettingLabel("Appearance", symbol: "paintbrush.fill", color: .indigo, detail: ["light": "Light", "dark": "Dark"][theme] ?? "System")
                }
            }
            Section {
                NavigationLink { SiriSettings() } label: { SettingLabel("Siri & Shortcuts", symbol: "waveform", color: .purple) }
                NavigationLink { WidgetSettings() } label: { SettingLabel("Lock Screen & Widgets", symbol: "square.grid.2x2.fill", color: .cyan) }
            }
            Section {
                NavigationLink { AdvancedSettings() } label: { SettingLabel("Advanced", symbol: "gearshape.2.fill", color: .gray) }
            } footer: {
                Text(store.isOwner ? "Library refresh, server tools, storage and logs." : "Library refresh, storage and logs.")
            }
            }   // end of everything Simple view hides
            Section {
                Button("Sign out", role: .destructive) { signingOut = true }
            } header: { Text("Account") }
            Section {
                ReportIssueButton()
            } header: { Text("Support") } footer: {
                Text("Opens an email to Talehold support with your log and iPhone details attached. You’ll see it, and can add to it, before anything is sent.\n\n\(IssueReport.versionText)")
            }
        }
        .navigationTitle("Settings")
        .onChange(of: offline) { Log.info(.app, "Offline mode turned \(offline ? "on" : "off")") }
        .onChange(of: lowData) { Log.info(.app, "Low data mode turned \(lowData ? "on" : "off")") }
        .confirmationDialog("Sign out", isPresented: $signingOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) {
                Log.info(.account, "Signed out from Settings (\(store.server.kind.name))")
                player.stop(); downloads.removeAll(); player.marks = [:]; player.persist()
                player.bookmarks = [:]; player.bookPrefs = [:]; player.persistBookData()
                ReadingList.shared.reset()
                EbookLibrary.shared.removeAll()
                store.signOut()
            }
        } message: { Text("This also removes downloads, saved positions, bookmarks, your reading list, ebooks and per-book settings from this phone.") }
    }
}

// A settings row label with an iOS-Settings-style colored icon, and an optional value on the right.
struct SettingLabel: View {
    let title: String, symbol: String, color: Color
    var detail: String? = nil
    init(_ title: String, symbol: String, color: Color, detail: String? = nil) {
        self.title = title; self.symbol = symbol; self.color = color; self.detail = detail
    }
    var body: some View {
        HStack(spacing: 12) {
            SettingIcon(symbol: symbol, color: color)
            Text(title)
            if let detail { Spacer(); Text(detail).foregroundStyle(.secondary) }
        }
    }
}
struct SettingIcon: View {
    let symbol: String, color: Color
    var body: some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color, in: RoundedRectangle(cornerRadius: 7))
    }
}

struct PlaybackSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @AppStorage("skipBack") private var back = 15
    @AppStorage("skipForward") private var forward = 30
    @AppStorage("chapterTime") private var chapterTime = false
    @AppStorage("lockTimeLeft") private var lockTimeLeft = false
    @AppStorage("lockSlider") private var lockSlider = true
    @AppStorage("autoRewindResume") private var rewindOnResume = true
    @AppStorage("autoRewindInterrupt") private var rewindInterrupt = 3
    @AppStorage("snapSentences") private var snap = false
    @AppStorage("syncProgress") private var sync = true
    @AppStorage("finishMinutes") private var finishMinutes = 3
    @AppStorage("shakeSleep") private var shake = true
    var body: some View {
        Form {
            Section {
                Picker("Speed", selection: Binding(get: { player.defaultSpeed }, set: { player.setDefaultSpeed($0) })) {
                    ForEach(speedChoices, id: \.self) { Text("\($0.formatted())×").tag($0) }
                }.accentRefresh()
                Picker("Skip back", selection: $back) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }.accentRefresh()
                Picker("Skip forward", selection: $forward) { ForEach([10, 15, 30, 45, 60], id: \.self) { Text("\($0) s").tag($0) } }.accentRefresh()
            } footer: { Text("These are the defaults. A book with its own playback settings keeps them.") }
            Section {
                Toggle("Use Chapter Time", isOn: $chapterTime)
                Toggle("Time Remaining on Lock Screen", isOn: $lockTimeLeft)
                Toggle("Lock Screen Slider", isOn: $lockSlider)
            } header: { Text("Playback Time") } footer: {
                Text("Use Chapter Time shows the time within each chapter in the player and on the lock screen. When it’s off, they show your progress through the whole book. Time Remaining on Lock Screen adds how much of the book is left, at your speed. Lock Screen Slider lets you drag the lock screen’s progress bar to move around.")
            }
            Section {
                Toggle("On Resume", isOn: $rewindOnResume)
                Stepper(value: $rewindInterrupt, in: 0...30) {
                    HStack {
                        Text("After Interruptions")
                        Spacer()
                        Text(rewindInterrupt == 0 ? "Off" : "\(rewindInterrupt) s").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            } header: { Text("Automatic Rewind") } footer: {
                Text("On Resume backs up a short way when you press play, more the longer it’s been since you last listened. Close to the start of a chapter, it resumes from the start of that chapter. After Interruptions backs up when a call, Siri or a navigation prompt ends and your book carries on by itself. A book with its own rewind setting keeps it.")
            }
            Section {
                Toggle("Snap to Sentences", isOn: $snap)
                    .onChange(of: snap) { if snap { Task { _ = await Hearing.authorized() } } }
            } footer: {
                Text("If a book is transcribed, skips and automatic rewinds land at the start of a nearby sentence. Turning this on starts live transcription for a book that hasn’t been transcribed, so its text is written out as you listen."
                     + (snap ? (LiveText.shared.status.map { " " + $0 } ?? "") : ""))
            }
            Section {
                Toggle("Shake to extend", isOn: $shake).onChange(of: shake) { player.updateShake() }
            } header: { Text("Sleep timer") } footer: { Text("Shake your phone in the last minute to start the timer over, or to hear one more chapter.") }
            Section {
                Toggle("Sync progress with \(store.server.kind.name)", isOn: $sync)
                Picker("Count as finished with", selection: $finishMinutes) {
                    ForEach([1, 2, 3, 5, 10], id: \.self) { Text("\($0) min left").tag($0) }
                }.accentRefresh()
            } header: { Text("Progress") } footer: { Text("Syncing keeps your place the same in \(store.server.kind.name) and on your other devices.") }
        }
        .onChange(of: "\(chapterTime) \(lockTimeLeft) \(lockSlider)") { player.refresh() }   // redraws the lock screen
        .navigationTitle("Playback").navigationBarTitleDisplayMode(.inline)
    }
}

struct DownloadSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Downloads.self) private var downloads
    @AppStorage("downloadQuality") private var downloadQuality = 0
    @AppStorage("cellDownloads") private var cellDownloads = false
    @AppStorage("removeFinished") private var removeFinished = false
    @AppStorage("lowData") private var lowData = false
    @AppStorage("autoNext") private var autoNext = false
    @AppStorage("autoNextAt") private var autoNextAt = 90
    @State private var confirm = false
    private var used: String {
        let files = FileManager.default.enumerator(at: Downloads.store, includingPropertiesForKeys: [.fileSizeKey])
        var total = 0
        while let url = files?.nextObject() as? URL { total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return Int64(total).formatted(.byteCount(style: .file))
    }
    var body: some View {
        Form {
            Section {
                LabeledContent("Downloaded books", value: "\(downloads.saved.count)")
                NavigationLink { StorageView() } label: { LabeledContent("Storage", value: used) }
            }
            Section {
                if store.server.canMakeSmallCopies {
                    Picker("Download quality", selection: $downloadQuality) {
                        Text("Original file").tag(0)
                        ForEach([128, 96, 64], id: \.self) { Text("Smaller · \($0) kbps").tag($0) }
                    }.accentRefresh()
                }
                Toggle("Download on mobile data", isOn: $cellDownloads).disabled(lowData)
                Toggle("Remove after finishing", isOn: $removeFinished)
            } footer: {
                Text((downloadQuality == 0 || !store.server.canMakeSmallCopies
                      ? "Downloads are an exact copy of the file on your server."
                      : "Your Plex server converts each file to a smaller MP3 while downloading. At \(downloadQuality) kbps, an hour of audio is about \(downloadQuality * 450 / 1000) MB. Applies to new downloads; books already downloaded keep their current version.")
                     + (lowData ? " Low data mode is on, so downloads wait for Wi‑Fi." : ""))
            }
            Section {
                Toggle("Download next in collection", isOn: $autoNext)
                if autoNext {
                    Picker("Start when", selection: $autoNextAt) {
                        Text("Halfway through").tag(50); Text("75% through").tag(75); Text("90% through").tag(90)
                    }.accentRefresh()
                }
            } header: { Text("Automatic") } footer: {
                Text("When the book you’re listening to is in a collection, the next book in it downloads as you near the end. Books in a series go in series order, and books you’ve finished are skipped. "
                     + (cellDownloads && !lowData ? "It downloads on Wi‑Fi or mobile data." : "It waits for Wi‑Fi."))
            }
            Section {
                Button("Remove all downloads", role: .destructive) { confirm = true }.disabled(downloads.saved.isEmpty)
            } footer: { Text("Downloads keep going when you leave Talehold. If one can’t reach your server from the background, it carries on the next time you open Talehold.") }
        }
        .navigationTitle("Downloads").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove all downloads", isPresented: $confirm, titleVisibility: .visible) {
            Button("Remove all downloads", role: .destructive) { downloads.removeAll() }
        } message: { Text("Downloaded audio is deleted from this phone.") }
    }
}

struct StreamingSettings: View {
    @Environment(LibraryStore.self) private var store
    @AppStorage("cellStream") private var cellStream = true
    @AppStorage("cellQuality") private var quality = 0
    @AppStorage("lowData") private var lowData = false
    var body: some View {
        Form {
            Section {
                Toggle("Low data mode", isOn: $lowData)
            } footer: {
                Text("Streams at \(Mode.lowDataKbps) kbps on any network, loads smaller covers, downloads only on Wi‑Fi, and skips the large file list, so series suggestions go by book titles only.")
            }
            Section {
                Toggle("Stream on mobile data", isOn: $cellStream)
                if cellStream {
                    Picker("Streaming quality", selection: $quality) {
                        Text("Original").tag(0)
                        ForEach([128, 96, 64], id: \.self) { Text("\($0) kbps").tag($0) }
                    }.accentRefresh().disabled(lowData)
                }
            } header: { Text("Mobile data") } footer: {
                if store.server.kind != .plex { Text("\(store.server.kind.name) always streams the original file, so the quality choices don’t apply to it.") }
                Text(cellStream ? "Wi‑Fi always streams the original file unless low data mode is on." : "Books that aren’t downloaded won’t play on mobile data.")
            }
        }
        .navigationTitle("Streaming").navigationBarTitleDisplayMode(.inline)
    }
}

struct SoundSettings: View {
    @Environment(Player.self) private var player
    @AppStorage("boost") private var boost = 1.0
    @AppStorage("level") private var level = false
    @AppStorage("spatial") private var spatial = false
    var body: some View {
        Form {
            Section {
                Picker("Volume boost", selection: $boost) {
                    Text("Off").tag(1.0); Text("Low").tag(1.5); Text("Medium").tag(2.0); Text("High").tag(3.0)
                }.accentRefresh()
                Toggle("Even out volume", isOn: $level)
                Toggle("Spatial audio", isOn: $spatial)
            } footer: { Text("Volume boost helps quiet recordings. Even out volume softens loud and quiet passages.") }
        }
        .onChange(of: "\(boost) \(level) \(spatial)") { player.reload() }
        .navigationTitle("Sound").navigationBarTitleDisplayMode(.inline)
    }
}

struct AppearanceSettings: View {
    @AppStorage("theme") private var theme = "system"
    @AppStorage("accent") private var accent = "Plum"
    @AppStorage("coverSize") private var coverSize = 150.0
    @AppStorage("reduceHaptics") private var reduceHaptics = false
    var body: some View {
        Form {
            Section {
                Picker("Theme", selection: $theme) {
                    Text("Match system").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark")
                }.accentRefresh()
                Picker("Cover size", selection: $coverSize) { Text("Small").tag(100.0); Text("Medium").tag(150.0); Text("Large").tag(220.0) }.accentRefresh()
            }
            Section("Accent color") { ColorRow(selection: $accent) }
            if UIApplication.shared.supportsAlternateIcons { Section("App icon") { AppIconRow() } }
            Section {
                Toggle("Reduce Haptics", isOn: $reduceHaptics)
            } footer: {
                Text("Turns off the vibrations Talehold adds itself, such as when you slide along the A–Z index. Standard iOS controls follow your iPhone’s System Haptics setting.")
            }
        }
        .navigationTitle("Appearance").navigationBarTitleDisplayMode(.inline)
    }
}

struct LibrariesSettings: View {
    @Environment(LibraryStore.self) private var store
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @State private var adding = false
    var body: some View {
        Form {
            Section {
                ForEach(store.sources) { s in
                    Button { switchLibrary(to: s, store: store, player: player, downloads: downloads) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(s.libraryTitle).foregroundStyle(.primary)
                                Text(s.serverName).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if s.id == store.sourceID { Image(systemName: "checkmark") }
                        }
                    }
                    .swipeActions { if s.id != store.sourceID { Button("Remove", role: .destructive) { store.sources.removeAll { $0.id == s.id }; store.mergeIfNeeded() } } }
                }
                Button("Add a library or server") { adding = true }
            } footer: {
                Text("With more than one library, they all appear together. Swipe left to remove one; its downloads stay in case you add it again.")
            }
        }
        .navigationTitle("Libraries").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $adding) { AddSourceView() }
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
    static var server = name(for: UserDefaults.standard.string(forKey: "activeServer") ?? UserDefaults.standard.string(forKey: "server") ?? "")   // "" for the first server
    static func name(for serverID: String) -> String {
        guard !serverID.isEmpty else { return "" }
        let first = UserDefaults.standard.string(forKey: "firstServer") ?? {
            UserDefaults.standard.set(serverID, forKey: "firstServer"); return serverID
        }()
        return serverID == first ? "" : String(serverID.prefix(16))
    }
    static func key(_ k: String) -> String { server.isEmpty ? k : "\(k)@\(server)" }
}


// Makes Talehold easier to see and tap. Each setting only ever makes things larger or calmer than your iPhone's own settings,
// never smaller, and Simple view includes larger text and controls.
struct AccessibilityStyle: ViewModifier {
    @AppStorage("a11yTextSize") private var textSize = "system"
    @AppStorage("a11yBold") private var bold = false
    @AppStorage("a11yBigControls") private var bigControls = false
    @AppStorage("a11yReduceMotion") private var reduceMotion = false
    @AppStorage("simpleView") private var simple = false
    @Environment(\.dynamicTypeSize) private var systemSize
    @Environment(\.legibilityWeight) private var systemWeight
    @Environment(\.controlSize) private var systemControl

    static func size(_ choice: String) -> DynamicTypeSize? {
        if choice == "large" { return DynamicTypeSize.xLarge }
        if choice == "larger" { return DynamicTypeSize.xxxLarge }
        if choice == "largest" { return DynamicTypeSize.accessibility1 }
        return nil
    }
    private var size: DynamicTypeSize {
        max(systemSize, Self.size(textSize) ?? systemSize, simple ? .xLarge : systemSize)
    }
    func body(content: Content) -> some View {
        content
            .environment(\.dynamicTypeSize, size)
            .environment(\.legibilityWeight, bold ? .bold : systemWeight)
            .environment(\.controlSize, bigControls || simple ? .large : systemControl)
            .transaction { if reduceMotion { $0.animation = nil } }
    }
}

struct AccessibilitySettings: View {
    @AppStorage("a11yTextSize") private var textSize = "system"
    @AppStorage("a11yBold") private var bold = false
    @AppStorage("a11yBigControls") private var bigControls = false
    @AppStorage("a11yReduceMotion") private var reduceMotion = false
    @AppStorage("reduceHaptics") private var reduceHaptics = false
    @AppStorage("simpleView") private var simple = false

    var body: some View {
        Form {
            Section {
                Picker("Text size", selection: $textSize) {
                    Text("Match iPhone").tag("system"); Text("Large").tag("large")
                    Text("Larger").tag("larger"); Text("Largest").tag("largest")
                }
                Toggle("Bold text", isOn: $bold)
                Text("Every book title, chapter and button in Talehold reads at about this size.")
                    .font(.system(.body, design: .serif)).padding(.vertical, 4)
            } header: { Text("Reading") } footer: {
                Text("Talehold already follows the text size you set in your iPhone’s Settings › Accessibility › Display & Text Size. These make it larger or bolder still, inside Talehold only.")
            }
            Section {
                Toggle("Larger buttons", isOn: $bigControls)
                Toggle("Reduce motion", isOn: $reduceMotion)
                Toggle("Reduce haptics", isOn: $reduceHaptics)
            } header: { Text("Controls") } footer: {
                Text("Reduce motion turns off the sliding and fading between screens. Reduce haptics turns off the vibrations Talehold adds itself.")
            }
            Section {
                Toggle("Simple view", isOn: $simple)
            } footer: {
                Text("Fewer buttons and menus: just your current book, your library and large controls. Good for anyone who wants Talehold to be as plain as possible.")
            }
            Section {
                Text("Talehold’s buttons are labeled for VoiceOver. Increase Contrast, Reduce Transparency, Button Shapes and Voice Control are set in your iPhone’s Settings › Accessibility, and Talehold’s standard controls follow them.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Accessibility").navigationBarTitleDisplayMode(.inline)
    }
}

// The home screen icon. "Original" is the app's own; the others are in Icons.xcassets.
struct AppIconRow: View {
    @State private var chosen = UIApplication.shared.alternateIconName
    @State private var error: String?
    private let names = ["Midnight", "Paper", "Forest", "Plum", "Sunset", "Black"]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], spacing: 14) {
            choice(nil, title: "Original", image: UIImage(named: "IconOriginalPreview"))
            ForEach(names, id: \.self) { choice("Icon\($0)", title: $0, image: UIImage(named: "Icon\($0)Preview")) }
        }
        .padding(.vertical, 6)
        if let error { Text(error).font(.footnote).foregroundStyle(.red) }
    }

    private func choice(_ name: String?, title: String, image: UIImage?) -> some View {
        Button {
            Task {
                do {
                    try await UIApplication.shared.setAlternateIconName(name)
                    chosen = name; error = nil
                } catch { self.error = "Couldn’t change the icon. \(error.localizedDescription)" }
            }
        } label: {
            VStack(spacing: 6) {
                Group {
                    if let image { Image(uiImage: image).resizable() }
                    else { Image(systemName: "app.fill").resizable().foregroundStyle(.secondary) }
                }
                .frame(width: 64, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(chosen == name ? Color.accentColor : Color.secondary.opacity(0.3),
                                                                   lineWidth: chosen == name ? 3 : 1))
                Text(title).font(.caption).foregroundStyle(chosen == name ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)   // otherwise a tap on the row presses every icon
        .accessibilityLabel("\(title) icon")
        .accessibilityAddTraits(chosen == name ? .isSelected : [])
    }
}
