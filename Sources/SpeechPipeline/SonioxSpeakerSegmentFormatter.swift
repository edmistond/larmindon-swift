import AVFAudio
import Foundation

struct SonioxSpeakerSegmentFormatter {
    static func segments(tokens: [SonioxToken]) -> [CaptionSegment] {
        var segments: [CaptionSegment] = []
        var text = ""
        var currentSpeaker: String?

        for token in tokens {
            let speaker = normalizedSpeaker(token.speaker)
            if let speaker, speaker != currentSpeaker {
                appendSegment(
                    text: &text,
                    speakerID: currentSpeaker,
                    to: &segments
                )
                currentSpeaker = speaker
            }
            text.append(token.text)
        }

        appendSegment(
            text: &text,
            speakerID: currentSpeaker,
            to: &segments
        )
        return segments
    }

    private static func appendSegment(
        text: inout String,
        speakerID: String?,
        to segments: inout [CaptionSegment]
    ) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            segments.append(
                CaptionSegment(text: cleaned, speakerID: speakerID)
            )
        }
        text = ""
    }

    static func normalizedSpeaker(_ speaker: String?) -> String? {
        guard let speaker else { return nil }
        let normalized = speaker.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return normalized.isEmpty ? nil : normalized
    }
}
