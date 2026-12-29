import SwiftUI
import NaturalLanguage

// A book's language, as a two-letter code. Audiobooktalehold can say; otherwise it's worked out on the phone
// from the description, which keeps working for Plex, where nothing records it.
enum BookLanguage {
    // "english" → "en", built from the names iOS knows.
    private static let names: [String: String] = {
        var found: [String: String] = [:]
        let english = Locale(identifier: "en")
        for code in Locale.LanguageCode.isoLanguageCodes {
            if let name = english.localizedString(forLanguageCode: code.identifier)?.lowercased() { found[name] = code.identifier }
        }
        return found
    }()
    // Three-letter codes, which book metadata often uses.
    private static let threeLetter = ["eng": "en", "fra": "fr", "fre": "fr", "deu": "de", "ger": "de", "spa": "es", "ita": "it",
                                      "por": "pt", "rus": "ru", "jpn": "ja", "zho": "zh", "chi": "zh", "kor": "ko", "nld": "nl",
                                      "dut": "nl", "swe": "sv", "pol": "pl", "nor": "no", "dan": "da", "fin": "fi", "ces": "cs",
                                      "cze": "cs", "ell": "el", "gre": "el", "heb": "he", "ara": "ar", "hin": "hi", "tur": "tr"]

    static func normalize(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !text.isEmpty else { return nil }
        if let dash = text.firstIndex(where: { $0 == "-" || $0 == "_" }) { text = String(text[..<dash]) }   // en-US, zh-Hans
        if text.count == 2 { return text }
        return threeLetter[text] ?? names[text]
    }
    // Nil when it isn't clear enough to say.
    static func detect(title: String, summary: String?) -> String? {
        let text = [title, summary ?? ""].joined(separator: ". ")
        guard text.count > 30 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first, best.value > 0.6 else { return nil }
        return normalize(best.key.rawValue)
    }
    static func name(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code)?.localizedCapitalized ?? code.uppercased()
    }
}

extension LibraryStore {
    // Works out each book's language in the background. A guess is kept, so it's only made once per book.
    func noteLanguages(_ books: [Item]) {
        let key = Scope.key("bookLanguages")
        let cached = Prefs.d.dictionary(forKey: key) as? [String: String] ?? [:]
        Task {
            let (all, guessed) = await Task.detached(priority: .utility) { () -> ([String: String], [String: String]) in
                var all: [String: String] = [:], guessed: [String: String] = [:]
                for book in books {
                    if let said = BookLanguage.normalize(book.language) { all[book.id] = said }
                    else if let kept = cached[book.id] { if !kept.isEmpty { all[book.id] = kept } }
                    else {
                        let found = BookLanguage.detect(title: book.title, summary: book.summary)
                        guessed[book.id] = found ?? ""   // "" so an unclear one isn't tried again
                        if let found { all[book.id] = found }
                    }
                }
                return (all, guessed)
            }.value
            if !guessed.isEmpty { Prefs.d.set(cached.merging(guessed) { _, new in new }, forKey: key) }
            languages = all
        }
    }
    // Languages in the library, the most common first. Only worth offering when there's a choice.
    var languageChoices: [String] {
        Dictionary(grouping: languages.values, by: { $0 }).sorted { $0.value.count > $1.value.count }.map(\.key)
    }
}
