import Observation
import SwiftUI

/// "Speaker 2", or the name the user gave that speaker, in the speaker's palette color.
/// Shown at the start of each speaker turn and, once that turn's own label has scrolled
/// off, pinned at the top of the caption area.
///
/// Color tells speakers apart at a glance; the label replaces the old bars because a bar
/// says "someone else" but not who, and only while two colors are on screen together.
///
/// With a `SpeakerRenamer` in the environment, tapping the label asks for a name.
struct SpeakerLabel: View {
    let speakerID: String
    let name: String?
    let captionFontSize: Double
    let palette: [Color]?
    /// Lets the rest of the label's line take the tap too, since the label is small. Off
    /// for the pinned copy, which sits outside the scroll view: there, a wide tap target
    /// would swallow drags that should scroll the captions.
    var tapsAcrossLine = true

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.speakerRenamer) private var renamer

    /// Smaller than the caption so it doesn't compete with what was said, but never so
    /// small it stops being readable at the smallest caption setting.
    static func fontSize(forCaptionSize captionSize: Double) -> CGFloat {
        max(13, CGFloat(captionSize) * 0.6)
    }

    /// The user's name for the speaker, else "Speaker N", which matches the `[Speaker N]`
    /// markers in the copied transcript.
    static func title(for speakerID: String, name: String? = nil) -> String {
        name ?? "Speaker \(speakerID)"
    }

    var body: some View {
        if let renamer {
            Button {
                renamer.editingSpeakerID = speakerID
            } label: {
                text
                    .frame(maxWidth: tapsAcrossLine ? .infinity : nil, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Self.title(for: speakerID, name: name))
            .accessibilityHint("Renames this speaker")
            #if os(macOS)
            .help("Rename this speaker")
            #endif
        } else {
            text
        }
    }

    private var text: some View {
        Text(Self.title(for: speakerID, name: name))
            .font(.system(size: Self.fontSize(forCaptionSize: captionFontSize), weight: .semibold))
            .foregroundStyle(SpeakerColor.color(for: speakerID, scheme: colorScheme, customPalette: palette))
            .lineLimit(1)
    }
}

/// Which speaker the rename prompt is for. Labels only write to it, so a tap doesn't
/// make every row depend on it; the caption view reads it to present the prompt.
@MainActor
@Observable
final class SpeakerRenamer {
    var editingSpeakerID: String?
}

extension EnvironmentValues {
    @Entry var speakerRenamer: SpeakerRenamer?
}

enum SpeakerColor {
    static func color(
        for speakerID: String,
        scheme: ColorScheme,
        customPalette: [Color]? = nil
    ) -> Color {
        // Callers without a theme (previews, the convenience initializer) fall back to the
        // built-in theme for the current scheme, so every palette lives in `AppTheme`.
        let defaultPalette = (scheme == .dark ? AppTheme.dark : AppTheme.light)
            .palette.speakerAccents
        let palette = customPalette.flatMap { $0.isEmpty ? nil : $0 } ?? defaultPalette

        return palette[paletteIndex(for: speakerID, count: palette.count)]
    }

    private static func paletteIndex(
        for speakerID: String,
        count: Int
    ) -> Int {
        if let numericID = Int(speakerID), numericID > 0 {
            return (numericID - 1) % count
        }

        let stableHash = speakerID.unicodeScalars.reduce(0) {
            (($0 * 31) + Int($1.value)) % count
        }
        return stableHash
    }
}

// MARK: - Sticky header

/// Where one mounted caption row sits, in global coordinates.
struct StickySpeakerRow: Equatable {
    let minY: CGFloat
    let maxY: CGFloat
    let speakerID: String?
    let isBlockStart: Bool
}

/// What the pinned header shows: whose turn is at the top, and how far the next turn's
/// label has pushed it up (zero or negative).
struct StickySpeakerState: Equatable {
    let speakerID: String
    let offset: CGFloat
}

enum StickySpeakerResolver {
    /// - Parameters:
    ///   - rows: the rows currently mounted. A lazy stack keeps a few off-screen rows
    ///     alive, so anything wholly above the boundary is ignored.
    ///   - boundary: the top of the visible caption area.
    ///   - bandHeight: the pinned header's height, for the push-up as the next turn arrives.
    static func resolve<Rows: Sequence>(
        rows: Rows,
        boundary: CGFloat,
        bandHeight: CGFloat
    ) -> StickySpeakerState? where Rows.Element == StickySpeakerRow {
        let visible = rows.filter { $0.maxY > boundary }.sorted { $0.minY < $1.minY }
        guard let top = visible.first, let speakerID = top.speakerID else { return nil }
        // The turn's own label is still fully in view, so pinning a copy would show it twice.
        if top.isBlockStart && top.minY >= boundary { return nil }

        var offset: CGFloat = 0
        if let next = visible.dropFirst().first(where: \.isBlockStart) {
            offset = min(0, next.minY - (boundary + bandHeight))
        }
        return StickySpeakerState(speakerID: speakerID, offset: offset)
    }
}

/// Collects row positions and publishes only the header state, so the header redraws when
/// the speaker or push offset changes, not on every row's every move.
@MainActor
@Observable
final class StickySpeakerTracker {
    private(set) var state: StickySpeakerState?

    @ObservationIgnored private var rows: [String: StickySpeakerRow] = [:]
    @ObservationIgnored private var boundary: CGFloat?
    @ObservationIgnored private var bandHeight: CGFloat = 0

    func update(rowID: String, row: StickySpeakerRow) {
        guard rows[rowID] != row else { return }
        rows[rowID] = row
        recompute()
    }

    func remove(rowID: String) {
        guard rows.removeValue(forKey: rowID) != nil else { return }
        recompute()
    }

    func setBoundary(_ value: CGFloat) {
        guard boundary != value else { return }
        boundary = value
        recompute()
    }

    func setBandHeight(_ value: CGFloat) {
        guard bandHeight != value else { return }
        bandHeight = value
        recompute()
    }

    private func recompute() {
        let next = boundary.flatMap {
            StickySpeakerResolver.resolve(rows: rows.values, boundary: $0, bandHeight: bandHeight)
        }
        if next != state { state = next }
    }
}

extension EnvironmentValues {
    @Entry var stickySpeakerTracker: StickySpeakerTracker?
}

/// Reports a caption row's position to the sticky header's tracker.
struct StickySpeakerRowReporter: ViewModifier {
    let rowID: String
    let speakerID: String?
    let isBlockStart: Bool

    @Environment(\.stickySpeakerTracker) private var tracker

    func body(content: Content) -> some View {
        if let tracker {
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .global)
                } action: { frame in
                    report(to: tracker, frame: frame)
                }
                .onDisappear { tracker.remove(rowID: rowID) }
        } else {
            content
        }
    }

    private func report(to tracker: StickySpeakerTracker, frame: CGRect) {
        tracker.update(
            rowID: rowID,
            row: StickySpeakerRow(
                minY: frame.minY,
                maxY: frame.maxY,
                speakerID: speakerID,
                isBlockStart: isBlockStart
            )
        )
    }
}

/// The pinned copy of the current turn's label. It looks like the inline label, on a band
/// of the caption background so text scrolling beneath doesn't show through.
struct StickySpeakerHeader: View {
    let tracker: StickySpeakerTracker
    let style: CaptionRowStyle
    let background: Color?

    @Environment(\.captionRenderProbe) private var probe

    var body: some View {
        let _ = probe?.stickySpeakerID = tracker.state?.speakerID
        ZStack(alignment: .top) {
            // Always present, so the boundary is known before any header is shown.
            Color.clear
                .frame(height: 0)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .global).minY
                } action: {
                    tracker.setBoundary($0)
                }

            if let state = tracker.state {
                SpeakerLabel(
                    speakerID: state.speakerID,
                    name: style.speakerNames[state.speakerID],
                    captionFontSize: style.fontSize,
                    palette: style.speakerColors,
                    tapsAcrossLine: false
                )
                // Same leading edge as the inline label: list padding plus row padding.
                .padding(.horizontal, 24)
                .padding(.vertical, Self.verticalPadding(forCaptionSize: style.fontSize))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    // Only the label takes taps; a drag on the rest of the band still scrolls.
                    Rectangle()
                        .fill(background.map(AnyShapeStyle.init) ?? AnyShapeStyle(.background))
                        .allowsHitTesting(false)
                }
                .onGeometryChange(for: CGFloat.self) {
                    $0.size.height
                } action: {
                    tracker.setBandHeight($0)
                }
                .offset(y: state.offset)
            }
        }
        // The push-up moves the band toward the toolbar; cut it off at the boundary instead.
        .clipped()
        // The inline label at the turn's start is the one VoiceOver reads.
        .accessibilityHidden(true)
    }

    static func verticalPadding(forCaptionSize captionSize: Double) -> CGFloat {
        SpeakerLabel.fontSize(forCaptionSize: captionSize) * 0.3
    }
}
