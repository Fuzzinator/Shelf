import Foundation

// Decides what to do when Talehold says it's playing but the audio isn't moving. Checked once a second.
// Kept apart from the audio engine so the rules are easy to read and change.
struct PlaybackHealth {
    enum Action: Equatable {
        case moving      // audio is advancing
        case wait        // not advancing, give it a moment
        case nudge       // activate the audio session and start again
        case reload      // open the downloaded file again
        case rebuild     // throw the audio player away and make a new one
        case reconnect   // stream: look the server up and, if needed, reopen the stream
        case giveUp      // stop, and say so
    }
    struct Reading {
        var position: Double   // seconds into the file
        var seeking, broken, local: Bool   // broken: the player or the file reports a failure
        var online: Bool
        var network: Int       // changes whenever the connection does
        var reconnecting: Bool // a reconnect is still under way
        var patience: Int      // stretches a download's limits for slow outputs such as AirPlay
        var now = Date()
    }
    static let streamLimit: TimeInterval = 600   // how long a stream is retried before pausing

    private(set) var stuck = 0    // checks in a row without progress
    private(set) var attempts = 0 // reconnects tried during this stall
    private var quiet = 0         // checks since the last reconnect finished
    private var last: Double?
    private var since: Date?      // when the stall began
    private var network: Int?     // the connection at the last attempt

    mutating func check(_ r: Reading) -> Action {
        let step = r.position - (last ?? r.position)
        last = r.position
        // A large step is a jump landing, not listening.
        if !r.seeking, !r.broken, step > 0.2, step < 8 {
            stuck = 0; attempts = 0; quiet = 0; since = nil; network = r.network
            return .moving
        }
        stuck += 1
        if r.local {
            if r.broken, stuck < 7 * r.patience { stuck = 7 * r.patience }
            switch stuck {
            case 2 * r.patience: return .nudge
            case 4 * r.patience: return .reload
            case 7 * r.patience: return .rebuild
            case (12 * r.patience)...: return .giveUp
            default: return .wait
            }
        }
        if since == nil { since = r.now }
        if network == nil { network = r.network }
        // Measured by the clock, so a phone that slept through a stall doesn't start talking hours later.
        if r.now.timeIntervalSince(since ?? r.now) >= Self.streamLimit { return .giveUp }
        // Let a reconnect finish before judging it, and don't try at all with no connection.
        if r.reconnecting || !r.online { quiet = 0; return .wait }
        quiet += 1
        let changed = network != r.network && stuck >= 3   // signal is back, or Wi‑Fi became mobile data
        let due: Int
        if r.seeking { due = 45 }                              // a server can be slow to reach a far spot
        else if attempts == 0 { due = r.broken ? 1 : 12 }
        else { due = [5, 10, 20, 30][min(attempts - 1, 3)] }   // back off, so a struggling server isn't hammered
        if changed || quiet >= due {
            if r.seeking, !changed, attempts >= 2 { return .giveUp }
            attempts += 1; quiet = 0; network = r.network
            return .reconnect
        }
        return stuck == 3 ? .nudge : .wait
    }
}
