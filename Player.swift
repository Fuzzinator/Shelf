import SwiftUI
import AVFoundation
import MediaPlayer

struct Bookmark: Codable { var book: Item; var track: Int; var seconds, progress: Double; var date: Date; var length: Double? }

@MainActor @Observable final class Player {
    var book: Item?
    var tracks: [Item] = []
    var index = 0
    var time = 0.0
    var length = 0.0
    var playing = false
    private var waiting = false     // the audio player has nothing to play yet
    @ObservationIgnored private var waitingSince: Date?
    @ObservationIgnored private var monitor: Task<Void, Never>?   // checks that "playing" means audio is moving
    @ObservationIgnored private var health = PlaybackHealth()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var sessionRefused = false   // iOS wouldn't give Talehold the audio
    private var recovering = false   // playing, but the audio has stopped and is being restarted
    @ObservationIgnored private var reconnecting: UUID?   // the reconnect under way, if any
    @ObservationIgnored private var streamKbps = 0        // the quality of the stream that's open
    @ObservationIgnored private var recoveryTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var pauses = 0        // lets a delayed start see you pressed pause meanwhile
    private var preparing = false   // asking the server something before playback can start
    var buffering: Bool { preparing || (playing && (waiting || seeking || recovering)) }
    @ObservationIgnored private var statusWatch: NSKeyValueObservation?
    var defaultSpeed = Prefs.d.float(forKey: "speed")
    var bookPrefs: [String: BookPrefs] = Player.stored("bookPrefs")
    var bookmarks: [String: [PinnedSpot]] = Player.stored("bookmarks")
    // What applies to the loaded book: its own setting if it has one, otherwise the one in Settings.
    private var own: BookPrefs? { book.flatMap { bookPrefs[$0.id] } }
    var speed: Float { own?.speed ?? defaultSpeed }
    var skipBack: Int { own?.skipBack ?? Prefs.d.integer(forKey: "skipBack") }
    var skipForward: Int { own?.skipForward ?? Prefs.d.integer(forKey: "skipForward") }
    var notice: String?
    var paused = false
    var queue: [Item] = []
    var removal: Item?
    var finishedIDs = Set(Prefs.d.stringArray(forKey: Scope.key("finished")) ?? [])
    func finished(_ b: Item) -> Bool {
        if finishedIDs.contains(b.id) { return true }
        if let m = marks[b.id] {
            let minutes = Prefs.d.object(forKey: "finishMinutes") as? Int ?? 3
            if let len = m.length, len > 0 { return (1 - m.progress) * len <= Double(minutes * 60) }
            return m.progress >= 0.98
        }
        return (b.leafCount ?? 0) > 0 && (b.viewedLeafCount ?? 0) >= (b.leafCount ?? 0)
    }
    func setFinished(_ id: String, _ done: Bool) {
        if done { finishedIDs.insert(id) } else { finishedIDs.remove(id) }
        Prefs.d.set(Array(finishedIDs), forKey: Scope.key("finished"))
        WidgetSync.shared.refresh(self)
    }
    var output = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? ""
    func reload() { if book != nil { let since = pausedAt; load(index, at: time); pausedAt = since } }
    private var target: Double?   // latest requested position
    private var seeking = false
    @ObservationIgnored private var seekNumber = 0   // only the latest jump's answer counts
    private var generation = 0
    var sleepAt: Date?
    var sleepAtChapterEnd = false
    var sleepMinutes = 0
    var sleepSkips = 0   // chapter ends to let pass, after a shake
    var chapters: [String: [Chapter]] = [:]   // the loaded book's, by track
    private var lastChapter: (track: Int, number: Int)?   // nil after a seek, so jumping isn't taken for finishing a chapter
    func setVolume(_ v: Float) { av.volume = v }
    var marks: [String: Bookmark] = (UserDefaults.standard.data(forKey: Scope.key("marks")))
        .flatMap { try? JSONDecoder().decode([String: Bookmark].self, from: $0) } ?? [:]
    @ObservationIgnored private var av = AVPlayer()   // replaced if it stops working; see rebuildPlayer()
    private var store: LibraryStore?
    private var linkExpiry: Date?   // when the link being streamed stops working
    private var renewing = false
    var pausedAt: Date?   // set while paused; after a while the server is asked for your place again
    private var artwork: MPMediaItemArtwork?
    private var ticks = 0
    private var autoTried: Set<String> = []   // books whose next book was already looked for
    private var interrupted = false   // stopped by a call, Siri or navigation, rather than by you
    private var lastPlayed: Date?     // when playback last stopped, for how far to back up on resume
    private var lastLeft = -1         // minutes left in the book when the lock screen was last updated

    init() {
        Prefs.register()
        defaultSpeed = Prefs.d.float(forKey: "speed")
        Net.shared.changed = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.playing, let id = self.book?.id, self.tracks.indices.contains(self.index),
                      Downloads.local(id, self.tracks[self.index]) == nil else { return }
                // Reopening throws away what's already buffered, so only do it when something must change. Losing
                // the signal changes nothing: the buffer keeps playing, and the monitor reconnects if it runs out.
                let blocked = Net.shared.expensive && !Prefs.d.bool(forKey: "cellStream")
                guard Net.shared.online, blocked || self.wantedKbps != self.streamKbps else { return }
                self.load(self.index, at: self.time)
            }
        }
        configureSession()
        watchPlayer()
        NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let ended = note.object as? AVPlayerItem
            // Only the file that's loaded now: a late notice from an earlier one would skip a file.
            MainActor.assumeIsolated { if let self, ended === self.av.currentItem { self.finished() } }
        }
        // iOS can restart its audio system. Every player made before that is dead and has to be replaced.
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesReset() }
        }
        // Pause for phone calls, Siri and navigation prompts, and carry on, a little earlier in the book, when they end.
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated { self?.interruption(kind, options) }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated { self?.output = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "" }
            guard note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            Log.info(.playback, "Audio device disconnected")
            MainActor.assumeIsolated { if self?.playing == true { self?.pause() } }
        }
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.resume() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.toggle() }; return .success }
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipBackwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { if let self { self.skip(-Double(self.skipBack)) } }; return .success }
        c.skipForwardCommand.preferredIntervals = [30]
        c.skipForwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { if let self { self.skip(Double(self.skipForward)) } }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            // The lock screen's bar covers the chapter or the whole book, as set in Settings.
            if let e = e as? MPChangePlaybackPositionCommandEvent { MainActor.assumeIsolated { self?.seekShown(e.positionTime) } }
            return .success
        }
    }

    func play(_ b: Item, tracks fresh: [Item], store s: LibraryStore, at i: Int? = nil, from start: Double = 0) {
        guard !fresh.isEmpty else { return }
        // For a downloaded book, use the track list saved with the download, so the files on the phone are always found
        // even if the server has renumbered its tracks since.
        var t = fresh
        if let local = Downloads.current?.saved[b.id]?.tracks, local.count == fresh.count { t = local }
        let switching = book?.id != b.id   // false when this book is already loaded (resuming from pause)
        if switching { Log.info(.playback, "Play: book \(b.id), \(t.count) files, \(Downloads.current?.saved[b.id] != nil ? "downloaded" : "streamed"), \(s.server.kind.name)") }
        if book != nil { save(); remember() }
        queue = []; setFinished(b.id, false)
        ReadingList.shared.started(b)
        store = s; book = b; tracks = t; artwork = nil
        chapters = ChapterStore.load(b.id)
        Task {
            let network = !Mode.offline && !Mode.lowData && (!Net.shared.expensive || Prefs.d.bool(forKey: "cellStream"))
            let found = await ChapterStore.fetch(b, tracks: t, server: s.server, network: network)
            guard book?.id == b.id, found != chapters else { return }
            chapters = found; lastChapter = nil
            nowPlaying()
        }
        let mark = marks[b.id]
        let track = min(i ?? mark?.track ?? 0, t.count - 1)
        var from = i == nil ? mark?.seconds ?? 0 : start
        SentenceSnap.shared.prepare(b)
        // Coming back to a book after a while: back up a little, as after any pause.
        if i == nil, let mark, mark.track == track { from = openingSpot(from, track: track, since: mark.date) }
        load(track, at: from)
        if switching { remember(started: true) }
        resume()
        save()
        Task {
            let local = Downloads.cover(b.id)
            guard let u = FileManager.default.fileExists(atPath: local.path) ? local : s.server.artURL(b), let (d, _) = try? await URLSession.shared.data(from: u),
                  let img = UIImage(data: d), book?.id == b.id else { return }
            artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            nowPlaying()
        }
    }
    // Where to get one of the book's files from, to listen to a clip of it: the download, else the server.
    func clipSource(_ i: Int) -> URL? {
        guard tracks.indices.contains(i), let id = book?.id else { return nil }
        if let local = Downloads.local(id, tracks[i]) { return local }
        guard !Mode.offline, let server = store?.server else { return nil }
        return server.streamURL(tracks[i], kbps: 0)
    }
    // Seconds into the book right now, read from the audio itself. `time` only moves twice a second, which is
    // too coarse for marking the sentence being said.
    var liveBookSeconds: Double? {
        guard let coarse = bookSeconds else { return nil }
        let now = av.currentTime().seconds
        guard playing, !seeking, now.isFinite, abs(now - time) < 2 else { return coarse }
        return coarse - time + now
    }
    // Which file, and how far into it, a number of seconds into the whole book falls at.
    func trackTime(atBookSeconds seconds: Double) -> (index: Int, time: Double)? {
        var offset = 0.0
        for (i, track) in tracks.enumerated() {
            let length = Double(track.duration ?? 0) / 1000
            if seconds < offset + length || i == tracks.count - 1 { return (i, max(0, min(seconds - offset, length))) }
            offset += length
        }
        return nil
    }
    private func configureSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
            try AVAudioSession.sharedInstance().setSupportsMultichannelContent(true)
        } catch { Log.warn(.playback, "Couldn’t set up the audio session: \(Log.describe(error))") }
    }
    private func activateSession() {
        do { try AVAudioSession.sharedInstance().setActive(true); sessionRefused = false }
        catch { sessionRefused = true; Log.warn(.playback, "Couldn’t activate the audio session: \(Log.describe(error))") }
    }
    private func watchPlayer() {
        statusWatch = av.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            let stalled = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in
                guard let self, player === self.av else { return }
                self.stalledChanged(stalled)
            }
        }
        timeObserver = av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }
    // What force quitting used to do: a brand new audio player. The book and your place stay as they are.
    private func rebuildPlayer() {
        if let timeObserver { av.removeTimeObserver(timeObserver) }
        statusWatch?.invalidate()
        av.pause(); av.replaceCurrentItem(with: nil)
        av = AVPlayer()
        generation += 1; seeking = false; waiting = false; waitingSince = nil
        watchPlayer()
    }
    private func mediaServicesReset() {
        Log.warn(.playback, "iOS restarted its audio system; making a new player")
        configureSession()
        rebuildPlayer()
        if playing { activateSession(); load(index, at: time) }   // paused: play opens the file again
    }
    // Notes in the log how long each wait for audio lasted, and why, to find out what's slow.
    private func stalledChanged(_ stalled: Bool) {
        waiting = stalled
        if stalled {
            if waitingSince == nil { waitingSince = Date() }
        } else if let since = waitingSince {
            waitingSince = nil
            let local = currentIsLocal
            let bitrate: Double = av.currentItem?.accessLog()?.events.last?.observedBitrate ?? 0
            let seconds = String(format: "%.1f", -since.timeIntervalSinceNow)
            Log.info(.playback, "Waited \(seconds) s for audio (\(local ? "downloaded" : "streamed"), \(Net.shared.expensive ? "mobile data" : "Wi-Fi"), \(Int(max(bitrate, 0) / 1000)) kbps seen)")
        }
    }
    private var currentIsLocal: Bool { (av.currentItem?.asset as? AVURLAsset)?.url.isFileURL == true }
    // A downloaded file has nothing to buffer, so it starts at once.
    private func startAudio() {
        if currentIsLocal { av.playImmediately(atRate: speed) } else { av.rate = speed }
    }
    // Low data mode streams small on any network; otherwise only mobile data uses the chosen quality.
    private var wantedKbps: Int { Mode.lowData ? Mode.lowDataKbps : Net.shared.expensive ? Prefs.d.integer(forKey: "cellQuality") : 0 }
    private func startMonitor() {
        health = PlaybackHealth(); stopRecovering()
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.playing else { return }
                self.checkHealth()
            }
        }
    }
    private func checkHealth() {
        let item = av.currentItem
        // No file at all while playing counts as broken.
        let broken = item == nil || item?.status == .failed || av.status == .failed
        let local = tracks.indices.contains(index) && Downloads.local(book?.id ?? "", tracks[index]) != nil
        let airPlay = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        let action = health.check(.init(position: av.currentTime().seconds, seeking: seeking, broken: broken, local: local,
                                        online: Net.shared.online, network: Net.shared.generation,
                                        reconnecting: reconnecting != nil, patience: airPlay ? 3 : 1))
        if action == .moving { return stopRecovering() }
        // A few quiet seconds are ordinary buffering; anything else shows the spinner.
        if action != .wait || health.stuck >= 3 { recovering = true; holdAwake() }
        if action == .wait { return }
        Log.warn(.playback, "No audio for \(health.stuck) s in book \(book?.id ?? "?"), file \(index + 1) (\(local ? "downloaded" : "streamed")): \(action). Item \(item?.status.rawValue ?? -1), player \(av.timeControlStatus.rawValue), seeking \(seeking), \(Log.describe(item?.error ?? av.error))")
        switch action {
        case .nudge:
            activateSession()
            if seeking { chase() }
            else if local || av.timeControlStatus == .paused { startAudio() }   // a stream still waiting is left to wait
        case .reload:
            activateSession(); load(index, at: time)
        case .rebuild:
            rebuildPlayer(); activateSession(); load(index, at: time)
        case .reconnect:
            reconnect(attempt: health.attempts)
        case .giveUp:
            let stream = seeking ? "Your server is taking too long to reach that spot. Downloading the book should fix it."
                : "Couldn’t get audio from your server. Check your connection, then press play to try again."
            pause()
            rebuildPlayer()   // the next press of play starts completely fresh
            notice = sessionRefused ? "iOS wouldn’t let Talehold play, possibly because of a call or another app. Press play to try again."
                : local ? "Couldn’t play this file. Press play to try again; if it keeps happening, remove the download and download it again." : stream
        case .moving, .wait: break
        }
    }
    // A stream that stops usually means the signal dropped, or the server's address or sign-in is out of date.
    private func reconnect(attempt: Int) {
        guard let server = store?.server else { return }
        let id = UUID(), started = generation
        reconnecting = id
        // A lookup that never comes back mustn't block the next try.
        Task {
            try? await Task.sleep(for: .seconds(60))
            if reconnecting == id { reconnecting = nil }
        }
        Task {
            await server.validate(force: true)
            if attempt >= 2 || linkExpiring { await server.renewLinks() }
            guard reconnecting == id else { return }
            reconnecting = nil
            // Paused, moved on, or recovered by itself meanwhile.
            guard playing, generation == started, health.stuck > 0, tracks.indices.contains(index) else { return }
            // The first time, a stream that's only slow keeps what it has, unless the server has moved.
            let open = (av.currentItem?.asset as? AVURLAsset)?.url
            let fresh = server.streamURL(tracks[index], kbps: streamKbps)
            let moved = open?.host != fresh?.host || open?.port != fresh?.port || open?.scheme != fresh?.scheme
            if attempt == 1, !moved, !seeking, av.currentItem?.status == .readyToPlay, av.status != .failed { return }
            if av.status == .failed { rebuildPlayer() }
            activateSession()
            load(index, at: time)
        }
    }
    // Asks iOS for a little more time, in case the silence would otherwise get Talehold suspended.
    private func holdAwake() {
        guard recoveryTask == .invalid else { return }
        recoveryTask = UIApplication.shared.beginBackgroundTask(withName: "Recover playback") { [weak self] in
            MainActor.assumeIsolated { self?.letSleep() }
        }
    }
    private func letSleep() {
        guard recoveryTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recoveryTask)
        recoveryTask = .invalid
    }
    private func stopRecovering() { recovering = false; reconnecting = nil; letSleep() }
    func load(_ i: Int, at seconds: Double = 0) {
        guard let server = store?.server, tracks.indices.contains(i) else { return }
        pausedAt = nil
        index = i; time = seconds
        length = Double(tracks[i].duration ?? 0) / 1000
        paused = false
        let source: URL
        linkExpiry = nil
        if let local = Downloads.local(book?.id ?? "", tracks[i]) {
            source = local   // a downloaded file always wins; no data is used
        } else {
            if Mode.offline {
                av.replaceCurrentItem(with: nil); playing = false
                Log.info(.playback, "Not streaming file \(i + 1) of book \(book?.id ?? "?"): offline mode is on and it isn’t downloaded")
                notice = "Offline mode is on, so only downloaded books play. Turn it off in Settings to stream."
                return
            }
            let mobile = Net.shared.expensive
            if mobile && !Prefs.d.bool(forKey: "cellStream") {
                av.replaceCurrentItem(with: nil); playing = false
                Log.info(.playback, "Not streaming file \(i + 1) of book \(book?.id ?? "?"): streaming on mobile data is off")
                notice = "Streaming on mobile data is off. Change it in Settings or play a download."
                return
            }
            let kbps = wantedKbps
            guard let stream = server.streamURL(tracks[i], kbps: kbps) else {
                Log.error(.playback, "No stream address for file \(i + 1) of book \(book?.id ?? "?")")
                return
            }
            Log.debug(.playback, "Streaming file \(i + 1) of book \(book?.id ?? "?") at \(kbps == 0 ? "original quality" : "\(kbps) kbps")")
            source = stream
            streamKbps = kbps
            linkExpiry = server.linkExpiry
        }
        let item = AVPlayerItem(url: source)
        item.audioTimePitchAlgorithm = .timeDomain
        // Read well ahead on a stream to ride out dead spots: ten minutes on Wi‑Fi, two on mobile data.
        // In Low Data Mode, and for downloads, iOS decides.
        if !source.isFileURL && !Mode.lowData { item.preferredForwardBufferDuration = Net.shared.expensive ? 120 : 600 }
        item.allowedAudioSpatializationFormats = own?.spatial ?? Prefs.d.bool(forKey: "spatial") ? .monoStereoAndMultichannel : []
        let boost = own?.boost ?? Prefs.d.double(forKey: "boost"), level = own?.level ?? Prefs.d.bool(forKey: "level")
        Task { await Sound.attach(to: item, boost: Float(boost), level: level) }
        av.replaceCurrentItem(with: item)
        generation += 1; seeking = false
        jump(seconds)
        if playing && !seeking { startAudio() }
    }
    // Signs in again and reopens the stream at the same place, before the old link stops working.
    private func renewLink(thenPlay: Bool) {
        guard !renewing, let server = store?.server else { return }
        renewing = true
        if thenPlay { preparing = true }
        let id = book?.id, old = linkExpiry, asked = pauses
        Task {
            await server.renewLinks()
            renewing = false
            preparing = false
            guard book?.id == id else { return }
            if let new = server.linkExpiry, new > (old ?? .distantPast) {
                let wasPaused = paused
                load(index, at: time)
                paused = wasPaused   // keeps the rewind after a pause
            } else {
                linkExpiry = Date().addingTimeInterval(120)   // couldn't renew; try again shortly
            }
            if thenPlay && pauses == asked { resume() }
        }
    }
    private var linkExpiring: Bool { linkExpiry.map { $0.timeIntervalSinceNow < 60 } ?? false }
    // `interruption`: carrying on by itself after a call, Siri or a navigation prompt, which backs up by its own setting.
    // `reopen`: back after a long pause, so a downloaded file is opened again rather than trusted.
    func resume(interruption: Bool = false, reopen: Bool = false) {
        guard book != nil else { return }
        interrupted = false
        // Paused a while: you may have carried on somewhere else.
        if let since = pausedAt, since.timeIntervalSinceNow < -300, let book, let store {
            pausedAt = nil
            preparing = true
            let asked = pauses
            Task {
                await catchUp(book, store: store, wait: 3)
                preparing = false
                if self.book?.id == book.id && pauses == asked { resume(interruption: interruption, reopen: true) }
            }
            return
        }
        if linkExpiring && !renewing { return renewLink(thenPlay: true) }
        Log.info(.playback, "Play: item \(av.currentItem?.status.rawValue ?? -1), player \(av.status.rawValue), seeking \(seeking), reopen \(reopen), output \(output)")
        activateSession()   // before opening anything, so the player starts with working audio
        if av.status == .failed || av.currentItem?.status == .failed {
            Log.warn(.playback, "Replacing a player that had failed: \(Log.describe(av.currentItem?.error ?? av.error))")
            rebuildPlayer()
        }
        if av.currentItem == nil || (reopen && currentIsLocal) {
            let wasPaused = paused
            load(index, at: time)
            paused = wasPaused   // keeps the rewind after a pause
        }
        guard av.currentItem != nil else { return }
        pausedAt = nil
        if let end = sleepAt, end <= Date() { sleepAt = nil }   // ran out while paused
        if paused { seek(resumeSpot(afterInterruption: interruption)); paused = false }
        lastPlayed = nil
        playing = true
        if !seeking { startAudio() }   // a jump still under way starts playback itself
        startMonitor()
        nowPlaying()
        updateShake()
    }
    func pause() {
        let was = playing
        monitor?.cancel(); stopRecovering()
        pauses += 1; preparing = false
        av.pause(); av.volume = 1; playing = false; paused = true; save()
        updateShake()
        Stats.shared.stopped()
        // Only a real pause is news to the server. Reporting an old one would undo listening done elsewhere.
        if was { pausedAt = Date(); lastPlayed = Date(); report(.paused); CloudSync.shared.later() }
        nowPlaying()
    }
    func toggle() { playing || preparing ? pause() : resume() }
    // With Snap to Sentences on, a skip lands at the start of a sentence, and a skip forward never lands behind you.
    func skip(_ s: Double) {
        let target = min(max(time + s, 0), max(length - 1, 0))
        seek(s < 0 ? snapped(target, inTrack: index) : snapped(target, inTrack: index, after: time))
    }
    // Where playback picks up after a pause.
    private func resumeSpot(afterInterruption: Bool) -> Double {
        if afterInterruption {
            return rewindSpot(from: time, track: index, back: Double(Prefs.d.integer(forKey: "autoRewindInterrupt")), toChapterStart: false)
        }
        // A book with its own setting always backs up that many seconds.
        if let fixed = own?.rewind { return rewindSpot(from: time, track: index, back: Double(fixed), toChapterStart: false) }
        guard Prefs.d.bool(forKey: "autoRewindResume") else { return time }
        return rewindSpot(from: time, track: index, back: Player.rewind(afterAway: -(lastPlayed ?? Date()).timeIntervalSinceNow), toChapterStart: true)
    }
    // The same for opening a book you stopped listening to earlier, `since` when you last heard it.
    private func openingSpot(_ seconds: Double, track: Int, since date: Date) -> Double {
        if let fixed = own?.rewind { return rewindSpot(from: seconds, track: track, back: Double(fixed), toChapterStart: false) }
        guard Prefs.d.bool(forKey: "autoRewindResume") else { return seconds }
        return rewindSpot(from: seconds, track: track, back: Player.rewind(afterAway: -date.timeIntervalSinceNow), toChapterStart: true)
    }
    private func interruption(_ kind: AVAudioSession.InterruptionType, _ options: AVAudioSession.InterruptionOptions) {
        switch kind {
        case .began:
            Log.info(.playback, "Audio interrupted\(playing ? ", pausing" : "")")
            if playing { interrupted = true; pause() }
        case .ended:
            Log.info(.playback, "Interruption ended (iOS says resume: \(options.contains(.shouldResume) ? "yes" : "no"), Talehold paused it: \(interrupted ? "yes" : "no"))")
            guard interrupted else { return }
            interrupted = false
            if options.contains(.shouldResume) { resume(interruption: true) }
        @unknown default: break
        }
    }
    // Only one seek runs at a time; rapid scrubbing just moves the target.
    func seek(_ s: Double) {
        health = PlaybackHealth()   // a new spot gets a fresh allowance
        jump(s)
    }
    private func jump(_ s: Double) {
        time = s; target = s; lastChapter = nil
        chase()
        nowPlaying()
    }
    private func chase() {
        guard let s = target, av.currentItem != nil else { return }
        seeking = true
        seekNumber += 1
        let number = seekNumber
        av.pause()   // otherwise a stream plays from its beginning until the jump lands
        let started = generation, asked = Date()
        let slack = CMTime(seconds: 0.5, preferredTimescale: 600)
        av.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: slack, toleranceAfter: slack) { [weak self] done in
            Task { @MainActor in
                guard let self, self.generation == started, self.seekNumber == number else { return }
                if done {
                    self.seeking = false
                    let took = Date().timeIntervalSince(asked)
                    if took > 3 { Log.info(.playback, "Jumping to \(Int(s)) s took \(Int(took)) s") }
                    if self.playing { self.startAudio() }
                } else {
                    // Not there, so don't count from here. Try again shortly.
                    try? await Task.sleep(for: .seconds(1))
                    if self.generation == started, self.seekNumber == number, self.av.currentItem?.status != .failed { self.chase() }
                }
            }
        }
    }
    // Changing speed in the player sticks to that book. The default is set in Settings.
    func setSpeed(_ s: Float) {
        guard let id = book?.id else { return setDefaultSpeed(s) }
        var p = bookPrefs[id] ?? BookPrefs()
        p.speed = s
        setPrefs(p, for: id)
    }
    func setDefaultSpeed(_ s: Float) { defaultSpeed = s; Prefs.d.set(s, forKey: "speed"); applySpeed() }
    func applySpeed() { if playing && !seeking { av.rate = speed }; nowPlaying() }
    func stop() { if playing { pause() } else { save() }; unload() }
    // Lets go of the book without saving or reporting anything.
    func unload() { monitor?.cancel(); stopRecovering(); av.replaceCurrentItem(with: nil); playing = false; pausedAt = nil; book = nil; updateShake(); WidgetSync.shared.end(); WidgetSync.shared.refresh(self) }
    // Moves the loaded, paused book to a newer place from the server. The stream reopens when you press play.
    func move(to i: Int, at seconds: Double) {
        guard !playing, tracks.indices.contains(i) else { return }
        av.replaceCurrentItem(with: nil); generation += 1; seeking = false; target = nil
        index = i; time = seconds; length = Double(tracks[i].duration ?? 0) / 1000
        nowPlaying()
    }
    // Makes the screens and lock screen redraw, for playback that started while Talehold was in the background.
    func refresh() { let current = book; book = current; if current != nil { nowPlaying() } else { WidgetSync.shared.end(); WidgetSync.shared.refresh(self) } }

    private func tick(_ s: Double) {
        guard playing, !seeking, s.isFinite else { return }
        time = s
        Stats.shared.tick()
        if linkExpiring { renewLink(thenPlay: false) }
        ticks += 1
        if ticks % 20 == 0 { save() }                  // every 10 s, on the phone
        if ticks % 60 == 0 { report(.playing) }       // every 30 s, to the server
        if ticks % 60 == 30 { downloadNext() }         // every 30 s
        if ticks % 4 == 0 { SentenceSnap.shared.keepListening(player: self) }   // every 2 s, when Snap to Sentences is on
        if Prefs.d.bool(forKey: "lockTimeLeft") {      // the time left in the book on the lock screen changes by the minute
            let minutes = Int(bookLeftAtSpeed / 60)
            if minutes != lastLeft { lastLeft = minutes; nowPlaying() }
        }
        let number = span.number
        if let last = lastChapter, last.track == index, last.number != number {
            lastChapter = (index, number)
            if sleepAtChapterEnd {
                if sleepSkips > 0 { sleepSkips -= 1 } else { return fallAsleep() }
            }
            nowPlaying()
        }
        lastChapter = (index, number)
        // The last 20 seconds of a timer fade out.
        if let left = sleepRemaining {
            if sleepAt != nil && left <= 0 { return fallAsleep() }
            av.volume = Float(min(max(left / 20, 0.05), 1))
        } else { av.volume = 1 }
    }
    private func fallAsleep() { pause(); sleep(minutes: 0) }
    // Once you're near the end of a book, downloads the next one in its collection, if that's turned on.
    // On mobile data it waits for Wi‑Fi, unless downloading on mobile data is allowed and low data mode is off.
    private func downloadNext() {
        guard Prefs.d.bool(forKey: "autoNext"), !Mode.offline, let book, let store, let downloads = Downloads.current,
              !autoTried.contains(book.id) else { return }
        let total = tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 }
        let done = tracks.prefix(index).reduce(time) { $0 + Double($1.duration ?? 0) / 1000 }
        guard total > 0, done / total * 100 >= Double(Prefs.d.integer(forKey: "autoNextAt")) else { return }
        if Net.shared.expensive && !(Prefs.d.bool(forKey: "cellDownloads") && !Mode.lowData) { return }
        autoTried.insert(book.id)
        guard let next = store.nextInCollection(after: book.id, skip: { self.finished($0) }),
              downloads.saved[next.id] == nil, downloads.active[next.id] == nil else { return }
        Task {
            guard let t = try? await store.server.tracks(next) else { autoTried.remove(book.id); return }
            downloads.start(next, tracks: t, server: store.server)
        }
    }
    private func finished() {
        report(.stopped)
        if Prefs.d.bool(forKey: "syncProgress"), let now = snapshot(.stopped) { store?.server.finishedPart(now) }
        if index + 1 < tracks.count {
            load(index + 1); save()
            // The end of a file is the end of a chapter too.
            if sleepAtChapterEnd { if sleepSkips > 0 { sleepSkips -= 1 } else { fallAsleep() } }
        }
        else if let book {
            playing = false; marks[book.id] = nil; persist(); setFinished(book.id, true)
            if sleepAtChapterEnd { sleep(minutes: 0) }
            Stats.shared.stopped(); Stats.shared.finished(book); ReadingList.shared.finished(book)
            NotificationCenter.default.post(name: .bookFinished, object: book.id)
            guard let next = queue.first, let store else { WidgetSync.shared.end(); return }
            let rest = Array(queue.dropFirst())
            Task {
                guard let t = try? await store.server.tracks(next) else { return }
                play(next, tracks: t, store: store)
                queue = rest
            }
        }
    }
    private func snapshot(_ state: PlaybackState) -> PlaybackUpdate? {
        guard let book, tracks.indices.contains(index) else { return nil }
        return PlaybackUpdate(book: book, tracks: tracks, index: index, seconds: time, state: state)
    }
    private func report(_ state: PlaybackState) {
        if Prefs.d.bool(forKey: "syncProgress"), let now = snapshot(state) { store?.server.report(now) }
    }
    private func save() {
        guard let book, tracks.indices.contains(index) else { return }
        let total = tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 }
        let done = tracks.prefix(index).reduce(time) { $0 + Double($1.duration ?? 0) / 1000 }
        // The date says when you were last *here*, so saving an untouched position again doesn't make it look new.
        let old = marks[book.id]
        let date = old.map { $0.track == index && abs($0.seconds - time) < 1 ? $0.date : Date() } ?? Date()
        marks[book.id] = Bookmark(book: book, track: index, seconds: time, progress: total > 0 ? min(done / total, 1) : 0, date: date, length: total)
        persist()
        if finished(book) { Stats.shared.finished(book); ReadingList.shared.finished(book) }   // stopping in the closing credits counts
    }
    func persist() {
        UserDefaults.standard.set(try? JSONEncoder().encode(marks), forKey: Scope.key("marks"))
        WidgetSync.shared.refresh(self)
    }
    // After switching servers: that server's positions and finished books.
    func loadSaved() {
        marks = UserDefaults.standard.data(forKey: Scope.key("marks")).flatMap { try? JSONDecoder().decode([String: Bookmark].self, from: $0) } ?? [:]
        finishedIDs = Set(Prefs.d.stringArray(forKey: Scope.key("finished")) ?? [])
        bookmarks = Player.stored("bookmarks")
        bookPrefs = Player.stored("bookPrefs")
        queue = []
        WidgetSync.shared.refresh(self)
    }
    private func nowPlaying() {
        guard let book, tracks.indices.contains(index) else { return }
        let c = MPRemoteCommandCenter.shared()
        c.skipBackwardCommand.preferredIntervals = [NSNumber(value: skipBack)]
        c.skipForwardCommand.preferredIntervals = [NSNumber(value: skipForward)]
        c.changePlaybackPositionCommand.isEnabled = Prefs.d.bool(forKey: "lockSlider")   // Lock Screen Slider
        let chapter = span, shown = shownTimes
        var album = book.title
        if Prefs.d.bool(forKey: "lockTimeLeft") { album += " · " + timeLeftText(bookLeftAtSpeed) }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: chapter.title, MPMediaItemPropertyAlbumTitle: album,
            MPMediaItemPropertyArtist: book.author, MPMediaItemPropertyPlaybackDuration: shown.length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: shown.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0]
        info[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        WidgetSync.shared.refresh(self)
    }
}
