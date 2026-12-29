import SwiftUI
import os
import MetricKit

// Talehold's own log, kept on the phone so there is something to look at when something goes wrong.
//
//   Log.info(.playback, "Started book \(id)")
//   Log.error(.download, "Download failed: \(Log.describe(error))")
//
// What it does and doesn't do:
// - Lines go to a file in Application Support/Logs and to the system log (Console.app, when a Mac is attached).
// - Every day starts a fresh log. The day before is kept as the "old" file until the next day, so a report sent
//   just after midnight still has something to show. The file is also capped: when it reaches `limit` bytes it
//   becomes the "old" file too, so the log never takes more than about twice that.
// - `Log.critical` is for failures the app can't recover from. It's logged like an error and asks the person
//   whether to send a report (see Report.swift).
// - Nothing leaves the phone unless you export it (Settings › Advanced) or send a report (Settings › Report an issue).
// - Tokens, passwords and query strings are removed from every line, and server addresses are masked.
// - Book titles aren't written. Books are logged by their id.
// - Debug lines are only kept while Settings › Advanced › Detailed logging is on.

enum LogLevel: Int, Comparable {
    case debug, info, warning, error
    static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
    var tag: String { ["D", "I", "W", "E"][rawValue] }
}

enum LogCategory: String {
    case app, network, playback, sync, download, library, account, reader, storage, siri
}

enum Log {
    static let limit = 768 * 1024   // bytes per file; two files are kept
    private static let queue = DispatchQueue(label: "talehold.log", qos: .utility)
    private static let system = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Talehold", category: "app")

    // Only touched on `queue`.
    private static var handle: FileHandle?
    private static var written = 0
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
    private static let dayStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static var detailed: Bool { UserDefaults.standard.bool(forKey: "detailedLogging") }

    // MARK: Writing

    static func debug(_ category: LogCategory, _ message: @autoclosure () -> String) { write(.debug, category, message()) }
    static func info(_ category: LogCategory, _ message: @autoclosure () -> String) { write(.info, category, message()) }
    static func warn(_ category: LogCategory, _ message: @autoclosure () -> String) { write(.warning, category, message()) }
    static func error(_ category: LogCategory, _ message: @autoclosure () -> String) { write(.error, category, message()) }
    // Something the app can't recover from. Logged, and the person is asked whether to send a report.
    static func critical(_ category: LogCategory, _ message: @autoclosure () -> String) {
        write(.error, category, "CRITICAL: " + message())
        Task { @MainActor in CriticalPrompt.raise() }
    }

    private static func write(_ level: LogLevel, _ category: LogCategory, _ message: String) {
        if level == .debug && !detailed { return }
        let text = redact(message)
        let now = Date()
        switch level {
        case .debug: system.debug("[\(category.rawValue)] \(text, privacy: .public)")
        case .info: system.info("[\(category.rawValue)] \(text, privacy: .public)")
        case .warning: system.warning("[\(category.rawValue)] \(text, privacy: .public)")
        case .error: system.error("[\(category.rawValue)] \(text, privacy: .public)")
        }
        queue.async {
            // A dropped connection can fail the same request hundreds of times. Say so once.
            let key = "\(level.rawValue)|\(category.rawValue)|\(text)"
            if key == lastKey { repeats += 1; return }
            flushRepeats(at: now)
            lastKey = key
            append("\(stamp.string(from: now)) [\(level.tag)] [\(category.rawValue)] \(text)\n", at: now)
        }
    }
    // Only touched on `queue`.
    private static var lastKey = ""
    private static var repeats = 0
    private static func flushRepeats(at date: Date = Date()) {
        guard repeats > 0 else { return }
        append("\(stamp.string(from: date)) [I] [app] (the line above repeated \(repeats) more times)\n", at: date)
        repeats = 0; lastKey = ""
    }

    // MARK: Files

    private static var folder: URL { URL.applicationSupportDirectory.appending(path: "Logs") }
    private static var current: URL { folder.appending(path: "talehold.log") }
    private static var old: URL { folder.appending(path: "talehold.old.log") }

    // On `queue` only.
    private static func append(_ line: String, at date: Date) {
        guard let data = line.data(using: .utf8) else { return }
        if handle == nil { open() }
        // A new day starts a fresh log: yesterday's becomes the old file, and the one before it is deleted.
        let day = dayStamp.string(from: date)
        if let started = UserDefaults.standard.string(forKey: "logDay"), started < day, written > 0 { rotate() }
        UserDefaults.standard.set(day, forKey: "logDay")
        if written + data.count > limit { rotate() }
        guard let file = handle else { return }
        do { try file.write(contentsOf: data); written += data.count } catch { handle = nil }
    }
    private static func open() {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: current.path) { fm.createFile(atPath: current.path, contents: nil) }
        var dir = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        handle = try? FileHandle(forWritingTo: current)
        written = Int((try? handle?.seekToEnd()) ?? 0)
    }
    private static func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: current, to: old)
        open()
    }

    // The saved log, oldest line first. Waits for anything still being written.
    static func contents() -> String {
        queue.sync {
            flushRepeats()
            let text = [old, current].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
            return text.isEmpty ? "(The log is empty.)\n" : text
        }
    }
    static func size() -> Int64 {
        queue.sync {
            flushRepeats()
            return [old, current].reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }
    static func clear() {
        queue.sync {
            try? handle?.close()
            handle = nil
            written = 0; repeats = 0; lastKey = ""
            UserDefaults.standard.removeObject(forKey: "logDay")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.removeItem(at: current)
        }
        info(.app, "Log cleared")
    }
    // The last `count` warnings and errors, for an email when the log can't be attached.
    static func recentProblems(_ count: Int = 12) -> [String] {
        Array(contents().split(separator: "\n").filter { $0.contains(" [W] ") || $0.contains(" [E] ") }.suffix(count)).map(String.init)
    }

    // MARK: Keeping private things out

    private static let patterns: [(NSRegularExpression, String)] = {
        func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
        return [
            // Whole query strings, which is where Plex puts its token.
            (rx(#"(https?://[^\s?"'<>]+)\?[^\s"'<>]*"#), "$1?…"),
            (rx(#"(x-plex-token|token|access_token|refresh_token|api_?key|password|passwd|secret)(["']?\s*[=:]\s*["']?)[^\s&"',}]+"#), "$1$2<removed>"),
            (rx(#"bearer\s+[A-Za-z0-9._~+/=-]+"#), "Bearer <removed>"),
            (rx(#"\b[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{8,}\b"#), "<jwt removed>"),
            (rx(#"\b\d{1,3}(\.\d{1,3}){3}\b"#), "x.x.x.x")
        ]
    }()
    private static let hostPattern = try! NSRegularExpression(pattern: #"(https?://)([^/\s:?"'<>]+)"#, options: [.caseInsensitive])

    // Server addresses are personal. The log only says whether a request went to your own network or somewhere else.
    private static func mask(host: String) -> String {
        let h = host.lowercased()
        if h.hasSuffix(".local") || !h.contains(".") || h.hasPrefix("192.168.") || h.hasPrefix("10.") || h.hasPrefix("172.") { return "local-server" }
        if h == "plex.tv" || h.hasSuffix(".plex.tv") { return h }
        return "remote-server"
    }
    static func redact(_ text: String) -> String {
        var s = text
        // Hosts first, while the addresses are still whole.
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in hostPattern.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += ns.substring(with: m.range(at: 1)) + mask(host: ns.substring(with: m.range(at: 2)))
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        s = out
        for (regex, template) in patterns {
            s = regex.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: template)
        }
        return s
    }

    // An error as one short line: what it is and its code, without anything private.
    static func describe(_ error: Error?) -> String {
        guard let error else { return "unknown error" }
        if let e = error as? ServerError { return "HTTP \(e.status)" }
        if error is OfflineError { return "offline mode is on" }
        if let e = error as? URLError { return "URLError \(e.code.rawValue) (\(e.localizedDescription))" }
        let e = error as NSError
        return "\(e.domain) \(e.code) (\(e.localizedDescription))"
    }

    // MARK: Start-up

    // Call once, as early as possible.
    @MainActor static func start() {
        let d = UserDefaults.standard
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        info(.app, "──── Session started · Talehold \(version) (\(build)) · iOS \(UIDevice.current.systemVersion) · \(machine) ────")
        switch d.string(forKey: "logLastState") {
        case "foreground":
            // Stopping from Xcode looks the same, so a debug build only notes it.
            #if DEBUG
            warn(.app, "The last session ended while Talehold was open on screen. It may have crashed.")
            #else
            critical(.app, "The last session ended while Talehold was open on screen. It probably crashed.")
            #endif
        case "background":
            info(.app, "The last session ended in the background (closed by you or by iOS).")
        default: break
        }
        d.set("foreground", forKey: "logLastState")
        Diagnostics.shared.subscribe()
    }
    static func scene(_ phase: ScenePhase) {
        switch phase {
        case .active:
            UserDefaults.standard.set("foreground", forKey: "logLastState"); debug(.app, "Became active")
            Task { @MainActor in CriticalPrompt.showIfPending() }
        case .background: UserDefaults.standard.set("background", forKey: "logLastState"); info(.app, "Moved to the background")
        default: break
        }
    }

    static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    // What someone reading the log needs to know about the phone and the app's state right now.
    @MainActor static func summary() -> String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let store = Services.store, player = Services.player
        let free = Downloads.freeBytes.formatted(.byteCount(style: .file))
        let net = Net.shared
        var lines = [
            "App: Talehold \(version) (\(build))",
            "iOS: \(UIDevice.current.systemVersion)",
            "Device: \(machine)",
            "Locale: \(Locale.current.identifier)",
            "Server: \(store.server.isReady ? store.server.kind.name : "not signed in") · libraries: \(store.sources.count)",
            "Offline mode: \(Mode.offline ? "on" : "off") · Low data mode: \(Mode.lowData ? "on" : "off")",
            "Connection: \(net.online ? "online" : "offline")\(net.expensive ? " · mobile data or hotspot" : "")\(net.constrained ? " · iPhone Low Data Mode" : "")",
            "Free space: \(free)",
            "Downloads: \(Downloads.current?.saved.count ?? 0)",
            "Playing: \(player.playing ? "yes" : "no") · book loaded: \(player.book != nil ? "yes" : "no")",
            "Detailed logging: \(detailed ? "on" : "off")"
        ]
        lines.append("Log size: \(size().formatted(.byteCount(style: .file)))")
        return lines.joined(separator: "\n")
    }

    // The log with the summary on top, written to a file that can be shared or attached.
    @MainActor static func exportFile() -> URL? {
        let text = "Talehold log\nExported \(Date().formatted(date: .abbreviated, time: .standard))\n\n\(summary())\n\n──────── Log ────────\n\(contents())"
        let name = "Talehold-log-\(Date().formatted(.iso8601.year().month().day())).txt"
        let url = URL.temporaryDirectory.appending(path: name)
        do { try text.write(to: url, atomically: true, encoding: .utf8); return url } catch { return nil }
    }
}

// Crashes, hangs and other problems iOS notices about Talehold, which it hands over a day or so later.
// Written into the log so they sit beside what the app was doing.
final class Diagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = Diagnostics()
    private var subscribed = false
    @MainActor func subscribe() {
        guard !subscribed else { return }
        subscribed = true
        MXMetricManager.shared.add(self)
    }
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                Log.critical(.app, "iOS reported a crash (app \(c.applicationVersion)): exception type \(c.exceptionType?.intValue ?? 0), signal \(c.signal?.intValue ?? 0), reason \(c.terminationReason ?? "none")")
            }
            for h in p.hangDiagnostics ?? [] {
                Log.warn(.app, "iOS reported a hang of \(Int(h.hangDuration.converted(to: .seconds).value)) s (app \(h.applicationVersion))")
            }
            for _ in p.cpuExceptionDiagnostics ?? [] { Log.warn(.app, "iOS reported Talehold using too much processor time in the background") }
            for _ in p.diskWriteExceptionDiagnostics ?? [] { Log.warn(.app, "iOS reported Talehold writing too much to storage") }
        }
    }
}
