import SwiftUI
import Security

// Keeps settings and listening data the same on your devices (iCloud key-value storage),
// and sign-ins too (iCloud Keychain). Downloads, passwords-in-plain-text and device settings never go in the former.
@MainActor final class CloudSync {
    static let shared = CloudSync()
    private let kv = NSUbiquitousKeyValueStore.default
    private let d = UserDefaults.standard
    private var started = false
    private var busy = false

    // Saved per library.
    private let scoped = ["marks", "bookmarks", "bookPrefs", "finished", "readingList", "hidden", "authors", "titles",
                          "bookLanguages", "readerPosition", "readerPins", "pdfPagePosition", "readAlongAnchors",
                          "readAlongLead", "skippedMatches", "healthIgnored", "collectionOrder", "bookLengths", "ebooks"]
    // Saved once. Anything about this device's network or storage is deliberately left out.
    private let global = ["skipBack", "skipForward", "speed", "finishMinutes", "autoRewindResume", "autoRewindInterrupt",
                          "snapSentences", "chapterTime", "lockTimeLeft", "lockSlider", "syncProgress", "autoRefresh",
                          "reduceHaptics", "autoNext", "autoNextAt", "autoEbooks", "boost", "level", "spatial", "theme",
                          "accent", "simpleView", "a11yTextSize", "a11yBold", "a11yBigControls", "a11yReduceMotion",
                          "readAlongAuto", "readerFont", "readerSize", "readerTheme", "readingListRemove", "shakeSleep",
                          "whereWasI", "homeHidden", "libraryLayout", "libraryMode", "collectionsLayout", "coverSize",
                          "grid", "sort", "authorSort", "filter", "languageFilter", "progressFilter", "matchFilter",
                          "start", "statDays", "statFinished", "ebookGone"]

    var enabled: Bool { d.object(forKey: "iCloudSync") as? Bool ?? true }

    func start() {
        if !started {
            started = true
            NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                                   object: kv, queue: .main) { _ in
                MainActor.assumeIsolated { CloudSync.shared.sync() }
            }
        }
        sync()
    }
    // Waits a turn, so it's safe to call from the middle of pausing or stopping.
    func later() { Task { @MainActor in self.sync() } }

    func sync() {
        if !enabled || busy { return }
        busy = true
        defer { busy = false }
        kv.synchronize()
        let player = Services.player
        // While audio plays, only send. Changing what's underneath the player would undo them.
        let apply = !player.playing
        if apply { syncSignIns() }
        // Signed out, there's nothing to share, and nothing should come back to this device.
        if Services.store.sources.isEmpty { return }
        syncData(apply: apply)
        CloudFiles.sync()
    }
    // Drops this device's record of what it had synced, so clearing it isn't taken as deleting.
    func forget() { try? FileManager.default.removeItem(at: shadowURL) }

    // MARK: - Settings and listening data

    private struct Entry { var t: Double; var v: Any }   // v is NSNull once deleted
    private var shadowURL: URL { URL.applicationSupportDirectory.appending(path: "cloud.json") }

    private func syncData(apply: Bool) {
        var shadow = (try? Data(contentsOf: shadowURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        // A new device takes the same "first server", so per-library names line up.
        if d.string(forKey: "firstServer") == nil, let first = kv.string(forKey: "firstServer") { d.set(first, forKey: "firstServer") }
        let first = String((d.string(forKey: "firstServer") ?? "").prefix(16))
        if kv.string(forKey: "firstServer") == nil && !first.isEmpty { kv.set(d.string(forKey: "firstServer"), forKey: "firstServer") }

        var names: [String: String] = [:]   // iCloud name → name on this device
        for name in global { names["g." + name] = name }
        var suffixes: Set<String> = []
        for key in d.dictionaryRepresentation().keys {
            let parts = key.split(separator: "@", maxSplits: 1).map(String.init)
            if scoped.contains(parts[0]) {
                let scope = parts.count == 2 ? parts[1] : first
                if !scope.isEmpty { suffixes.insert(scope) }
            }
        }
        for key in kv.dictionaryRepresentation.keys where key.hasPrefix("d.") {
            if let scope = key.split(separator: "|").last { suffixes.insert(String(scope)) }
        }
        for scope in suffixes {
            for name in scoped { names["d." + name + "|" + scope] = scope == first ? name : name + "@" + scope }
        }

        let domain = d.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        // After the first sync, something new on this device is a real change, not leftover old data.
        let seeded = shadow["_seeded"] != nil
        var changed = false, libraryChanged = false
        for (cloudKey, localKey) in names {
            let remote = unpack(kv.data(forKey: cloudKey))
            let base = entries(shadow[cloudKey])
            let local = read(domain[localKey], key: localKey)
            var mine = base ?? [:]
            if let local {
                let now = Date().timeIntervalSince1970
                for (id, v) in local.values {
                    if let old = mine[id], same(old.v, v) { continue }
                    mine[id] = Entry(t: base == nil && !seeded ? 0 : now, v: v)   // on first sync, iCloud wins
                }
                for (id, old) in mine where local.values[id] == nil && !(old.v is NSNull) {
                    mine[id] = Entry(t: now, v: NSNull())
                }
            }
            var merged = remote?.values ?? [:]
            for (id, entry) in mine {
                guard let other = merged[id] else { merged[id] = entry; continue }
                if localKey == "statDays", let a = entry.v as? Double, let b = other.v as? Double {
                    merged[id] = Entry(t: max(entry.t, other.t), v: max(a, b))
                } else if entry.t > other.t {
                    merged[id] = entry
                }
            }
            guard let form = local?.form ?? remote?.form else { continue }
            if !same(json(merged), json(remote?.values ?? [:])), let packed = pack(form, merged) {
                kv.set(packed, forKey: cloudKey)
            }
            if apply {
                let current = local?.values ?? [:]
                let wanted = merged.filter { !($0.value.v is NSNull) }.mapValues { $0.v }
                if !same(current, wanted) { write(wanted, form: form, key: localKey); changed = true
                    let name = String(localKey.split(separator: "@").first ?? "")
                    if ["hidden", "authors", "titles", "bookLanguages", "skippedMatches"].contains(name) { libraryChanged = true } }
                shadow[cloudKey] = json(merged)
            } else {
                shadow[cloudKey] = json(mine)
            }
        }
        shadow["_seeded"] = true
        try? JSONSerialization.data(withJSONObject: shadow).write(to: shadowURL, options: .atomic)
        if changed { refresh(reloadLibrary: libraryChanged) }
    }

    private func refresh(reloadLibrary: Bool) {
        let player = Services.player
        let queue = player.queue
        let loaded = player.book?.id
        player.loadSaved()
        player.queue = queue
        player.defaultSpeed = Prefs.d.float(forKey: "speed")
        // A paused book moves to the newer place, so pausing again doesn't send the old one back.
        if let loaded, let mark = player.marks[loaded], mark.track != player.index || abs(mark.seconds - player.time) >= 1 {
            player.move(to: mark.track, at: mark.seconds)
        }
        Stats.shared.reload()
        EbookLibrary.shared.reload()
        ReadingList.shared.reload()
        Services.store.cloudRefresh(reload: reloadLibrary)
    }

    // Each saved value becomes a set of entries, so two devices can change different books without clashing.
    private func read(_ value: Any?, key: String) -> (form: String, values: [String: Any])? {
        guard let value else { return nil }
        let name = String(key.split(separator: "@").first ?? "")
        var form = "value"
        var values: [String: Any] = [:]
        if let data = value as? Data {
            let object = try? JSONSerialization.jsonObject(with: data)
            if let dictionary = object as? [String: Any] {
                form = "data"; values = dictionary
            } else if let records = object as? [[String: Any]] {
                form = "records"
                for r in records { values["\(r["key"] ?? "")|\(r["date"] ?? "")"] = r }
            } else { return nil }
        } else if let dictionary = value as? [String: Any] {
            form = "dict"; values = dictionary
        } else if let list = value as? [String], name != "readingList" {
            form = "list"
            for item in list { values[item] = true }
        } else {
            values = ["_": value]
        }
        guard JSONSerialization.isValidJSONObject(values) else { return nil }
        return (form, translate(values, outgoing: true) as? [String: Any] ?? values)
    }
    private func write(_ values: [String: Any], form: String, key: String) {
        let local = translate(values, outgoing: false) as? [String: Any] ?? values
        switch form {
        case "data": d.set(try? JSONSerialization.data(withJSONObject: local), forKey: key)
        case "records": d.set(try? JSONSerialization.data(withJSONObject: Array(local.values)), forKey: key)
        case "dict": d.set(local, forKey: key)
        case "list": d.set(Array(local.keys), forKey: key)
        default: if let v = local["_"] { d.set(v, forKey: key) }
        }
    }

    // Book ids in a merged library start with a short tag that differs between devices,
    // so iCloud keeps the library's own id in its place.
    private func translate(_ value: Any, outgoing: Bool) -> Any {
        if let text = value as? String { return translate(text, outgoing: outgoing) }
        if let list = value as? [Any] { return list.map { translate($0, outgoing: outgoing) } }
        if let dictionary = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dictionary { out[translate(k, outgoing: outgoing)] = translate(v, outgoing: outgoing) }
            return out
        }
        return value
    }
    private func translate(_ text: String, outgoing: Bool) -> String {
        if outgoing {
            for (source, tag) in MergedServer.tags {
                if text.hasPrefix(tag + "~") { return "{{" + source + "}}" + text.dropFirst(tag.count + 1) }
                if let r = text.range(of: "/" + tag + "~") { return text.replacingCharacters(in: r, with: "/{{" + source + "}}") }
            }
            return text
        }
        guard let open = text.range(of: "{{"), let close = text.range(of: "}}"), open.upperBound <= close.lowerBound else { return text }
        let tag = MergedServer.tag(for: String(text[open.upperBound..<close.lowerBound]))
        return text.replacingCharacters(in: open.lowerBound..<close.upperBound, with: tag + "~")
    }

    private func same(_ a: Any, _ b: Any) -> Bool {
        let x = try? JSONSerialization.data(withJSONObject: [a], options: .sortedKeys)
        let y = try? JSONSerialization.data(withJSONObject: [b], options: .sortedKeys)
        return x == y
    }
    private func json(_ entries: [String: Entry]) -> [String: Any] { entries.mapValues { [$0.t, $0.v] as [Any] } }
    private func entries(_ object: Any?) -> [String: Entry]? {
        guard let dictionary = object as? [String: [Any]] else { return nil }
        return dictionary.compactMapValues { pair in
            pair.count == 2 ? Entry(t: pair[0] as? Double ?? 0, v: pair[1]) : nil
        }
    }
    private func pack(_ form: String, _ values: [String: Entry]) -> Data? {
        let object: [String: Any] = ["form": form, "e": json(values)]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return try? (data as NSData).compressed(using: .zlib) as Data
    }
    private func unpack(_ data: Data?) -> (form: String, values: [String: Entry])? {
        guard let data, let plain = try? (data as NSData).decompressed(using: .zlib) as Data,
              let object = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              let form = object["form"] as? String, let values = entries(object["e"]) else { return nil }
        return (form, values)
    }

    // MARK: - Sign-ins

    private struct SignIns: Codable {
        var time: Double
        var account: String?
        var on: [Source]
        var off: [Source]
        var audiobookshelf, storyteller, ebookServers: Data?
        var passwords: [String: String]
        // What counts as a change. Addresses and tokens differ between home and away, so they don't.
        var signature: String {
            let enabled: [String] = on.map(\.id).sorted()
            let disabled: [String] = off.map(\.id).sorted()
            return [account ?? "", enabled.joined(separator: ","), disabled.joined(separator: ","),
                    ebookServers?.base64EncodedString() ?? ""].joined(separator: "|")
        }
    }

    private func current() -> SignIns {
        let store = Services.store
        var passwords: [String: String] = [:]
        for s in OPDSServers.shared.list { passwords["opds-\(s.id.uuidString)"] = s.password }
        for s in store.sources where s.kind == .storyteller { passwords["storyteller-\(s.server)"] = Keychain.get("storyteller-\(s.server)") }
        return SignIns(time: Date().timeIntervalSince1970, account: store.plex.accountToken, on: store.sources, off: store.offSources,
                       audiobookshelf: d.data(forKey: "absAccounts"), storyteller: d.data(forKey: "stAccounts"),
                       ebookServers: d.data(forKey: "opdsServers"), passwords: passwords)
    }

    private func syncSignIns() {
        let remote = SyncedKeychain.read().flatMap { try? JSONDecoder().decode(SignIns.self, from: $0) }
        var mine = current()
        let last = d.string(forKey: "cloudSignature")
        if mine.on.isEmpty {
            // A new device signs in from iCloud. One you signed out of stays signed out.
            if last == nil, let remote, !remote.on.isEmpty { take(remote) }
        } else if last == nil, let remote {
            // Both already have libraries: keep the ones from each.
            let known = Set((mine.on + mine.off).map(\.id))
            var merged = mine
            merged.on += remote.on.filter { !known.contains($0.id) }
            merged.off += remote.off.filter { !known.contains($0.id) }
            take(merged)
            send(current())
        } else if mine.signature != last {
            send(mine)
        } else if let remote, remote.time > d.double(forKey: "cloudSignInTime"), !remote.on.isEmpty {
            take(remote)
        }
    }
    private func send(_ signIns: SignIns) {
        guard let data = try? JSONEncoder().encode(signIns) else { return }
        SyncedKeychain.write(data)
        remember(signIns.signature, signIns.time)
    }
    private func remember(_ signature: String, _ time: Double) {
        d.set(signature, forKey: "cloudSignature")
        d.set(time, forKey: "cloudSignInTime")
    }
    private func take(_ remote: SignIns) {
        let store = Services.store, player = Services.player, downloads = Services.downloads
        if let account = remote.account { store.plex.accountToken = account; d.set(account, forKey: "account") }
        addAccounts(remote.audiobookshelf, to: "absAccounts")
        addAccounts(remote.storyteller, to: "stAccounts")
        AudiobookshelfServer.reloadAccounts()
        StorytellerServer.reloadAccounts()
        for (key, password) in remote.passwords where !password.isEmpty { Keychain.set(password, for: key) }
        if let servers = remote.ebookServers { d.set(servers, forKey: "opdsServers"); OPDSServers.shared.reload() }

        // Addresses this device already has are kept.
        let have = Dictionary((store.sources + store.offSources).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let on: [Source] = remote.on.map { have[$0.id] ?? $0 }
        let off: [Source] = remote.off.map { have[$0.id] ?? $0 }
        let wasMerged = store.isMerged
        if Set(on.map(\.id)) != Set(store.sources.map(\.id)) {
            player.stop(); downloads.stopAll()
            store.adopt(on, off: off)
            if wasMerged != store.isMerged || !wasMerged { player.loadSaved(); downloads.load() }
        } else {
            store.offSources = off
        }
        remember(current().signature, remote.time)
    }
    private func addAccounts(_ data: Data?, to key: String) {
        guard let data, let theirs = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var mine = d.data(forKey: key).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        for (id, account) in theirs where mine[id] == nil { mine[id] = account }
        d.set(try? JSONSerialization.data(withJSONObject: mine), forKey: key)
    }
}

// One Keychain item that iCloud Keychain carries between your devices.
private enum SyncedKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Talehold.sync",
         kSecAttrAccount as String: "signins", kSecAttrSynchronizable as String: true]
    }
    static func read() -> Data? {
        var q = query
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }
    static func write(_ data: Data) {
        let value: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, value as CFDictionary) == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}
