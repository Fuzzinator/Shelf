import SwiftUI
import AVFoundation
import MediaPlayer

struct Bookmark: Codable { var book: Item; var track: Int; var seconds, progress: Double; var date: Date }

@MainActor @Observable final class Player {
    var book: Item?
    var tracks: [Item] = []
    var index = 0
    var time = 0.0
    var length = 0.0
    var playing = false
    var speed = Prefs.d.float(forKey: "speed")
    var notice: String?
    private var paused = false
    var sleepAt: Date?
    var marks: [String: Bookmark] = (UserDefaults.standard.data(forKey: "marks"))
        .flatMap { try? JSONDecoder().decode([String: Bookmark].self, from: $0) } ?? [:]
    private let av = AVPlayer()
    private var plex: Plex?
    private var artwork: MPMediaItemArtwork?
    private var ticks = 0

    init() {
        Prefs.register()
        speed = Prefs.d.float(forKey: "speed")
        Net.shared.changed = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.playing, let id = self.book?.id, self.tracks.indices.contains(self.index),
                      !FileManager.default.fileExists(atPath: Downloads.file(id, self.tracks[self.index]).path) else { return }
                self.load(self.index, at: self.time)
            }
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        av.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finished() }
        }
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.resume() }; return .success }
        c.pauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.toggle() }; return .success }
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipBackwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(-Double(Prefs.d.integer(forKey: "skipBack"))) }; return .success }
        c.skipForwardCommand.preferredIntervals = [30]
        c.skipForwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(Double(Prefs.d.integer(forKey: "skipForward"))) }; return .success }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { MainActor.assumeIsolated { self?.seek(e.positionTime) } }
            return .success
        }
    }

    func play(_ b: Item, tracks t: [Item], plex p: Plex, at i: Int? = nil) {
        guard !t.isEmpty else { return }
        if book != nil { save() }
        plex = p; book = b; tracks = t; artwork = nil
        let mark = marks[b.id]
        load(min(i ?? mark?.track ?? 0, t.count - 1), at: i == nil ? mark?.seconds ?? 0 : 0)
        resume()
        Task {
            let local = Downloads.cover(b.id)
            guard let u = FileManager.default.fileExists(atPath: local.path) ? local : p.art(b), let (d, _) = try? await URLSession.shared.data(from: u),
                  let img = UIImage(data: d), book?.id == b.id else { return }
            artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
            nowPlaying()
        }
    }
    func load(_ i: Int, at seconds: Double = 0) {
        guard let plex, tracks.indices.contains(i), let key = tracks[i].Media?.first?.Part.first?.key else { return }
        index = i; time = seconds
        length = Double(tracks[i].duration ?? 0) / 1000
        let local = Downloads.file(book?.id ?? "", tracks[i])
        var source = local
        paused = false
        if !FileManager.default.fileExists(atPath: local.path) {
            let mobile = Net.shared.expensive
            if mobile && !Prefs.d.bool(forKey: "cellStream") {
                av.replaceCurrentItem(with: nil); playing = false
                notice = "Streaming on mobile data is off. Change it in Settings or play a download."
                return
            }
            let kbps = Prefs.d.integer(forKey: "cellQuality")
            source = mobile && kbps > 0 ? plex.transcode(tracks[i], kbps: kbps) : plex.media(key)
        }
        let item = AVPlayerItem(url: source)
        item.audioTimePitchAlgorithm = .timeDomain
        av.replaceCurrentItem(with: item)
        seek(seconds)
        if playing { av.rate = speed }
    }
    func resume() {
        if av.currentItem == nil { load(index, at: time) }
        guard av.currentItem != nil else { return }
        if paused { seek(max(time - Double(Prefs.d.integer(forKey: "rewind")), 0)); paused = false }
        try? AVAudioSession.sharedInstance().setActive(true)
        av.rate = speed; playing = true; nowPlaying()
    }
    func pause() { av.pause(); playing = false; paused = true; save(); report("paused"); nowPlaying() }
    func toggle() { playing ? pause() : resume() }
    func skip(_ s: Double) { seek(min(max(time + s, 0), max(length - 1, 0))) }
    func seek(_ s: Double) {
        time = s
        av.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        nowPlaying()
    }
    func setSpeed(_ s: Float) { speed = s; Prefs.d.set(s, forKey: "speed"); if playing { av.rate = s }; nowPlaying() }
    func stop() { if book != nil { pause() }; av.replaceCurrentItem(with: nil); book = nil }

    private func tick(_ s: Double) {
        guard playing, s.isFinite else { return }
        time = s
        playing = av.timeControlStatus != .paused   // follows calls and unplugged headphones
        ticks += 1
        if ticks % 20 == 0 { save(); report("playing") }
        if let end = sleepAt, Date() >= end { sleepAt = nil; pause() }
    }
    private func finished() {
        report("stopped")
        if Prefs.d.bool(forKey: "syncProgress"), tracks.indices.contains(index) { plex?.scrobble(tracks[index]) }
        if index + 1 < tracks.count { load(index + 1); save() }
        else if let book { playing = false; marks[book.id] = nil; persist() }
    }
    private func report(_ state: String) {
        if Prefs.d.bool(forKey: "syncProgress"), tracks.indices.contains(index) { plex?.report(tracks[index], state: state, seconds: time) }
    }
    private func save() {
        guard let book, tracks.indices.contains(index) else { return }
        let total = tracks.reduce(0.0) { $0 + Double($1.duration ?? 0) / 1000 }
        let done = tracks.prefix(index).reduce(time) { $0 + Double($1.duration ?? 0) / 1000 }
        marks[book.id] = Bookmark(book: book, track: index, seconds: time, progress: total > 0 ? min(done / total, 1) : 0, date: Date())
        persist()
    }
    func persist() { UserDefaults.standard.set(try? JSONEncoder().encode(marks), forKey: "marks") }
    private func nowPlaying() {
        guard let book, tracks.indices.contains(index) else { return }
        let c = MPRemoteCommandCenter.shared()
        c.skipBackwardCommand.preferredIntervals = [NSNumber(value: Prefs.d.integer(forKey: "skipBack"))]
        c.skipForwardCommand.preferredIntervals = [NSNumber(value: Prefs.d.integer(forKey: "skipForward"))]
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: book.folder == nil ? tracks[index].label(index + 1) : tracks[index].title, MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyArtist: book.author, MPMediaItemPropertyPlaybackDuration: length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0]
        info[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
