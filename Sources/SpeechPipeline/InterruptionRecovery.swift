import Foundation

#if os(iOS)
/// Runs the restart attempts after an audio interruption: the latch saying whether
/// captions were running, the attempt count, and the scheduled retries.
///
/// `AudioInterruptionPolicy` decides; this carries the decision out over time; the owner
/// (`CaptionSession`) supplies the restart and shows the result. Nothing here touches the
/// session's published state, which keeps the scheduling testable apart from it.
@MainActor
final class InterruptionRecovery {
    struct Actions {
        /// Restarts captions; true when they are running again.
        var restart: @MainActor () async -> Bool
        /// Captions came back on this attempt.
        var recovered: @MainActor (_ attempt: Int) async -> Void
        /// Recovery is over without captions; the owner stops and explains.
        var gaveUp: @MainActor (AudioInterruptionFailureReason) -> Void
    }

    /// Captured when an interruption begins, because by the time it ends the session has
    /// already been torn down and can no longer answer "were we supposed to be
    /// captioning?". Without it, a call ending after the user had stopped captions would
    /// start recording on its own.
    private(set) var wasRunning = false
    private(set) var attempt = 0
    private(set) var task: Task<Void, Never>?
    var actions: Actions?

    /// Latches whether captions were running and returns the policy's decision for
    /// `event`. Call `apply` with the result.
    func receive(
        _ event: AudioInterruptionEvent,
        sessionIsRunning: Bool
    ) -> AudioInterruptionPolicy.Decision {
        switch event {
        case .began:
            // `sessionIsRunning` is still true at this instant; after the teardown it
            // isn't, and the resume decision would read the wrong answer.
            wasRunning = sessionIsRunning
        case .mediaServicesReset:
            // A reset arrives on its own, with no `.began` to pair with it, and it can also
            // land during an existing interruption, so neither source alone is enough.
            wasRunning = sessionIsRunning || wasRunning
        case .ended:
            break
        }
        return AudioInterruptionPolicy.decision(for: event, wasRunning: wasRunning, attempt: attempt)
    }

    func apply(_ decision: AudioInterruptionPolicy.Decision, delay: AsyncDelay) {
        switch decision {
        case .hold:
            return
        case .restart:
            schedule(after: nil, delay: delay)
        case .retry(let interval):
            schedule(after: interval, delay: delay)
        case .giveUp(let reason):
            cancel()
            actions?.gaveUp(reason)
        }
    }

    /// Disarms any pending attempt and forgets the interruption.
    func cancel() {
        task?.cancel()
        task = nil
        wasRunning = false
        attempt = 0
    }

    private func schedule(after interval: Duration?, delay: AsyncDelay) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            if let interval {
                try? await delay.sleep(interval)
            }
            guard let self, !Task.isCancelled, let actions else { return }

            attempt += 1
            let succeeded = await actions.restart()
            guard !Task.isCancelled else { return }

            if succeeded {
                let recoveredOnAttempt = attempt
                wasRunning = false
                attempt = 0
                await actions.recovered(recoveredOnAttempt)
                return
            }

            // Reactivating commonly fails for a moment while the interrupting app finishes
            // letting go of the session, so a single attempt gives up far too early.
            apply(AudioInterruptionPolicy.decisionAfterFailedRestart(attempt: attempt), delay: delay)
        }
    }
}

extension AudioInterruptionEvent {
    var diagnosticID: String {
        switch self {
        case .began:
            return "began"
        case .ended(let shouldResume):
            return shouldResume ? "ended_should_resume" : "ended_no_resume"
        case .mediaServicesReset:
            return "media_services_reset"
        }
    }
}

extension AudioInterruptionPolicy.Decision {
    var diagnosticID: String {
        switch self {
        case .hold:
            return "hold"
        case .restart:
            return "restart"
        case .retry(let delay):
            return "retry_\(delay)"
        case .giveUp(let reason):
            return "give_up_\(reason.diagnosticID)"
        }
    }
}
#endif
