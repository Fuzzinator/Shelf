import CoreMotion

extension Player {
    var sleepOn: Bool { sleepAt != nil || sleepAtChapterEnd }
    // 0 turns the timer off.
    func sleep(minutes: Int) {
        sleepAtChapterEnd = false; sleepSkips = 0; sleepMinutes = minutes
        sleepAt = minutes > 0 ? Date() + Double(minutes * 60) : nil
        setVolume(1)
        updateShake()
    }
    func sleepAtEndOfChapter() {
        sleep(minutes: 0)
        sleepAtChapterEnd = true
        updateShake()
    }
    // Seconds until playback stops, when that's known.
    var sleepRemaining: Double? {
        if let sleepAt { return sleepAt.timeIntervalSinceNow }
        if sleepAtChapterEnd && sleepSkips == 0 { return max(span.end - time, 0) / Double(max(speed, 0.1)) }
        return nil
    }
    // A shake in the last minute starts the timer over, or lets one more chapter play.
    func extendSleep() {
        guard playing, let left = sleepRemaining, left < 60 else { return }
        if sleepAtChapterEnd { sleepSkips = 1 } else { sleepAt = Date() + Double(sleepMinutes * 60) }
        setVolume(1)
    }
    // Only listens while there's a timer to extend, to save battery.
    func updateShake() {
        Shake.shared.listen(playing && sleepOn && (Prefs.d.object(forKey: "shakeSleep") as? Bool ?? true)) { [weak self] in
            self?.extendSleep()
        }
    }
}

// Uses the motion sensor directly, so it works with the screen locked.
@MainActor final class Shake {
    static let shared = Shake()
    private let motion = CMMotionManager()
    private var last = Date.distantPast
    func listen(_ on: Bool, action: @escaping @MainActor () -> Void) {
        guard on else { return motion.stopAccelerometerUpdates() }
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 0.1
        motion.startAccelerometerUpdates(to: .main) { [weak self] data, _ in
            guard let a = data?.acceleration else { return }
            let force = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            MainActor.assumeIsolated {
                guard let self, force > 2.3, self.last.timeIntervalSinceNow < -2 else { return }
                self.last = Date()
                action()
            }
        }
    }
}
