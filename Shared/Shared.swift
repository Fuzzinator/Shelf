import SwiftUI
import ActivityKit
import AppIntents

// Compiled into both the app and the widget extension.

struct NowPlayingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title, author, chapter: String
        var playing: Bool
        var start, end: Date          // when this chapter "started" and ends, at the current speed
        var elapsed, length: Double   // seconds into the chapter, for showing a paused position
        var back, forward: Int
        var cover: Data?              // a tiny thumbnail; iOS limits the whole state to 4 KB
        var tint: [Double]
        var left: Double? = nil       // seconds of the book still to hear, to the minute; nil when it isn't shown
    }
}

// "5h 12m left", for the lock screen.
func timeLeftText(_ seconds: Double) -> String {
    let minutes = Int(max(seconds, 0) / 60)
    if minutes < 1 { return "Less than a minute left" }
    return (minutes >= 60 ? "\(minutes / 60)h " : "") + "\(minutes % 60)m left"
}

// What the widgets show. The app writes it; the widgets only read it.
struct WidgetSnapshot: Codable {
    struct Book: Codable { var id, title, author: String; var progress, remaining: Double }
    var books: [Book]   // the current book first
    var playing: Bool
    var tint: [Double]

    static var file: URL? { SharedStore.folder?.appending(path: "widget.json") }
    static func cover(_ id: String) -> URL? {
        SharedStore.folder?.appending(path: "cover-" + id.filter { $0.isLetter || $0.isNumber || $0 == "-" } + ".jpg")
    }
    static func load() -> WidgetSnapshot? {
        file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(WidgetSnapshot.self, from: $0) }
    }
}

// The folder the app and widgets both see (an App Group). The group's name can differ from the one in the
// entitlements file, so read it out of the signing profile and don't assume it. nil means this install has no shared folder.
enum SharedStore {
    static let folder: URL? = {
        for group in groups() {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) { return url }
        }
        return nil
    }()
    private static func groups() -> [String] {
        var found: [String] = []
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let start = data.range(of: Data("<?xml".utf8)), let end = data.range(of: Data("</plist>".utf8)),
           start.lowerBound < end.upperBound,
           let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
           let entitlements = plist["Entitlements"] as? [String: Any],
           let groups = entitlements["com.apple.security.application-groups"] as? [String] {
            // Talehold's own group first, however it was renamed.
            let ours = { (name: String) in name.localizedCaseInsensitiveContains("talehold") }
            found = groups.filter(ours) + groups.filter { !ours($0) }
        }
        return found + ["group.com.3pupperstudios.Talehold"]
    }
}

func taleholdColor(_ rgb: [Double]) -> Color {
    rgb.count == 3 ? Color(red: rgb[0], green: rgb[1], blue: rgb[2]) : .accentColor
}

// The app fills these in at launch. The buttons' actions always run in the app's process, never the widget's.
@MainActor enum WidgetActions {
    static var toggle: (@MainActor () async throws -> Void)?
    static var skip: (@MainActor (Bool) async -> Void)?
    static var play: (@MainActor (String) async throws -> Void)?
}

struct TogglePlaybackIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Play or Pause"
    static let isDiscoverable = false
    @MainActor func perform() async throws -> some IntentResult {
        try await WidgetActions.toggle?()
        return .result()
    }
}

struct WidgetSkipIntent: AudioPlaybackIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Skip"
    static let isDiscoverable = false
    @Parameter(title: "Forward") var forward: Bool
    init() {}
    init(forward: Bool) { self.forward = forward }
    @MainActor func perform() async throws -> some IntentResult {
        await WidgetActions.skip?(forward)
        return .result()
    }
}

struct WidgetPlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play This Book"
    static let isDiscoverable = false
    @Parameter(title: "Book ID") var bookID: String
    init() {}
    init(_ id: String) { bookID = id }
    @MainActor func perform() async throws -> some IntentResult {
        try await WidgetActions.play?(bookID)
        return .result()
    }
}
