import Foundation
import AVFoundation
import Speech

// Apple's newer speech recognition, in iOS 26, which can take long audio. Phones on older iOS, and older versions of
// Xcode, go without it and use the short-clip recognizer instead. If this file ever stops compiling, replace its
// contents with the plain version in the #else below.
#if compiler(>=6.2)
enum ModernSpeech {
    static func available(for locale: Locale) async -> Bool {
        guard #available(iOS 26.0, *) else { return false }
        guard SpeechTranscriber.isAvailable else { return false }
        return await SpeechTranscriber.supportedLocale(equivalentTo: locale) != nil
    }
    static func transcribe(_ file: URL, locale: Locale) async throws -> [Utterance]? {
        guard #available(iOS 26.0, *) else { return nil }
        return try await run(file, locale: locale)
    }

    @available(iOS 26.0, *)
    private static func run(_ file: URL, locale: Locale) async throws -> [Utterance]? {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else { return nil }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        // The language is downloaded the first time.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) { try await request.downloadAndInstall() }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let audio = try AVAudioFile(forReading: file)
        let collector = Task { () throws -> [Utterance] in
            var out: [Utterance] = []
            for try await result in transcriber.results {
                var plain = ""
                var marks: [(Int, Double)] = []
                for run in result.text.runs {
                    let piece = String(result.text[run.range].characters)
                    if let range = run.audioTimeRange {
                        marks.append((plain.count, range.start.seconds))
                        marks.append((plain.count + piece.count, range.end.seconds))
                    }
                    plain += piece
                }
                out.append(Utterance(text: plain, marks: marks, start: result.range.start.seconds, end: result.range.end.seconds))
            }
            return out
        }
        if let last = try await analyzer.analyzeSequence(from: audio) { try await analyzer.finalizeAndFinish(through: last) }
        else { await analyzer.cancelAndFinishNow() }
        return try await collector.value
    }
}
#else
enum ModernSpeech {
    static func available(for locale: Locale) async -> Bool { false }
    static func transcribe(_ file: URL, locale: Locale) async throws -> [Utterance]? { nil }
}
#endif
