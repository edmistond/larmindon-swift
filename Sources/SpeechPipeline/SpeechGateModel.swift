import Foundation

/// A stretch of captured audio, in the capture clock every provider already measures ages
/// against (`CapturedAudioFrame.capturedAt`). It's the common ground between the speech
/// detector's stream and a provider's: each maps its own stream positions onto it.
struct CapturedTimeSpan: Equatable, Sendable {
    let start: ContinuousClock.Instant
    let end: ContinuousClock.Instant

    var duration: Duration { start.duration(to: end) }

    func overlap(with other: CapturedTimeSpan) -> Duration {
        let start = max(self.start, other.start)
        let end = min(self.end, other.end)
        return start < end ? start.duration(to: end) : .zero
    }
}

/// The gate phase 2 would run, simulated from speech-detector results so phase 0 can measure
/// what it would have cut without cutting anything. See `vad-gating-plan.md`.
///
/// Positions are stream time: how far into the audio fed to the detector, which is how the
/// detector reports its ranges. A detection opens the gate `onsetPadding` before the speech
/// it found, standing in for the pre-roll buffer; the gate closes `hangover` after the last
/// speech. The simulation is lag-free — a real gate decides late — so detection lag is
/// measured separately to size the pre-roll that would make this achievable.
struct SimulatedSpeechGate {
    struct Interval: Equatable {
        var start: Duration
        var end: Duration

        var duration: Duration { end - start }
    }

    enum Event: Equatable {
        /// A finished stretch the gate would have sent.
        case opened(Interval)
        /// A finished stretch the gate would have withheld.
        case closed(Interval)
    }

    let onsetPadding: Duration
    let hangover: Duration
    /// The furthest stream position any detector result has covered.
    private(set) var coveredThrough: Duration = .zero
    private var openInterval: Interval?
    private var closedSince: Duration = .zero

    init(onsetPadding: Duration, hangover: Duration) {
        self.onsetPadding = onsetPadding
        self.hangover = hangover
    }

    var isOpen: Bool { openInterval != nil }

    /// Where the closed stretch in progress began, or nil while the gate is open.
    var closedStretchStart: Duration? { isOpen ? nil : closedSince }

    /// Positions up to here can no longer change state. While closed, a later detection still
    /// reaches back `onsetPadding` and could reopen the most recent audio.
    var settledThrough: Duration {
        isOpen ? coveredThrough : max(closedSince, coveredThrough - onsetPadding)
    }

    /// Results are expected in stream order, as the analyzer reports them.
    mutating func observe(start: Duration, end: Duration, speechDetected: Bool) -> [Event] {
        coveredThrough = max(coveredThrough, end)
        var events: [Event] = []
        if var current = openInterval {
            if speechDetected, start - onsetPadding <= current.end {
                current.end = max(current.end, end + hangover)
                openInterval = current
                return events
            }
            guard speechDetected || end >= current.end else { return events }
            events.append(.opened(current))
            closedSince = current.end
            openInterval = nil
        }
        guard speechDetected else { return events }
        let openStart = max(closedSince, start - onsetPadding)
        if openStart > closedSince {
            events.append(.closed(Interval(start: closedSince, end: openStart)))
        }
        openInterval = Interval(start: openStart, end: end + hangover)
        return events
    }

    /// Settles everything through `end`, normally the furthest position the detector covered.
    /// Audio past its last result stays unjudged rather than being counted as withheld.
    mutating func finish(through end: Duration) -> [Event] {
        coveredThrough = max(coveredThrough, end)
        var events: [Event] = []
        if let current = openInterval {
            openInterval = nil
            let finished = Interval(start: current.start, end: max(current.start, min(current.end, end)))
            events.append(.opened(finished))
            closedSince = finished.end
        }
        if end > closedSince {
            events.append(.closed(Interval(start: closedSince, end: end)))
            closedSince = end
        }
        return events
    }
}

/// Checks a provider's finalized tokens against the stretches a simulated gate would have
/// withheld. A token mostly inside one is a word the gate would have clipped.
///
/// Tokens usually finalize after the detector has judged their audio, but not always, so
/// they wait in `pending` until the gate's state over them is settled.
struct ShadowTokenAudit {
    struct ClosedStretch: Equatable {
        let span: CapturedTimeSpan
        /// False for a stretch that ran to the end of the run.
        let reopened: Bool
    }

    struct Finding: Equatable {
        let token: CapturedTimeSpan
        let withheld: Duration
        /// Mostly withheld, rather than clipped at an edge.
        let isClipped: Bool
        /// How long the gate had been closed when the token began. Short means a longer
        /// hangover would have saved it.
        let sinceClose: Duration
        /// How soon after the token the gate reopened, nil if it hadn't. Short means more
        /// onset padding would have saved it.
        let untilOpen: Duration?
    }

    static let clippedFraction = 0.5

    private(set) var pending: [CapturedTimeSpan] = []
    private(set) var evaluated = 0
    private(set) var clipped = 0
    private(set) var partial = 0
    private(set) var undetermined = 0
    private(set) var withheldAudio: Duration = .zero

    mutating func add(_ tokens: [CapturedTimeSpan]) {
        pending.append(contentsOf: tokens)
    }

    /// Judges every pending token that ends by `settledThrough`, returning the ones the gate
    /// would have withheld any of. `closed` must hold every finished stretch before that point.
    mutating func evaluate(
        settledThrough: ContinuousClock.Instant,
        closed: [ClosedStretch]
    ) -> [Finding] {
        var findings: [Finding] = []
        var stillPending: [CapturedTimeSpan] = []
        for token in pending {
            guard token.end <= settledThrough else {
                stillPending.append(token)
                continue
            }
            evaluated += 1
            if let finding = judge(token, against: closed) {
                findings.append(finding)
            }
        }
        pending = stillPending
        return findings
    }

    /// Tokens the detector never covered, such as the tail of a run whose detector stopped
    /// reporting early.
    mutating func abandonPending() {
        undetermined += pending.count
        pending.removeAll()
    }

    private mutating func judge(_ token: CapturedTimeSpan, against closed: [ClosedStretch]) -> Finding? {
        var withheld: Duration = .zero
        var deepest: (stretch: ClosedStretch, overlap: Duration)?
        for stretch in closed {
            let overlap: Duration
            if token.duration > .zero {
                overlap = token.overlap(with: stretch.span)
            } else {
                // A zero-length token counts as wholly inside or outside.
                let inside = stretch.span.start <= token.start && token.start < stretch.span.end
                overlap = inside ? .milliseconds(1) : .zero
            }
            guard overlap > .zero else { continue }
            withheld += overlap
            if deepest.map({ overlap > $0.overlap }) ?? true {
                deepest = (stretch, overlap)
            }
        }
        guard let deepest else { return nil }
        let length = token.duration > .zero ? token.duration : .milliseconds(1)
        let isClipped = withheld / length >= Self.clippedFraction
        if isClipped {
            clipped += 1
        } else {
            partial += 1
        }
        withheldAudio += token.duration > .zero ? withheld : .zero
        return Finding(
            token: token,
            withheld: withheld,
            isClipped: isClipped,
            sinceClose: max(.zero, deepest.stretch.span.start.duration(to: token.start)),
            untilOpen: deepest.stretch.reopened
                ? max(.zero, token.end.duration(to: deepest.stretch.span.end)) : nil
        )
    }
}
