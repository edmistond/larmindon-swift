import Foundation

/// Masks profanity in English caption text, for providers with no filter of their own
/// (Soniox). Apple's recognizer filters itself (`etiquetteReplacements`).
///
/// Deliberately small and literal (plan: `plans/soniox-profanity-filter-plan.md`): it
/// matches whole words from a reviewed list, case-insensitively, plus a few explicit
/// spaced-out forms. No fuzzy or substring matching, so "Scunthorpe", "assistance" and
/// "wash it" are left alone, and ambiguous words ("dick", "cock", "a hole") are kept:
/// a missed swear is better than a mangled innocent word.
public struct ProfanityFilter: Sendable {
    /// What a matched word or phrase becomes. Fixed length, so it doesn't hint at the word.
    public static let mask = "****"

    /// Every inflection and compound is listed explicitly rather than derived.
    static let words: Set<String> = [
        "fuck", "fucks", "fucked", "fucker", "fuckers", "fucking", "fuckin", "fuckup", "fuckups",
        "fuckwit", "fuckwits", "fuckface", "motherfucker", "motherfuckers", "motherfucking",
        "motherfuckin", "clusterfuck", "clusterfucks", "fuckhead", "fuckheads",
        "shit", "shits", "shitty", "shitting", "shitted", "shithead", "shitheads", "shitshow",
        "shitstorm", "bullshit", "bullshitting", "bullshitter", "horseshit", "dipshit",
        "dipshits", "batshit", "apeshit",
        "cunt", "cunts",
        "asshole", "assholes", "arsehole", "arseholes",
        "bitch", "bitches", "bitching", "bitchy",
        "bastard", "bastards",
        "dickhead", "dickheads",
        "twat", "twats", "wanker", "wankers",
        "goddamn", "goddamned", "goddammit", "goddamnit",
    ]

    /// Spaced-out forms, as word sequences. Each must match whole words at both ends, so
    /// "sh it" matches but "wash it" and "sh item" don't.
    static let phrases: [[String]] = [
        ["sh", "it"],
        ["bull", "shit"],
        ["mother", "fucker"],
        ["mother", "fuckers"],
        ["mother", "fucking"],
    ]

    public init() {}

    public func filter(_ text: String) -> String {
        let words = Self.wordRanges(in: text)
        guard !words.isEmpty else { return text }

        var masked: [Range<String.Index>] = []
        var index = 0
        while index < words.count {
            if let length = phraseLength(at: index, words: words, in: text) {
                masked.append(words[index].range.lowerBound..<words[index + length - 1].range.upperBound)
                index += length
            } else {
                if Self.words.contains(words[index].lowercased) {
                    masked.append(words[index].range)
                }
                index += 1
            }
        }
        guard !masked.isEmpty else { return text }

        var result = ""
        var cursor = text.startIndex
        for range in masked {
            result += text[cursor..<range.lowerBound]
            result += Self.mask
            cursor = range.upperBound
        }
        result += text[cursor...]
        return result
    }

    /// How many words a phrase starting at `index` spans, if one does. Its words must be
    /// separated by spaces only, so a phrase never crosses a sentence or a line.
    private func phraseLength(at index: Int, words: [Word], in text: String) -> Int? {
        for phrase in Self.phrases where index + phrase.count <= words.count {
            let candidate = words[index..<index + phrase.count]
            guard zip(candidate, phrase).allSatisfy({ $0.lowercased == $1 }) else { continue }
            let separatedBySpaces = zip(candidate, candidate.dropFirst()).allSatisfy { first, second in
                text[first.range.upperBound..<second.range.lowerBound].allSatisfy { $0 == " " }
            }
            if separatedBySpaces { return phrase.count }
        }
        return nil
    }

    struct Word {
        let range: Range<String.Index>
        let lowercased: String
    }

    /// Runs of letters, with an apostrophe inside a word ("don't") kept as part of it. An
    /// apostrophe at the end ("fuckin'") is left outside, as punctuation.
    static func wordRanges(in text: String) -> [Word] {
        var words: [Word] = []
        var start: String.Index?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            let isInnerApostrophe =
                start != nil && (character == "'" || character == "’")
                && next < text.endIndex && text[next].isLetter
            if character.isLetter || isInnerApostrophe {
                if start == nil { start = index }
            } else if let wordStart = start {
                words.append(Word(range: wordStart..<index, lowercased: text[wordStart..<index].lowercased()))
                start = nil
            }
            index = next
        }
        if let wordStart = start {
            words.append(Word(range: wordStart..<text.endIndex, lowercased: text[wordStart...].lowercased()))
        }
        return words
    }
}
