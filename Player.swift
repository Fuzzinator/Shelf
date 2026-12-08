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
    var speed: Float = 1
    var sleepAt: Date?
    var marks: [String: Bookmark] = (UserDefaults.standard.data(forKey: "marks"))
        .flatMap { try? JSONDecoder().decode([String: Bookmark].self, from: $0) } ?? [:]
    private let av = AVPlayer()
    private var plex: Plex?
    private var artwork: MPMediaItemArtwork?
    private var ticks = 0

    init() {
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
        c.skipBackwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(-15) }; return .success }
        c.skipForwardCommand.preferredIntervals = [30]
        c.skipForwardCommand.addTarget { [weak self] _ in MainActor.assumeIsolated { self?.skip(30) }; return .success }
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
        let item = AVPlayerItem(url: FileManager.default.fileExists(atPath: local.path) ? local : plex.media(key))
        item.audioTimePitchAlgorithm = .timeDomain
        av.replaceCurrentItem(with: item)
        seek(seconds)
        if playing { av.rate = speed }
    }
    func resume() {
        try? AVAudioSession.sharedInstance().setActive(true)
        av.rate = speed; playing = true; nowPlaying()
    }
    func pause() { av.pause(); playing = false; save(); report("paused"); nowPlaying() }
    func toggle() { playing ? pause() : resume() }
    func skip(_ s: Double) { seek(min(max(time + s, 0), max(length - 1, 0))) }
    func seek(_ s: Double) {
        time = s
        av.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        nowPlaying()
    }
    func setSpeed(_ s: Float) { speed = s; if playing { av.rate = s }; nowPlaying() }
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
        if tracks.indices.contains(index) { plex?.scrobble(tracks[index]) }
        if index + 1 < tracks.count { load(index + 1); save() }
        else if let book { playing = false; marks[book.id] = nil; persist() }
    }
    private func report(_ state: String) {
        if tracks.indices.contains(index) { plex?.report(tracks[index], state: state, seconds: time) }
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
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: book.folder == nil ? tracks[index].label(index + 1) : tracks[index].title, MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyArtist: book.author, MPMediaItemPropertyPlaybackDuration: length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? speed : 0]
        info[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
