import SwiftUI

public struct CaptionDisplayView: View {
    /// Finalized lines and the volatile tail are kept apart so a volatile update, which
    /// arrives several times a second while someone is speaking, costs the same at hour
    /// three as at minute one: the finalized rows live in an `Equatable` child that SwiftUI
    /// skips unless the finalized list itself changed. Full scrollback is a feature —
    /// sessions run for hours and the transcript is copied out afterward — so the finalized
    /// list is never trimmed, only left undisturbed.
    public let finalizedChunks: [TranscriptChunk]
    public let volatileCaptions: [VolatileCaption]
    public let fontSize: Double
    public let textColor: Color?
    public let speakerColors: [Color]?
    /// Backs the pinned speaker header so text scrolling beneath it doesn't show through.
    /// Nil uses the system background.
    public let backgroundColor: Color?
    /// Names the user gave speakers, by speaker ID, shown in place of "Speaker N".
    public let speakerNames: [SpeakerKey: String]
    /// Saves a speaker's name; an empty name means "Speaker N" again. Nil leaves the
    /// labels untappable.
    public let onRenameSpeaker: ((_ speaker: SpeakerKey, _ name: String) -> Void)?

    @State private var scrollState: CaptionScrollState
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var stickySpeaker = StickySpeakerTracker()
    @State private var speakerRenamer = SpeakerRenamer()
    @State private var speakerNameDraft = ""

    // Volatile text stays nearly as bright as finalized text. It is the newest and most
    // urgent content on screen, so dimming it the way `.secondary` does made it the least
    // legible thing in the view — worst in bright sunlight, where reflections wash the dark
    // background toward gray and crush contrast further.
    static let volatileTextOpacity: Double = 0.9

    private var layoutMetrics: CaptionLayoutMetrics { CaptionLayoutMetrics(fontSize: CGFloat(fontSize)) }

    private var rowStyle: CaptionRowStyle {
        CaptionRowStyle(
            fontSize: fontSize,
            textColor: textColor,
            speakerColors: speakerColors,
            speakerNames: speakerNames
        )
    }

    public init(
        finalizedChunks: [TranscriptChunk],
        volatileCaptions: [VolatileCaption],
        fontSize: Double,
        textColor: Color? = nil,
        speakerColors: [Color]? = nil,
        backgroundColor: Color? = nil,
        speakerNames: [SpeakerKey: String] = [:],
        onRenameSpeaker: ((_ speaker: SpeakerKey, _ name: String) -> Void)? = nil
    ) {
        self.finalizedChunks = finalizedChunks
        self.volatileCaptions = volatileCaptions
        self.fontSize = fontSize
        self._scrollState = State(initialValue: CaptionScrollState(fontSize: fontSize))
        self.textColor = textColor
        self.speakerColors = speakerColors
        self.backgroundColor = backgroundColor
        self.speakerNames = speakerNames
        self.onRenameSpeaker = onRenameSpeaker
    }

    /// Convenience for previews and callers that already hold combined lines.
    public init(lines: [CaptionLine], fontSize: Double) {
        var finalized: [TranscriptChunk] = []
        var volatile: [VolatileCaption] = []
        for line in lines {
            switch line {
            case .finalized(let chunk): finalized.append(chunk)
            case .volatile(let caption): volatile.append(caption)
            }
        }
        self.init(
            finalizedChunks: finalized,
            volatileCaptions: volatile,
            fontSize: fontSize
        )
    }

    #if os(macOS)
    static let macOSMaximumTextWidth: CGFloat = 880
    #endif

    private var isEmpty: Bool {
        finalizedChunks.isEmpty && volatileCaptions.isEmpty
    }

    public var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                FinalizedCaptionRows(
                    chunks: finalizedChunks,
                    lastChunkContinuesIntoTail: lastChunkContinuesIntoTail,
                    style: rowStyle
                )
                // No `.equatable()` here: that wrapper turns the rows into one item, which
                // makes the LazyVStack lay out every line of the transcript at once and
                // breaks scroll sizing. SwiftUI uses the `Equatable` conformance without it.

                ForEach(Array(volatileCaptions.enumerated()), id: \.element.id) { index, caption in
                    CaptionRow(
                        rowID: caption.id,
                        text: caption.text,
                        speaker: caption.speaker,
                        isVolatile: true,
                        position: volatileBlockPosition(at: index),
                        style: rowStyle
                    )
                    .id(caption.id)
                }
            }
            .padding(.vertical, layoutMetrics.verticalPadding)
            .padding(.horizontal, 8)
            #if os(macOS)
            // A wide window would otherwise run lines far past a comfortable reading
            // length. Left-aligned, so text starts where it always has.
            .frame(maxWidth: Self.macOSMaximumTextWidth, alignment: .topLeading)
            #endif
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .environment(\.stickySpeakerTracker, stickySpeaker)
        }
        // Let the transcript keep its natural height. A viewport-sized wrapper around
        // short content gives a bottom-aligned sentinel room to pull that content down.
        .defaultScrollAnchor(.top, for: .alignment)
        .scrollPosition($scrollPosition)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .overlay(alignment: .top) {
            StickySpeakerHeader(tracker: stickySpeaker, style: rowStyle, background: backgroundColor)
        }
        .overlay {
            if isEmpty {
                Text("Ready for captions")
                    .foregroundStyle(secondaryTextColor)
                    .font(.system(size: fontSize, weight: .regular, design: .default))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .allowsHitTesting(false)
            }
        }
        .onScrollGeometryChange(for: CaptionScrollGeometry.self) { geometry in
            CaptionScrollGeometry(geometry)
        } action: { _, geometry in
            scrollState.updateGeometry(geometry, fontSize: fontSize)
        }
        .onScrollPhaseChange { _, phase, context in
            scrollState.updatePhase(
                phase,
                geometry: CaptionScrollGeometry(context.geometry),
                fontSize: fontSize
            )
        }
        .onChange(of: isEmpty) { _, empty in
            if empty { scrollState.reset() }
        }
        // SwiftUI cancels the previous task when geometry/intent changes or this view
        // disappears. Re-check after yielding so a pending follow cannot win over a
        // gesture, a clear, or a newer layout. Text edits with unchanged height do no work.
        .task(id: scrollRequest) {
            guard let request = scrollRequest else { return }
            await Task.yield()
            guard !Task.isCancelled, scrollRequest == request else { return }

            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scrollPosition.scrollTo(edge: request.target == .top ? .top : .bottom)
            }
        }
        .background {
            // Hosted on its own view so it can drop the theme tint: iOS draws the default
            // button on its own blue fill but colors the label with the tint, and a dark
            // theme tint like Rosé Pine's left "Save" nearly invisible.
            Color.clear
                .alert(
                    renamePromptTitle,
                    isPresented: isRenamingSpeaker,
                    presenting: speakerRenamer.editingSpeaker
                ) { speaker in
                    TextField("Name", text: $speakerNameDraft)
                    Button("Save") {
                        onRenameSpeaker?(speaker, speakerNameDraft)
                    }
                    .keyboardShortcut(.defaultAction)
                    if speakerNames[speaker] != nil {
                        Button("Reset to \"\(SpeakerLabel.title(for: speaker.id))\"") {
                            onRenameSpeaker?(speaker, "")
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Shown in the captions and the copied transcript until you clear them.")
                }
                .tint(Color.accentColor)
        }
        .onChange(of: speakerRenamer.editingSpeaker) { _, speaker in
            guard let speaker else { return }
            speakerNameDraft = speakerNames[speaker] ?? ""
        }
        // Here rather than on the scroll view, so the pinned header's label gets it too.
        .environment(\.speakerRenamer, onRenameSpeaker == nil ? nil : speakerRenamer)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var isRenamingSpeaker: Binding<Bool> {
        Binding(
            get: { speakerRenamer.editingSpeaker != nil },
            set: { if !$0 { speakerRenamer.editingSpeaker = nil } }
        )
    }

    private var renamePromptTitle: String {
        guard let speaker = speakerRenamer.editingSpeaker else { return "" }
        return "Name \(SpeakerLabel.title(for: speaker.id, name: speakerNames[speaker]))"
    }

    private var scrollRequest: CaptionScrollRequest? {
        scrollState.request(isEmpty: isEmpty)
    }

    private var secondaryTextColor: Color {
        textColor?.opacity(0.65) ?? Color.secondary
    }

    /// Whether the last finalized line's speaker block runs on into the volatile tail. The
    /// tail continues the last finalized speaker's block when the speaker matches, exactly
    /// as it did when the two were one list.
    private var lastChunkContinuesIntoTail: Bool {
        guard let last = finalizedChunks.last, let firstVolatile = volatileCaptions.first else {
            return false
        }
        return firstVolatile.speaker == last.speaker
    }

    private func volatileBlockPosition(at index: Int) -> CaptionBlockPosition {
        let speaker = volatileCaptions[index].speaker

        let isBlockStart: Bool
        if index > 0 {
            isBlockStart = volatileCaptions[index - 1].speaker != speaker
        } else if let lastFinalized = finalizedChunks.last {
            isBlockStart = lastFinalized.speaker != speaker
        } else {
            isBlockStart = true
        }

        let isBlockEnd =
            index == volatileCaptions.count - 1
            || volatileCaptions[index + 1].speaker != speaker

        return CaptionBlockPosition(isBlockStart: isBlockStart, isBlockEnd: isBlockEnd)
    }
}

/// Where a line sits within a run of consecutive lines from the same speaker.
struct CaptionBlockPosition: Equatable {
    let isBlockStart: Bool
    let isBlockEnd: Bool
}

/// What every caption row needs from the caption view's configuration.
struct CaptionRowStyle: Equatable {
    let fontSize: Double
    let textColor: Color?
    let speakerColors: [Color]?
    let speakerNames: [SpeakerKey: String]
}

/// The finalized lines, as a view SwiftUI can skip.
///
/// A volatile update re-runs `CaptionDisplayView.body` several times a second. Without
/// this wrapper each pass rebuilt an array of every finalized line and re-diffed the whole
/// `ForEach`, so the cost of a partial caption grew with the length of the meeting. SwiftUI
/// compares this view with `==` before re-running its body, so the body runs only when the
/// finalized list or its seam with the tail actually changes: about once per finalized
/// utterance. The layout tests check both that and that the rows stay lazy.
///
/// Equality compares count and the first and last ids rather than every element. That is
/// exact for how `CaptionStore` mutates the list: it only appends, prepends cleared chunks
/// on undo, or removes everything, and chunks are immutable with unique ids.
struct FinalizedCaptionRows: View, Equatable {
    let chunks: [TranscriptChunk]
    let lastChunkContinuesIntoTail: Bool
    let style: CaptionRowStyle

    @Environment(\.captionRenderProbe) private var probe

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chunks.count == rhs.chunks.count
            && lhs.chunks.first?.id == rhs.chunks.first?.id
            && lhs.chunks.last?.id == rhs.chunks.last?.id
            && lhs.lastChunkContinuesIntoTail == rhs.lastChunkContinuesIntoTail
            && lhs.style == rhs.style
    }

    var body: some View {
        let _ = probe?.finalizedListBodies += 1
        ForEach(Array(chunks.enumerated()), id: \.element.id) { index, chunk in
            CaptionRow(
                rowID: CaptionLine.finalized(chunk).id,
                text: chunk.text,
                speaker: chunk.speaker,
                isVolatile: false,
                position: blockPosition(at: index),
                style: style
            )
            .id(CaptionLine.finalized(chunk).id)
        }
    }

    private func blockPosition(at index: Int) -> CaptionBlockPosition {
        let speaker = chunks[index].speaker
        let isBlockStart = index == 0 || chunks[index - 1].speaker != speaker
        let isBlockEnd: Bool
        if index + 1 < chunks.count {
            isBlockEnd = chunks[index + 1].speaker != speaker
        } else {
            isBlockEnd = !lastChunkContinuesIntoTail
        }
        return CaptionBlockPosition(isBlockStart: isBlockStart, isBlockEnd: isBlockEnd)
    }
}

/// One caption line, finalized or volatile. The first line of a speaker's turn carries
/// that speaker's label.
struct CaptionRow: View {
    let rowID: String
    let text: String
    let speaker: SpeakerKey?
    let isVolatile: Bool
    let position: CaptionBlockPosition
    let style: CaptionRowStyle

    @Environment(\.captionRenderProbe) private var probe

    // Spacing is expressed as a multiple of the caption font size, which the user can set
    // anywhere from 20 to 72. Three tiers: tightest inside a wrapped utterance, wider
    // between utterances, widest at a speaker change — so turn-taking is visible as shape
    // before any text is read. On-device transcription reports no speaker, which collapses
    // every line into one block and leaves the first two tiers doing the work.
    private var layoutMetrics: CaptionLayoutMetrics { CaptionLayoutMetrics(fontSize: CGFloat(style.fontSize)) }

    var body: some View {
        let _ = probe?.rowBodies += 1
        VStack(alignment: .leading, spacing: labelSpacing) {
            if position.isBlockStart, let speaker {
                SpeakerLabel(
                    speaker: speaker,
                    name: style.speakerNames[speaker],
                    captionFontSize: style.fontSize,
                    palette: style.speakerColors
                )
            }
            Text(AttributedString(text))
                .foregroundStyle(
                    (style.textColor ?? Color.primary)
                        .opacity(isVolatile ? CaptionDisplayView.volatileTextOpacity : 1)
                )
                .font(.system(size: style.fontSize, weight: .regular, design: .default))
                .lineSpacing(layoutMetrics.lineSpacing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, position.isBlockEnd ? layoutMetrics.speakerBlockSpacing : layoutMetrics.utteranceSpacing)
        .modifier(StickySpeakerRowReporter(rowID: rowID, speaker: speaker, isBlockStart: position.isBlockStart))
    }

    private var labelSpacing: CGFloat {
        SpeakerLabel.fontSize(forCaptionSize: style.fontSize) * 0.25
    }
}

/// Counts body evaluations so layout tests can prove which parts of the caption view a
/// given update re-runs. Nil outside tests; the cost then is one environment read.
@MainActor
final class CaptionRenderProbe {
    var finalizedListBodies = 0
    var rowBodies = 0
    /// The speaker the pinned header last showed, nil when hidden.
    var stickySpeakerID: String?
}

extension EnvironmentValues {
    @Entry var captionRenderProbe: CaptionRenderProbe?
}

#Preview("Captions") {
    CaptionDisplayView(
        lines: [
            .finalized(
                TranscriptChunk(
                    text: "Welcome to the meeting, everyone.",
                    speakerID: "1"
                )
            ),
            // Same speaker as the line above: one label covers both.
            .finalized(
                TranscriptChunk(
                    text: "Today we're covering the quarterly results and the roadmap.",
                    speakerID: "1"
                )
            ),
            .finalized(
                TranscriptChunk(
                    text: "Before that, can we revisit last quarter's numbers?",
                    speakerID: "2"
                )
            ),
            .volatile(
                VolatileCaption(
                    text: "Sure — and then we'll move on to the open questions…",
                    speakerID: "1"
                )
            ),
        ],
        fontSize: 30
    )
    .frame(width: 520, height: 420)
}

#Preview("No speaker information") {
    CaptionDisplayView(
        lines: [
            .finalized(TranscriptChunk(text: "On-device transcription reports no speaker.")),
            .finalized(TranscriptChunk(text: "Every line collapses into a single block.")),
            .volatile(VolatileCaption(text: "So the utterance gap carries the rhythm…")),
        ],
        fontSize: 30
    )
    .frame(width: 520, height: 360)
}

#Preview("Empty") {
    CaptionDisplayView(lines: [], fontSize: 30)
        .frame(width: 520, height: 360)
}
