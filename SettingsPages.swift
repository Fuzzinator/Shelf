import SwiftUI
import AppIntents
import ActivityKit
import WidgetKit

// What Siri understands, and where to take it further in Shortcuts.
struct SiriSettings: View {
    private let phrases: [(symbol: String, title: String, say: String)] = [
        ("play.circle", "Resume listening", "“Resume Talehold”"),
        ("book", "Play a book", "“Play Mistborn in Talehold”"),
        ("pause.circle", "Pause", "“Pause Talehold”"),
        ("moon.zzz", "Sleep timer", "“Set a sleep timer in Talehold”"),
        ("gobackward.15", "Skip back", "“Skip back in Talehold”"),
        ("goforward.30", "Skip forward", "“Skip forward in Talehold”"),
        ("waveform", "What’s playing", "“What’s playing in Talehold”")
    ]
    var body: some View {
        Form {
            Section {
                ForEach(phrases, id: \.title) { p in
                    HStack(spacing: 14) {
                        Image(systemName: p.symbol).font(.title3).foregroundStyle(.tint).frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title)
                            Text(p.say).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Things you can say") } footer: {
                Text("Say “Hey Siri” first. Siri finds books by name once Talehold has loaded your library.")
            }
            Section {
                ShortcutsLink()
            } header: { Text("Shortcuts") } footer: {
                Text("Each of these is also an action in the Shortcuts app. There you can put one on your Home Screen, the Action Button or Back Tap, or combine it with other actions.")
            }
        }
        .navigationTitle("Siri & Shortcuts").navigationBarTitleDisplayMode(.inline)
    }
}

// The Live Activity and the widgets.
struct WidgetSettings: View {
    @Environment(Player.self) private var player
    @Environment(\.openURL) private var openURL
    @AppStorage("liveActivity") private var live = true
    @AppStorage("liveActivityPaused") private var keepPaused = true
    @State private var allowed = ActivityAuthorizationInfo().areActivitiesEnabled

    var body: some View {
        Form {
            Section {
                Toggle("Show Live Activity", isOn: $live)
                    .onChange(of: live) { WidgetSync.shared.restart(player) }
                if live {
                    Toggle("Keep it while paused", isOn: $keepPaused)
                        .onChange(of: keepPaused) { player.refresh() }
                }
            } header: { Text("Live Activity") } footer: {
                Text("Playback buttons on the Lock Screen and in the Dynamic Island while a book plays. With “Keep it while paused” off, it goes away when you pause and comes back when you press play.")
            }
            if live && !allowed {
                Section {
                    Button("Open iOS Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                } footer: {
                    Text("Live Activities are off for Talehold, or this device doesn’t show them. You can turn them on under Settings › Talehold.")
                }
            }
            Section {
                LabeledContent("Book details", value: SharedStore.folder == nil ? "Unavailable" : "Available")
                Button("Refresh widgets") { WidgetCenter.shared.reloadAllTimelines() }
            } header: { Text("Widgets") } footer: {
                Text(SharedStore.folder == nil
                     ? "This install has no shared storage, so widgets only offer a Resume button. Live Activities still work."
                     : "Widgets show your current book and recent books, with a play button.")
            }
            Section("Adding a widget") {
                Label("Home Screen: touch and hold an empty spot, tap +, then choose Talehold.", systemImage: "iphone")
                Label("Lock Screen: touch and hold it, tap Customize, then Add Widgets.", systemImage: "lock")
            }
        }
        .navigationTitle("Lock Screen & Widgets").navigationBarTitleDisplayMode(.inline)
        .task { for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates { allowed = enabled } }
    }
}
