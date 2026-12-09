import AVFAudio
import Foundation

struct SonioxSpeakerSegmentFormatter {
    static func segments(tokens: [SonioxToken]) -> [CaptionSegment] {
        untrimmedSegments(tokens: tokens).compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : CaptionSegment(text: text, speakerID: segment.speakerID)
        }
    }

    /// Splits at speaker changes, keeping each segment's text exactly as the tokens spell
    /// it, leading space included, so it can be joined to text before it.
    static func untrimmedSegments(tokens: [SonioxToken]) -> [CaptionSegment] {
        var segments: [CaptionSegment] = []
        var text = ""
        var currentSpeaker: String?

        for token in tokens {
            let speaker = normalizedSpeaker(token.speaker)
            if let speaker, speaker != currentSpeaker {
                if !text.isEmpty {
                    segments.append(CaptionSegment(text: text, speakerID: currentSpeaker))
                }
                text = ""
                currentSpeaker = speaker
            }
            text.append(token.text)
        }
        if !text.isEmpty {
            segments.append(CaptionSegment(text: text, speakerID: currentSpeaker))
        }
        return segments
    }

    static func normalizedSpeaker(_ speaker: String?) -> String? {
        guard let speaker else { return nil }
        let normalized = speaker.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return normalized.isEmpty ? nil : normalized
    }
}
