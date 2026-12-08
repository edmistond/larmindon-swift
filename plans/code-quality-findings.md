# Larmindon Code Quality & Efficiency Findings

> **Superseded as a plan.** The actionable items below were merged into
> [maintenance-and-modularization-plan.html](maintenance-and-modularization-plan.html)
> on 2026-12-08 (Phase G, tasks 03A, 03D, 03B, 04B, 04C, and "Deliberately left alone").
> That HTML file is the canonical cleanup plan; this report is kept as evidence.

*Report-only evaluation of the SwiftUI + SpeechAnalyzer + Soniox codebase (`Sources/`, `Widgets/`, `Project.swift`).*

---

## Executive Summary

Overall, this is a **well-engineered, unusually disciplined Swift 6 codebase**: module boundaries are clean (`LarmindonKit` split into `Core`, `SpeechPipeline`, `AudioRouting`, `Networking`, `UI`, `Debug`), non-obvious platform quirks are rigorously documented with diagnostic evidence, and pure state/policy types (`CaptureStatusTracker`, `AudioInterruptionPolicy`, `WebSocketTransport`, `NetworkPathObserving`) make the hardest lifecycle paths unit-testable off-device.

The main weaknesses are **several high-frequency MainActor/audio-thread inefficiencies** (most notably SwiftUI observation leaks and running Soniox audio encoding on `@MainActor`) and **significant duplication between the on-device and server audio capture stacks**.

---

## 1. Obvious Inefficiencies (Ranked by Impact)

### 1.1 SwiftUI `@Observable` invalidation storm + synchronous Keychain IPC in `body`
* **Observation leak in root view:** In [`LarmindonRootView.swift`](../Sources/UI/LarmindonRootView.swift#L215-L243), `captions` reads `session.store.finalizedChunks` and `session.store.volatileCaptions` directly inside `LarmindonRootView.body`. Even though leaf controls like `CaptureStatusLabel`, `CornerClearButton`, `ToolbarClearButton`, and `TranscriptShareLink` were extracted specifically so caption updates wouldn't rebuild the root view, reading `session.store` in `LarmindonRootView` invalidates the **entire `LarmindonRootView` body** on every volatile caption update.
* **Keychain IPC on every redraw in Soniox mode:** Because `LarmindonRootView.body` re-evaluates on every volatile update, it also re-evaluates `isSelectedModeConfigured` ([`LarmindonRootView.swift`](../Sources/UI/LarmindonRootView.swift#L411-L415)), which calls `KeychainProviderCredentialStore().hasCredential(for: .soniox)` (`SecItemCopyMatching` IPC to `securityd`) synchronously on the main thread every time partial captions update.
* **Full-transcript string rebuild for `.disabled(...)` on macOS:** In [`LarmindonApp.swift`](../Sources/App/LarmindonApp.swift#L51-L56), `TranscriptCommands` checks `.disabled(session.store.fullTranscript.isEmpty)`. On every caption update, `fullTranscript` allocates and joins the entire transcript into one `String` just to test `.isEmpty` instead of checking `finalizedChunks.isEmpty && volatileCaptions.isEmpty`.

**Suggested fix:**
* Wrap `CaptionDisplayView` in a small leaf view that owns/reads `session.store` so `LarmindonRootView.body` does not register observation dependencies on `finalizedChunks` or `volatileCaptions`.
* Cache `hasSonioxCredential` (e.g., on `CaptionSession` or in `@State` refreshed when settings close/credential changes) instead of calling `SecItemCopyMatching` inside `body`.
* Replace `session.store.fullTranscript.isEmpty` in `TranscriptCommands` with `session.store.finalizedChunks.isEmpty && session.store.volatileCaptions.isEmpty`.

---

### 1.2 Soniox audio resampling, Opus/FLAC encoding, and Ogg muxing run on `@MainActor`
* [`SonioxTranscriptionSource`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L30-L31) is `@MainActor`, and both `audioTask` (`sendAudio(_:)`) and `eventTask` (`consumeEvents(_:connectionID:)`) inherit `@MainActor` isolation ([`SonioxTranscriptionSource.swift`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L207-L284)).
* That means `encoder.encode(frame.buffer)`—including `AVAudioConverter` resampling (e.g., 48 kHz → 16/24 kHz), Opus/FLAC compression, Ogg page framing, and byte-by-byte CRC-32—runs **on the main thread** ~50–60 times/sec, directly competing with SwiftUI layout, scrolling, and touch handling.
* (`SonioxRealtimeClient` is an `actor`, so WebSocket sends and JSON decoding happen off-main, but all encoding and `SonioxSentenceAccumulator` work happens on `@MainActor`.)

**Suggested fix:**
* Move the audio encoding/sending loop (`sendAudio`), encoder ownership, and `SonioxSentenceAccumulator` / freshness processing onto a dedicated `actor` or `nonisolated` worker task, keeping only the `TranscriptionSource` conformance surface or result publishing on `@MainActor` if needed.

---

### 1.3 Unthrottled ~60 Hz level-update hops to `@MainActor` in On-Device mode
* Server mode's `ServerAudioLevelReporter` ([`AudioCaptureSession.swift`](../Sources/SpeechPipeline/AudioCaptureSession.swift#L301-L369)) throttles snapshots on the audio side to once every 250 ms before yielding to `levelContinuation`.
* By contrast, on-device mode's `AudioTapSink` + `LiveAudioState` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L890-L972)) yields a new `AudioLevelSnapshot` on **every single audio callback** (~60 Hz at 768 frames / 48 kHz), waking `CaptionSession.levelTask` on `@MainActor` 60 times/sec to run `receiveAudioLevels` → `captureStatusTracker.audioArrived` + `evaluate`, only for `publishAudioLevels` ([`CaptionSession.swift`](../Sources/SpeechPipeline/CaptionSession.swift#L929-L947)) to drop ~2/3 of them under its 50 ms throttle.
* `LiveAudioState` also constructs multiple `Date()` instances per audio callback inside its lock ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L971-L980)) instead of using monotonic uptime (`ProcessInfo.processInfo.systemUptime` or `ContinuousClock`).

**Suggested fix:**
* Gate `levelContinuation.yield` on the audio side (similar to `ServerAudioLevelReporter`) at ~20 Hz (50 ms) or when speech state / buffer length changes, and track silence/audio-arrival state without waking `@MainActor` 60 times/sec.
* Replace `Date()` in `LiveAudioState` with `ProcessInfo.processInfo.systemUptime`.

---

### 1.4 Double buffer copying and per-buffer heap allocations on the audio path
* **Double `AVAudioPCMBuffer` copies:**
  * On macOS non-default devices, `MacOSDirectAudioDeviceCapture.makeMonoBuffer` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L742-L791)) and `SharedMacOSAudioDeviceCapture.makeMonoBuffer` ([`AudioCaptureSession.swift`](../Sources/SpeechPipeline/AudioCaptureSession.swift#L561-L612)) allocate a fresh `AVAudioPCMBuffer` (plus two temporary Swift arrays via `compactMap` and `map(\.frameCount)` on the `.userInteractive` audio callback), and then `AudioTapSink.handle` / `SharedAudioCaptureSink.handle` immediately copy that freshly created buffer **a second time** via `buffer.copyPCMBuffer()`.
  * In on-device mode, when the capture format already matches `analysisFormat`, `DynamicAudioBufferConverter.convert` ([`DynamicAudioBufferConverter.swift`](../Sources/SpeechPipeline/DynamicAudioBufferConverter.swift#L18-L20)) calls `buffer.copyPCMBuffer()` again on a buffer that was already copied in `AudioTapSink`.
* **Per-packet allocations in encoders & muxer:**
  * `DynamicAudioBufferConverter`, `SonioxPCMConverter`, `SonioxOpusEncoder`, and `SonioxFLACEncoder` each allocate new `AVAudioPCMBuffer` / `AVAudioCompressedBuffer` and `InputProvider` objects on every buffer (~60/sec).
  * `OggOpusMuxer.makePage` ([`OggOpusMuxer.swift`](../Sources/SpeechPipeline/OggOpusMuxer.swift#L94-L127)) allocates `[Data]`, `[UInt8]` lacing arrays, `Array("OggS".utf8)`, and a new `Data` per 20 ms packet.
* **Scalar loops where `Accelerate` (`vDSP`) fits:** `AudioLevelMeter.measure` ([`AudioLevels.swift`](../Sources/Core/AudioLevels.swift#L95-L163)) and `makeMonoBuffer` downmixing run scalar Swift loops rather than `vDSP_rmsqv` / `vDSP_maxmgv` / `vDSP` vector operations (modest per buffer, but worthwhile over hours-long sessions).

**Suggested fix:**
* Avoid `buffer.copyPCMBuffer()` when the buffer is already newly allocated (`makeMonoBuffer`, or `DynamicAudioBufferConverter` when receiving already-copied tap buffers).
* Reuse pre-allocated scratch `AVAudioPCMBuffer` / `AVAudioCompressedBuffer` / `InputProvider` instances inside the single-consumer converters/encoders rather than allocating per frame.
* Avoid `Array("OggS".utf8)` and intermediate `[Data]` allocations in `OggOpusMuxer` (e.g., static header bytes, writing directly into a single pre-sized `Data`).

---

### 1.5 Long-session O(N) & unbounded memory growth
* **`CaptionDisplayView` diffing:** `ForEach(Array(finalizedChunks.enumerated()), id: \.element.id)` ([`CaptionDisplayView.swift`](../Sources/UI/CaptionDisplayView.swift#L76-L94)) allocates a new `[(Int, TranscriptChunk)]` array on every update, and `captionRow` wraps every visible line in `Text(AttributedString(text))` ([`CaptionDisplayView.swift`](../Sources/UI/CaptionDisplayView.swift#L206)). Over hours of captioning, `finalizedChunks` grows unboundedly, making each `ForEach` pass and `CaptionStore.transcript(for:)` scan proportionally heavier.
* **Unbounded `finalizedRanges` set:** `LiveSpeechAnalyzerTranscriptionSource`'s `transcriberTask` keeps a `Set<String>` of every finalized `CMTimeRange.stableKey` ever seen ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L212-L229)), formatting 4 integers into a string per result and never pruning old entries.
* **Minor diagnostics / utility inefficiencies:**
  * `DiagnosticRecorder.events` trims its ring buffer via `events.removeFirst(events.count - capacity)` on a plain `Array` ([`Diagnostics.swift`](../Sources/Debug/Diagnostics.swift#L144-L146)), shifting up to 2,000 elements once full.
  * `TranscriptExport.fileName(for:)` ([`TranscriptExport.swift`](../Sources/Core/TranscriptExport.swift#L56-L61)) and `DiagnosticRecorder.activatePersistence` ([`Diagnostics.swift`](../Sources/Debug/Diagnostics.swift#L218-L220)) allocate a new `DateFormatter` / `ISO8601DateFormatter` per call.
  * `SonioxRealtimeClient.receiveLoop` filters `response.tokens` in two passes ([`SonioxRealtimeClient.swift`](../Sources/SpeechPipeline/SonioxRealtimeClient.swift#L235-L236)), and `observeFreshness` concatenates `[newlyFinalizedTokens + nonFinalTokens]` just to compute `.max()` ([`SonioxTranscriptionSource.swift`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L504-L505)).

---

## 2. Code Quality & Maintainability Assessment

### 2.1 Duplication across the capture & Core Audio layer
1. **Two parallel capture implementations:** `LiveSpeechAnalyzerTranscriptionSource` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L561-L940)) and `AudioCaptureSession` ([`AudioCaptureSession.swift`](../Sources/SpeechPipeline/AudioCaptureSession.swift#L133-L645)) duplicate almost the entire capture stack:
   * `MacOSDirectAudioDeviceCapture` vs. `SharedMacOSAudioDeviceCapture` (identical Core Audio IOProc setup, format validation, stream enumeration, and mono downmixing).
   * `AudioTapSink` vs. `SharedAudioCaptureSink`.
   * `macOSInputDeviceNominalSampleRate` vs. `sharedMacOSNominalSampleRate`.
   * `AudioCaptureSession` could back `LiveSpeechAnalyzerTranscriptionSource` as well (parameterized by a level-reporter strategy), eliminating ~350–400 lines of duplicated Core Audio and tap plumbing.
2. **Three identical `AVAudioConverter` input providers:** `AudioConverterInputProvider` ([`DynamicAudioBufferConverter.swift`](../Sources/SpeechPipeline/DynamicAudioBufferConverter.swift#L67-L87)), `SonioxAudioConverterInputProvider` ([`SonioxTranscriptionSource.swift`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L1309-L1331)), and `SonioxOpusInputProvider` ([`SonioxWireEncoder.swift`](../Sources/SpeechPipeline/SonioxWireEncoder.swift#L403-L423)) are identical copies of the same single-buffer provider class.
3. **Core Audio helper duplication & dead code:**
   * `macOSDefaultInputDeviceID()` ([`AudioEngineInputConfigurator.swift`](../Sources/SpeechPipeline/AudioEngineInputConfigurator.swift#L105-L126)) duplicates `MacAudioDeviceProvider.defaultInputDeviceID()` ([`AudioRouteManager.swift`](../Sources/AudioRouting/AudioRouteManager.swift#L539-L553)).
   * `MacAudioDeviceProvider.inputDevicesWithIDs()` ([`AudioRouteManager.swift`](../Sources/AudioRouting/AudioRouteManager.swift#L510-L537)) duplicates `inputDevices()` and has no callers.

### 2.2 Oversized files & complexity hotspots
* Three files carry multiple distinct responsibilities and exceed 1,000 lines:
  * [`SonioxTranscriptionSource.swift`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift) (1,331 lines): mixes provider lifecycle, reconnect state machine, latency/send-window telemetry, `SonioxSentenceAccumulator`, `SonioxSpeakerSegmentFormatter`, and `SonioxPCMConverter`.
  * [`CaptionSession.swift`](../Sources/SpeechPipeline/CaptionSession.swift) (1,291 lines): mixes session state machine, iOS interruption recovery, macOS route recovery, clear/undo, mic config persistence (`MicrophoneConfigurationStore`), and level/status publishing.
  * [`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift) (1,040 lines).
* The three [`.swiftlint-baseline.json`](../.swiftlint-baseline.json) cyclomatic complexity exceptions (`CaptionSession.performStart` at 20, `LiveSpeechAnalyzerTranscriptionSource.startSpeechAnalyzerPipeline` at 15, `AudioRouteManager.apply` at 11) match the densest orchestration functions and would benefit from stage extraction.

### 2.3 Minor lifecycle & hygiene issues
* **Missing stream termination:** `LiveSpeechAnalyzerTranscriptionSource.stop()` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](../Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L81-L122)) finishes `continuation` (via `failureReporter.stop()`) but never calls `levelContinuation.finish()`, unlike `AudioCaptureSession.stop()`. Any consumer awaiting `levelUpdates` without external task cancellation would hang.
* **Implicit teardown ordering dependency:** `SonioxTranscriptionSource.performStop()` ([`SonioxTranscriptionSource.swift`](../Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L863-L866)) awaits `audioTask.value` before cancelling anything; if `stop()` is called directly while `audioFrames` is still open (outside `CaptionSessionTeardown`), it stalls until the 5-second `shutdownWatchdog` fires.
* **Duplicate state/work:**
  * `CaptionSession.lastVolatileResult` ([`CaptionSession.swift`](../Sources/SpeechPipeline/CaptionSession.swift#L19)) duplicates `store.volatileCaptions` solely for `SessionTranscriptSection` in [`MicrophonePanelView.swift`](../Sources/UI/MicrophonePanelView.swift#L549).
  * `routeManager.onRouteChange` ([`CaptionSession.swift`](../Sources/SpeechPipeline/CaptionSession.swift#L157-L162)) wraps an already-`@MainActor` callback in another `Task { @MainActor in ... }` and calls `routeManager.refresh()` immediately after `AudioRouteManager` already refreshed.
* **Logging consistency:** `AudioRouteManager` and `SystemInputPickerButton` still use `print(...)` for several errors ([`AudioRouteManager.swift`](../Sources/AudioRouting/AudioRouteManager.swift#L114), [`InputPickerControl.swift`](../Sources/AudioRouting/InputPickerControl.swift#L146)) instead of `DiagnosticRecorder` / `OSLog`.

---

## 3. Quickest Wins (Highest ROI)

1. **Isolate `session.store` reads out of `LarmindonRootView.body`** (let `CaptionDisplayView` or a thin wrapper read `store`, and cache `hasSonioxCredential` instead of calling `KeychainProviderCredentialStore` inside `body`), and fix `.disabled(session.store.fullTranscript.isEmpty)` in `TranscriptCommands`.
2. **Move Soniox encoding/muxing (`sendAudio`) off `@MainActor`** onto a dedicated actor/background task so resampling, Opus/FLAC encoding, and Ogg CRC-32 never contend with UI frames.
3. **Unify `LiveSpeechAnalyzerTranscriptionSource` onto `AudioCaptureSession`** (eliminating the duplicated Core Audio capture stack, redundant `copyPCMBuffer()`, and 60 Hz unthrottled `levelContinuation` yields).

---

## 4. Evaluation of the findings above (2026-12-05)

Checked against the code at `4c06fbe`. Nearly every claim is factually accurate; about a
third are worth acting on. Not opened during this check, so taken as stated: the Ogg
muxer internals, `makeMonoBuffer`, the `AudioLevelMeter` loops, and the date-formatter
call sites.

### 4.1 Worth fixing: real, cheap, low risk

| Finding | Verdict |
|---|---|
| 1.1 Root view reads `session.store` captions | Real, and the best item in the report. `captions` is a computed property on `LarmindonRootView`, so every volatile update re-runs the whole root body, toolbar included. It undoes the leaf-view extraction already done. |
| 1.1 Keychain lookup in `body` | Real, as a consequence of the above. `isSelectedModeConfigured` is read three times per body pass and makes a Keychain call each time, in server mode only. Needs a cached value refreshed when Settings closes. |
| 1.1 `fullTranscript.isEmpty` for the menu item | Real. Builds the whole transcript string to test emptiness. One-line fix. |
| 2.3 `levelContinuation.finish()` missing in on-device `stop()` | Real but harmless today: `CaptionSession` cancels `levelTask` itself. One-line fix. |
| 2.1 Three identical converter input providers | Real. Safe mechanical dedupe. |
| 2.1 `inputDevicesWithIDs()` dead, `macOSDefaultInputDeviceID()` duplicated | Real. The first has no callers. |
| 2.3 Double `refresh()` on route change | Real. `AudioRouteManager` refreshes, then `recordCurrentAudioRoute` refreshes again. Trivial. |

### 4.2 Real, but measure before touching

- **1.2 Soniox encoding on the main actor.** True, but "directly competing with layout" is
  overstated: Opus on a 20 ms frame is typically well under a millisecond. The send-window
  diagnostics already record encode duration and longest encode per run; read a real bundle
  first. Moving it changes *where* the work runs, not how much there is, so it can only
  help UI hitching, not battery. It also touches the reconnect state (`client`,
  `reconnectTask`, `timeline`).
- **1.3 Unthrottled level updates in on-device mode.** True. See 5.1 item 3 for why this
  matters more than the report says.

### 4.3 Deliberate or workaround-driven (the report misreads these)

- **1.4 "Double buffer copy" in the tap sinks.** The copy is required on the
  `AVAudioEngine` path because the engine reuses tap buffers. Only the direct Core Audio
  path, where `makeMonoBuffer` has just allocated the buffer, pays a redundant copy.
- **2.1 / Quick win 3, unify the two capture stacks.** The duplication is real (about 350
  lines), but this is the code under "don't undo these" in `CLAUDE.md`, and the two level
  reporters mean different things on purpose (speech activity versus token arrival). It is
  task 04A in `plans/maintenance-and-modularization-plan.html`, which already sequences it
  behind lifecycle tests and a hardware pass. Not a quick win.
- **2.3 Soniox `performStop` awaits `audioTask` first.** That is the drain: captured audio
  is sent before the end-of-stream frame. The stall needs a caller that stops without
  closing the frame stream; nothing does, and the watchdog covers it.
- **1.5 Unbounded `finalizedRanges`.** Guards against SpeechAnalyzer re-delivering
  finalized results. One short string per finalized result; a few hundred KB after hours.
- **1.5 `finalizedChunks` grows unbounded.** That is full scrollback, a feature. The cost
  it creates is real, but the fix is 5.1 item 2, not a cap.

### 4.4 Real but not worth the churn

Per-buffer allocations in the encoders and Ogg muxer, vDSP for the level meter, the
ring-buffer `removeFirst`, per-call date formatters, the two-pass token filter,
`lastVolatileResult`, and the `print` calls. All true, all at 50–100 small operations a
second or rarer.

---

## 5. Independent analysis and proposed changes

Written as the person who would maintain this. "Verified" means read in the code;
"theorized" means the mechanism is clear but the size of the win has not been measured.

One piece of context the report above lacks: `plans/maintenance-and-modularization-plan.html`
already proposes most of the structural work (typed settings 03A, provider seam 03B,
capture unification 04A–04C, smaller orchestration 05A). Phases 01 and 02 are done. The
proposals below slot into that plan instead of competing with it.

### 5.1 Performance, with no effect on accuracy

Nothing here changes what audio reaches a recognizer: no sample-rate, bitrate, buffer-size,
drop-policy, or gating changes.

1. **Stop the root view observing captions.** (Verified.) Same as 1.1. Move the
   `session.store` reads into a leaf view, cache the credential check, fix the menu item's
   `.disabled`. This is the only item certain to reduce work on every caption update.
2. **Make a volatile update cost O(1) instead of O(transcript length).** (Mechanism
   verified, win theorized.) The comment at the top of `CaptionDisplayView` says a volatile
   update "re-diffs only the tail", but the body rebuilds
   `Array(finalizedChunks.enumerated())` and hands `ForEach` a new collection on every
   volatile update, several times a second. Three hours in, that is thousands of elements
   per update. Proposal: put the finalized `ForEach` in its own `Equatable` child view
   keyed on the chunk array's identity plus the speaker at the seam, so SwiftUI skips it
   when only the tail changed. Scrollback stays complete and lazy. Needs a look in
   Instruments and a scroll-behavior check on the phone before it is called a win.
3. **Throttle on-device level snapshots on the audio thread.** (Verified.) In on-device
   mode the tap wakes the main actor once per audio callback, about 62 times a second at
   768 frames, for the whole session. The main screen shows no meter; `audioLevels` is only
   read by the Microphone panel. So these wakeups mostly feed `CaptureStatusTracker`, whose
   thresholds are in seconds. Server mode already publishes 4 a second. Proposal: give
   `LiveAudioState` the same shape as `ServerAudioLevelReporter`: publish immediately when
   speech state or buffer size changes, otherwise at most 20 a second. The battery effect
   is theorized; `ProcessEnergyReading` is already sampled during capture, so compare two
   on-device sessions before and after.
4. **Take encoding off the main actor only as part of plan task 04C.** (Verified it runs
   on main; need unproven.) Both the Soniox encode loop and the on-device conversion loop
   inherit the main actor. Don't do this as a standalone change: it reshuffles the
   reconnect state for a hitch nobody has reported.
5. **Drop the redundant copy on the macOS direct-capture path** when 04B defines frame
   ownership. Not before; the saving is one small `memcpy` per callback.

### 5.2 Organization and maintainability

1. **One settings value instead of nine optional parameters.** (Verified.) Adding a
   capture setting today means touching `CaptionSession.init`, `start`, `startIfIdle`, the
   stored properties, `makeSource`, and both views' `@AppStorage` lists. Two keys
   (`"vadSensitivity"`, `"profanityFilterEnabled"`) are still bare string literals in two
   files. This is plan task 03A, and I would do it first among the structural items: it is
   testable off-device and every later setting gets cheaper.
2. **Give session state and banners types.** (Verified.) `speechAnalyzerState` is a
   `String` that `CaptureControls` compares against `"Error"`. `lastError` carries real
   errors, the silent-capture warning, and the reconnect notice, and is cleared by string
   equality (`if lastError == warning { lastError = nil }`). An enum for state and a small
   banner type that records its source would remove a class of stale-banner bugs and make
   the clearing rules testable.
3. **Pure file moves, no behavior change.** (Verified.) The three oversized files each
   hold types that have nothing to do with the file's name:
   `LiveSpeechAnalyzerTranscriptionSource.swift` carries about 480 lines of macOS Core
   Audio capture; `SonioxTranscriptionSource.swift` carries the sentence accumulator, the
   speaker formatter, and the PCM converter; `CaptionSession.swift` carries
   `MicrophoneConfigurationStore`. Moving them out is zero-risk, makes diffs smaller, and
   is the first step of 04A anyway. I would not do "stage extraction" of `performStart`
   for its own sake; its generation guards read better in one place.
4. **Replace the `as? SonioxTranscriptionSource` downcast** in `performStart` with the
   audio-consuming capability from plan task 03B, when a second provider is actually next.
   Until then it is one branch and not worth abstracting.
5. **Hygiene batch.** The 4.1 items other than 1.1, plus the stale comment in
   `CaptionDisplayView` if item 5.1.2 is not done.

### 5.3 What I would not do

- Cap, window, or summarize the transcript. Scrollback is the feature.
- Reuse scratch buffers in the encoders or hand-roll vDSP. Small wins on code that is
  correct and tested, with real risk of subtle audio bugs.
- Change the per-update Soniox diagnostics. One row per update is a lot of rows over a
  long session, but writes are batched (50 events or 2 seconds, WAL), and those rows are
  the measurement data for the relay decision. Revisit after that decision.
- Split into more build targets (05B) before the seams above have settled.

### 5.4 Proposed order

| Step | Change | Risk | How to verify |
|---|---|---|---|
| 1 | 5.1.1 root observation, credential cache, menu item | Low | Unit tests; watch body re-evaluations in Instruments |
| 2 | Hygiene batch (4.1, minus 1.1) | Very low | `./scripts/check.sh` |
| 3 | File moves (5.2.3) | Very low | `./scripts/check.sh`; separate checkpoint per file |
| 4 | 5.1.3 on-device level throttle | Low | New reporter tests; one on-device session on the phone, check meter and status still track |
| 5 | 5.1.2 finalized list isolation | Medium | Instruments on a long transcript; scroll-follow and Clear/undo on the phone |
| 6 | 5.2.1 typed settings (plan 03A) | Medium | Existing preference and restart tests; stored values resolve identically |
| 7 | 5.2.2 typed state and banners | Medium | Existing interruption/restart tests plus new banner-clearing tests |
| Later | 03B, 04A–04C per the existing plan, including encode off main | High, hardware-sensitive | As that plan specifies |

Steps 1–3 are about half a day and carry almost no hardware risk. Steps 4 and 5 are the
ones that need the phone.
