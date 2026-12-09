import AVFAudio
import Foundation

struct SonioxSentenceAccumulator {
    private var pendingText = ""
    private var pendingSpeakerID: String?

    mutating func consume(
        finalizedTokens: [SonioxToken]
    ) -> [CaptionSegment] {
        var completed: [CaptionSegment] = []

        for token in finalizedTokens {
            let speakerID =
                SonioxSpeakerSegmentFormatter.normalizedSpeaker(
                    token.speaker
                )
            if let speakerID, speakerID != pendingSpeakerID {
                appendPending(to: &completed)
                pendingSpeakerID = speakerID
            }

            for piece in Self.sentencePieces(in: token.text) {
                pendingText.append(piece.text)
                if piece.completesSentence {
                    appendPending(to: &completed)
                }
            }
        }

        return completed
    }

    /// Joins the pending final text and the non-final tail as Soniox spelled them. Tokens
    /// carry their own spacing, and a word can straddle the two (`" gre"` final, `"at"` not),
    /// so the parts are concatenated untrimmed and each segment is trimmed only at the end.
    func preview(
        nonFinalTokens: [SonioxToken]
    ) -> [CaptionSegment] {
        var segments: [CaptionSegment] = []
        if !pendingText.isEmpty {
            segments.append(
                CaptionSegment(
                    text: pendingText,
                    speakerID: pendingSpeakerID
                )
            )
        }

        for segment in SonioxSpeakerSegmentFormatter.untrimmedSegments(
            tokens: nonFinalTokens
        ) {
            if let previous = segments.last, previous.speakerID == segment.speakerID {
                segments[segments.count - 1] = CaptionSegment(
                    text: previous.text + segment.text,
                    speakerID: segment.speakerID
                )
            } else {
                segments.append(segment)
            }
        }
        return segments.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : CaptionSegment(text: text, speakerID: segment.speakerID)
        }
    }

    mutating func finish() -> [CaptionSegment] {
        var completed: [CaptionSegment] = []
        appendPending(to: &completed)
        return completed
    }

    private mutating func appendPending(
        to segments: inout [CaptionSegment]
    ) {
        let cleaned = pendingText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if !cleaned.isEmpty {
            segments.append(
                CaptionSegment(
                    text: cleaned,
                    speakerID: pendingSpeakerID
                )
            )
        }
        pendingText = ""
        pendingSpeakerID = nil
    }

    private static func sentencePieces(
        in text: String
    ) -> [(text: String, completesSentence: Bool)] {
        let characters = Array(text)
        guard !characters.isEmpty else { return [] }

        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？"]
        let closingCharacters: Set<Character> = [
            "\"", "'", "”", "’", ")", "]", "}",
        ]
        var pieces: [(text: String, completesSentence: Bool)] = []
        var pieceStart = 0
        var index = 0

        while index < characters.count {
            guard terminators.contains(characters[index]) else {
                index += 1
                continue
            }

            var boundaryEnd = index + 1
            while boundaryEnd < characters.count,
                closingCharacters.contains(characters[boundaryEnd])
            {
                boundaryEnd += 1
            }

            let hasSentenceBoundary =
                boundaryEnd == characters.count
                || characters[boundaryEnd].isWhitespace
            if hasSentenceBoundary {
                pieces.append(
                    (
                        text: String(characters[pieceStart..<boundaryEnd]),
                        completesSentence: true
                    )
                )
                pieceStart = boundaryEnd
                index = boundaryEnd
            } else {
                index += 1
            }
        }

        if pieceStart < characters.count {
            pieces.append(
                (
                    text: String(characters[pieceStart...]),
                    completesSentence: false
                )
            )
        }
        return pieces
    }
}
