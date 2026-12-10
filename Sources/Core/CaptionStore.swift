import Foundation
import Observation

@MainActor
@Observable
public final class CaptionStore {
    public private(set) var finalizedChunks: [TranscriptChunk]
    public private(set) var volatileCaptions: [VolatileCaption]
    /// Names the user gave speakers. Keyed by stream as well as speaker number, so a name
    /// stays on the lines it was given for when a new stream numbers its speakers afresh,
    /// and the new stream's "Speaker 1" starts unnamed. Clear forgets them.
    public private(set) var speakerNames: [SpeakerKey: String] = [:]
    /// The stream new lines' speaker numbers belong to. See `beginSpeakerScope()`.
    public private(set) var speakerScope = 0
    public var isRunning: Bool

    public init(
        finalizedChunks: [TranscriptChunk] = [],
        volatileTail: VolatileCaption? = nil,
        isRunning: Bool = false
    ) {
        self.finalizedChunks = finalizedChunks
        self.volatileCaptions = volatileTail.map { [$0] } ?? []
        self.isRunning = isRunning
    }

    public var volatileTail: VolatileCaption? {
        volatileCaptions.last
    }

    /// True when there is nothing to copy or export. Cheaper than testing
    /// `fullTranscript.isEmpty`, which renders the whole transcript to find out.
    public var isEmpty: Bool {
        finalizedChunks.isEmpty && volatileCaptions.isEmpty
    }

    public func clear() {
        finalizedChunks.removeAll()
        volatileCaptions.removeAll()
        speakerNames.removeAll()
    }

    /// Call when the provider starts a stream whose speaker numbers start over: each Start,
    /// and a reconnect that couldn't rejoin the old stream. Lines from then on are a new
    /// set of speakers, even where the numbers repeat.
    public func beginSpeakerScope() {
        speakerScope += 1
    }

    /// Names a speaker, or with an empty name goes back to "Speaker N".
    public func renameSpeaker(_ speaker: SpeakerKey, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: String? = trimmed.isEmpty ? nil : trimmed
        guard speakerNames[speaker] != next else { return }
        speakerNames[speaker] = next
    }

    /// Puts back names removed by `clear()`. A speaker named again since keeps the newer name.
    public func restoreClearedSpeakerNames(_ names: [SpeakerKey: String]) {
        guard !names.isEmpty else { return }
        speakerNames.merge(names) { current, _ in current }
    }

    /// Puts chunks removed by `clear()` back at the start of the transcript, ahead of
    /// anything finalized since. Chunks keep their ids, so a view diffing by id sees the
    /// same rows return rather than new ones.
    public func restoreCleared(_ chunks: [TranscriptChunk]) {
        guard !chunks.isEmpty else { return }
        finalizedChunks.insert(contentsOf: chunks, at: 0)
    }

    public func replaceVolatile(_ text: String) {
        replaceVolatile([CaptionSegment(text: text)])
    }

    public func replaceVolatile(_ segments: [CaptionSegment]) {
        volatileCaptions = cleanedSegments(segments).enumerated().map {
            index,
            segment in
            VolatileCaption(
                id: "volatile-\(index)",
                text: segment.text,
                speakerID: segment.speakerID,
                speakerScope: speakerScope
            )
        }
    }

    public func appendFinalized(_ text: String) {
        appendFinalized([CaptionSegment(text: text)])
    }

    public func appendFinalized(_ segments: [CaptionSegment]) {
        let cleaned = cleanedSegments(segments)
        guard !cleaned.isEmpty else {
            volatileCaptions.removeAll()
            return
        }

        finalizedChunks.append(
            contentsOf: cleaned.map {
                TranscriptChunk(text: $0.text, speakerID: $0.speakerID, speakerScope: speakerScope)
            }
        )
        volatileCaptions.removeAll()
    }

    public var fullFinalizedTranscript: String {
        Self.transcript(for: finalizedChunks.map(CaptionLine.finalized), speakerNames: speakerNames)
    }

    public var fullTranscript: String {
        Self.transcript(for: visibleCaptionLines(), speakerNames: speakerNames)
    }

    /// Renders lines as plain text for copying into an editor, marking each run of
    /// consecutive lines from one speaker with a `[Speaker N]` prefix and separating runs
    /// with a blank line. The marker is searchable, which is the point: the transcript gets
    /// pasted somewhere with better search than this app has. A speaker the user named is
    /// marked with that name instead, `[Alice]`.
    ///
    /// Where a new stream numbered its speakers afresh, a divider says so, since its
    /// `[Speaker 1]` need not be the earlier one.
    ///
    /// On-device transcription reports no speaker at all, so every line falls into a single
    /// unlabelled run and the output stays a plain newline-joined transcript.
    ///
    /// Nonisolated so an export can render off the main actor from a snapshot of the lines.
    public nonisolated static func transcript(
        for lines: [CaptionLine],
        speakerNames: [SpeakerKey: String] = [:]
    ) -> String {
        var blocks: [String] = []
        var blockLines: [String] = []
        var blockSpeaker: SpeakerKey?
        var previous: CaptionLine?

        func closeBlock() {
            guard !blockLines.isEmpty else { return }
            let body = blockLines.joined(separator: "\n")
            if let blockSpeaker {
                let title = speakerNames[blockSpeaker] ?? "Speaker \(blockSpeaker.id)"
                blocks.append("[\(title)] \(body)")
            } else {
                blocks.append(body)
            }
            blockLines.removeAll()
        }

        for line in lines {
            if let previous, line.speaker != blockSpeaker {
                closeBlock()
                if line.speakerScope != previous.speakerScope,
                    line.speakerID != nil || previous.speakerID != nil
                {
                    blocks.append(speakerNumberingDivider(at: line.timestamp))
                }
            }
            blockSpeaker = line.speaker
            previous = line
            blockLines.append(line.text)
        }
        closeBlock()

        return blocks.joined(separator: "\n\n")
    }

    nonisolated static func speakerNumberingDivider(at date: Date) -> String {
        "— \(date.formatted(date: .omitted, time: .shortened)): speaker numbers start over —"
    }

    public func visibleCaptionLines(recentLimit: Int? = nil) -> [CaptionLine] {
        let visibleFinalizedChunks: ArraySlice<TranscriptChunk>
        if let recentLimit {
            visibleFinalizedChunks = finalizedChunks.suffix(max(0, recentLimit))
        } else {
            visibleFinalizedChunks = finalizedChunks[...]
        }

        let finalized = visibleFinalizedChunks.map(CaptionLine.finalized)
        return finalized + volatileCaptions.map(CaptionLine.volatile)
    }

    private func cleanedSegments(
        _ segments: [CaptionSegment]
    ) -> [CaptionSegment] {
        segments.compactMap { segment in
            let cleaned = segment.text.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard !cleaned.isEmpty else { return nil }
            return CaptionSegment(
                text: cleaned,
                speakerID: segment.speakerID
            )
        }
    }
}
