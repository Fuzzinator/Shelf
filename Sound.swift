import AVFoundation
import MediaToolbox

// Volume boost and leveling, applied to the audio as it plays.
enum Sound {
    static var boost: Float = 1
    static var level = false
    static var auto: Float = 1   // current leveling gain

    @MainActor
    static func attach(to item: AVPlayerItem, boost amount: Float, level even: Bool) async {
        boost = max(amount, 1)
        level = even
        auto = 1
        guard boost > 1 || level, let track = try? await item.asset.loadTracks(withMediaType: .audio).first else { return }
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: nil,
            init: nil, finalize: nil, prepare: nil, unprepare: nil, process: process)
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap) == noErr else { return }
        let input = AVMutableAudioMixInputParameters(track: track)
        input.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        item.audioMix = mix
    }

    private static let process: MTAudioProcessingTapProcessCallback = { tap, frames, _, list, framesOut, flagsOut in
        guard MTAudioProcessingTapGetSourceAudio(tap, frames, list, flagsOut, nil, framesOut) == noErr else { return }
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = data.assumingMemoryBound(to: Float.self)
            if Sound.level && count > 0 {
                var sum: Float = 0
                for i in 0..<count { sum += samples[i] * samples[i] }
                let loudness = (sum / Float(count)).squareRoot()
                // Ease toward a steady speech level; leave silence alone.
                if loudness > 0.005 { Sound.auto += (min(max(0.12 / loudness, 0.5), 3) - Sound.auto) * 0.05 }
            }
            let gain = Sound.boost * (Sound.level ? Sound.auto : 1)
            for i in 0..<count {
                let x = samples[i] * gain
                // Soft limit the peaks so boosting doesn't crackle.
                let a = abs(x)
                samples[i] = a <= 0.8 ? x : (x < 0 ? -1 : 1) * (0.8 + 0.2 * tanhf((a - 0.8) / 0.2))
            }
        }
    }
}
