# Larmindon Code Quality & Efficiency Findings

*Report-only evaluation of the SwiftUI + SpeechAnalyzer + Soniox codebase (`Sources/`, `Widgets/`, `Project.swift`).*

---

## Executive Summary

Overall, this is a **well-engineered, unusually disciplined Swift 6 codebase**: module boundaries are clean (`LarmindonKit` split into `Core`, `SpeechPipeline`, `AudioRouting`, `Networking`, `UI`, `Debug`), non-obvious platform quirks are rigorously documented with diagnostic evidence, and pure state/policy types (`CaptureStatusTracker`, `AudioInterruptionPolicy`, `WebSocketTransport`, `NetworkPathObserving`) make the hardest lifecycle paths unit-testable off-device.

The main weaknesses are **several high-frequency MainActor/audio-thread inefficiencies** (most notably SwiftUI observation leaks and running Soniox audio encoding on `@MainActor`) and **significant duplication between the on-device and server audio capture stacks**.

---

## 1. Obvious Inefficiencies (Ranked by Impact)

### 1.1 SwiftUI `@Observable` invalidation storm + synchronous Keychain IPC in `body`
* **Observation leak in root view:** In [`LarmindonRootView.swift`](Sources/UI/LarmindonRootView.swift#L215-L243), `captions` reads `session.store.finalizedChunks` and `session.store.volatileCaptions` directly inside `LarmindonRootView.body`. Even though leaf controls like `CaptureStatusLabel`, `CornerClearButton`, `ToolbarClearButton`, and `TranscriptShareLink` were extracted specifically so caption updates wouldn't rebuild the root view, reading `session.store` in `LarmindonRootView` invalidates the **entire `LarmindonRootView` body** on every volatile caption update.
* **Keychain IPC on every redraw in Soniox mode:** Because `LarmindonRootView.body` re-evaluates on every volatile update, it also re-evaluates `isSelectedModeConfigured` ([`LarmindonRootView.swift`](Sources/UI/LarmindonRootView.swift#L411-L415)), which calls `KeychainProviderCredentialStore().hasCredential(for: .soniox)` (`SecItemCopyMatching` IPC to `securityd`) synchronously on the main thread every time partial captions update.
* **Full-transcript string rebuild for `.disabled(...)` on macOS:** In [`LarmindonApp.swift`](Sources/App/LarmindonApp.swift#L51-L56), `TranscriptCommands` checks `.disabled(session.store.fullTranscript.isEmpty)`. On every caption update, `fullTranscript` allocates and joins the entire transcript into one `String` just to test `.isEmpty` instead of checking `finalizedChunks.isEmpty && volatileCaptions.isEmpty`.

**Suggested fix:**
* Wrap `CaptionDisplayView` in a small leaf view that owns/reads `session.store` so `LarmindonRootView.body` does not register observation dependencies on `finalizedChunks` or `volatileCaptions`.
* Cache `hasSonioxCredential` (e.g., on `CaptionSession` or in `@State` refreshed when settings close/credential changes) instead of calling `SecItemCopyMatching` inside `body`.
* Replace `session.store.fullTranscript.isEmpty` in `TranscriptCommands` with `session.store.finalizedChunks.isEmpty && session.store.volatileCaptions.isEmpty`.

---

### 1.2 Soniox audio resampling, Opus/FLAC encoding, and Ogg muxing run on `@MainActor`
* [`SonioxTranscriptionSource`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L30-L31) is `@MainActor`, and both `audioTask` (`sendAudio(_:)`) and `eventTask` (`consumeEvents(_:connectionID:)`) inherit `@MainActor` isolation ([`SonioxTranscriptionSource.swift`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L207-L284)).
* That means `encoder.encode(frame.buffer)`—including `AVAudioConverter` resampling (e.g., 48 kHz → 16/24 kHz), Opus/FLAC compression, Ogg page framing, and byte-by-byte CRC-32—runs **on the main thread** ~50–60 times/sec, directly competing with SwiftUI layout, scrolling, and touch handling.
* (`SonioxRealtimeClient` is an `actor`, so WebSocket sends and JSON decoding happen off-main, but all encoding and `SonioxSentenceAccumulator` work happens on `@MainActor`.)

**Suggested fix:**
* Move the audio encoding/sending loop (`sendAudio`), encoder ownership, and `SonioxSentenceAccumulator` / freshness processing onto a dedicated `actor` or `nonisolated` worker task, keeping only the `TranscriptionSource` conformance surface or result publishing on `@MainActor` if needed.

---

### 1.3 Unthrottled ~60 Hz level-update hops to `@MainActor` in On-Device mode
* Server mode's `ServerAudioLevelReporter` ([`AudioCaptureSession.swift`](Sources/SpeechPipeline/AudioCaptureSession.swift#L301-L369)) throttles snapshots on the audio side to once every 250 ms before yielding to `levelContinuation`.
* By contrast, on-device mode's `AudioTapSink` + `LiveAudioState` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L890-L972)) yields a new `AudioLevelSnapshot` on **every single audio callback** (~60 Hz at 768 frames / 48 kHz), waking `CaptionSession.levelTask` on `@MainActor` 60 times/sec to run `receiveAudioLevels` → `captureStatusTracker.audioArrived` + `evaluate`, only for `publishAudioLevels` ([`CaptionSession.swift`](Sources/SpeechPipeline/CaptionSession.swift#L929-L947)) to drop ~2/3 of them under its 50 ms throttle.
* `LiveAudioState` also constructs multiple `Date()` instances per audio callback inside its lock ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L971-L980)) instead of using monotonic uptime (`ProcessInfo.processInfo.systemUptime` or `ContinuousClock`).

**Suggested fix:**
* Gate `levelContinuation.yield` on the audio side (similar to `ServerAudioLevelReporter`) at ~20 Hz (50 ms) or when speech state / buffer length changes, and track silence/audio-arrival state without waking `@MainActor` 60 times/sec.
* Replace `Date()` in `LiveAudioState` with `ProcessInfo.processInfo.systemUptime`.

---

### 1.4 Double buffer copying and per-buffer heap allocations on the audio path
* **Double `AVAudioPCMBuffer` copies:**
  * On macOS non-default devices, `MacOSDirectAudioDeviceCapture.makeMonoBuffer` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L742-L791)) and `SharedMacOSAudioDeviceCapture.makeMonoBuffer` ([`AudioCaptureSession.swift`](Sources/SpeechPipeline/AudioCaptureSession.swift#L561-L612)) allocate a fresh `AVAudioPCMBuffer` (plus two temporary Swift arrays via `compactMap` and `map(\.frameCount)` on the `.userInteractive` audio callback), and then `AudioTapSink.handle` / `SharedAudioCaptureSink.handle` immediately copy that freshly created buffer **a second time** via `buffer.copyPCMBuffer()`.
  * In on-device mode, when the capture format already matches `analysisFormat`, `DynamicAudioBufferConverter.convert` ([`DynamicAudioBufferConverter.swift`](Sources/SpeechPipeline/DynamicAudioBufferConverter.swift#L18-L20)) calls `buffer.copyPCMBuffer()` again on a buffer that was already copied in `AudioTapSink`.
* **Per-packet allocations in encoders & muxer:**
  * `DynamicAudioBufferConverter`, `SonioxPCMConverter`, `SonioxOpusEncoder`, and `SonioxFLACEncoder` each allocate new `AVAudioPCMBuffer` / `AVAudioCompressedBuffer` and `InputProvider` objects on every buffer (~60/sec).
  * `OggOpusMuxer.makePage` ([`OggOpusMuxer.swift`](Sources/SpeechPipeline/OggOpusMuxer.swift#L94-L127)) allocates `[Data]`, `[UInt8]` lacing arrays, `Array("OggS".utf8)`, and a new `Data` per 20 ms packet.
* **Scalar loops where `Accelerate` (`vDSP`) fits:** `AudioLevelMeter.measure` ([`AudioLevels.swift`](Sources/Core/AudioLevels.swift#L95-L163)) and `makeMonoBuffer` downmixing run scalar Swift loops rather than `vDSP_rmsqv` / `vDSP_maxmgv` / `vDSP` vector operations (modest per buffer, but worthwhile over hours-long sessions).

**Suggested fix:**
* Avoid `buffer.copyPCMBuffer()` when the buffer is already newly allocated (`makeMonoBuffer`, or `DynamicAudioBufferConverter` when receiving already-copied tap buffers).
* Reuse pre-allocated scratch `AVAudioPCMBuffer` / `AVAudioCompressedBuffer` / `InputProvider` instances inside the single-consumer converters/encoders rather than allocating per frame.
* Avoid `Array("OggS".utf8)` and intermediate `[Data]` allocations in `OggOpusMuxer` (e.g., static header bytes, writing directly into a single pre-sized `Data`).

---

### 1.5 Long-session O(N) & unbounded memory growth
* **`CaptionDisplayView` diffing:** `ForEach(Array(finalizedChunks.enumerated()), id: \.element.id)` ([`CaptionDisplayView.swift`](Sources/UI/CaptionDisplayView.swift#L76-L94)) allocates a new `[(Int, TranscriptChunk)]` array on every update, and `captionRow` wraps every visible line in `Text(AttributedString(text))` ([`CaptionDisplayView.swift`](Sources/UI/CaptionDisplayView.swift#L206)). Over hours of captioning, `finalizedChunks` grows unboundedly, making each `ForEach` pass and `CaptionStore.transcript(for:)` scan proportionally heavier.
* **Unbounded `finalizedRanges` set:** `LiveSpeechAnalyzerTranscriptionSource`'s `transcriberTask` keeps a `Set<String>` of every finalized `CMTimeRange.stableKey` ever seen ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L212-L229)), formatting 4 integers into a string per result and never pruning old entries.
* **Minor diagnostics / utility inefficiencies:**
  * `DiagnosticRecorder.events` trims its ring buffer via `events.removeFirst(events.count - capacity)` on a plain `Array` ([`Diagnostics.swift`](Sources/Debug/Diagnostics.swift#L144-L146)), shifting up to 2,000 elements once full.
  * `TranscriptExport.fileName(for:)` ([`TranscriptExport.swift`](Sources/Core/TranscriptExport.swift#L56-L61)) and `DiagnosticRecorder.activatePersistence` ([`Diagnostics.swift`](Sources/Debug/Diagnostics.swift#L218-L220)) allocate a new `DateFormatter` / `ISO8601DateFormatter` per call.
  * `SonioxRealtimeClient.receiveLoop` filters `response.tokens` in two passes ([`SonioxRealtimeClient.swift`](Sources/SpeechPipeline/SonioxRealtimeClient.swift#L235-L236)), and `observeFreshness` concatenates `[newlyFinalizedTokens + nonFinalTokens]` just to compute `.max()` ([`SonioxTranscriptionSource.swift`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L504-L505)).

---

## 2. Code Quality & Maintainability Assessment

### 2.1 Duplication across the capture & Core Audio layer
1. **Two parallel capture implementations:** `LiveSpeechAnalyzerTranscriptionSource` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L561-L940)) and `AudioCaptureSession` ([`AudioCaptureSession.swift`](Sources/SpeechPipeline/AudioCaptureSession.swift#L133-L645)) duplicate almost the entire capture stack:
   * `MacOSDirectAudioDeviceCapture` vs. `SharedMacOSAudioDeviceCapture` (identical Core Audio IOProc setup, format validation, stream enumeration, and mono downmixing).
   * `AudioTapSink` vs. `SharedAudioCaptureSink`.
   * `macOSInputDeviceNominalSampleRate` vs. `sharedMacOSNominalSampleRate`.
   * `AudioCaptureSession` could back `LiveSpeechAnalyzerTranscriptionSource` as well (parameterized by a level-reporter strategy), eliminating ~350–400 lines of duplicated Core Audio and tap plumbing.
2. **Three identical `AVAudioConverter` input providers:** `AudioConverterInputProvider` ([`DynamicAudioBufferConverter.swift`](Sources/SpeechPipeline/DynamicAudioBufferConverter.swift#L67-L87)), `SonioxAudioConverterInputProvider` ([`SonioxTranscriptionSource.swift`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L1309-L1331)), and `SonioxOpusInputProvider` ([`SonioxWireEncoder.swift`](Sources/SpeechPipeline/SonioxWireEncoder.swift#L403-L423)) are identical copies of the same single-buffer provider class.
3. **Core Audio helper duplication & dead code:**
   * `macOSDefaultInputDeviceID()` ([`AudioEngineInputConfigurator.swift`](Sources/SpeechPipeline/AudioEngineInputConfigurator.swift#L105-L126)) duplicates `MacAudioDeviceProvider.defaultInputDeviceID()` ([`AudioRouteManager.swift`](Sources/AudioRouting/AudioRouteManager.swift#L539-L553)).
   * `MacAudioDeviceProvider.inputDevicesWithIDs()` ([`AudioRouteManager.swift`](Sources/AudioRouting/AudioRouteManager.swift#L510-L537)) duplicates `inputDevices()` and has no callers.

### 2.2 Oversized files & complexity hotspots
* Three files carry multiple distinct responsibilities and exceed 1,000 lines:
  * [`SonioxTranscriptionSource.swift`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift) (1,331 lines): mixes provider lifecycle, reconnect state machine, latency/send-window telemetry, `SonioxSentenceAccumulator`, `SonioxSpeakerSegmentFormatter`, and `SonioxPCMConverter`.
  * [`CaptionSession.swift`](Sources/SpeechPipeline/CaptionSession.swift) (1,291 lines): mixes session state machine, iOS interruption recovery, macOS route recovery, clear/undo, mic config persistence (`MicrophoneConfigurationStore`), and level/status publishing.
  * [`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift) (1,040 lines).
* The three [`.swiftlint-baseline.json`](.swiftlint-baseline.json) cyclomatic complexity exceptions (`CaptionSession.performStart` at 20, `LiveSpeechAnalyzerTranscriptionSource.startSpeechAnalyzerPipeline` at 15, `AudioRouteManager.apply` at 11) match the densest orchestration functions and would benefit from stage extraction.

### 2.3 Minor lifecycle & hygiene issues
* **Missing stream termination:** `LiveSpeechAnalyzerTranscriptionSource.stop()` ([`LiveSpeechAnalyzerTranscriptionSource.swift`](Sources/SpeechPipeline/LiveSpeechAnalyzerTranscriptionSource.swift#L81-L122)) finishes `continuation` (via `failureReporter.stop()`) but never calls `levelContinuation.finish()`, unlike `AudioCaptureSession.stop()`. Any consumer awaiting `levelUpdates` without external task cancellation would hang.
* **Implicit teardown ordering dependency:** `SonioxTranscriptionSource.performStop()` ([`SonioxTranscriptionSource.swift`](Sources/SpeechPipeline/SonioxTranscriptionSource.swift#L863-L866)) awaits `audioTask.value` before cancelling anything; if `stop()` is called directly while `audioFrames` is still open (outside `CaptionSessionTeardown`), it stalls until the 5-second `shutdownWatchdog` fires.
* **Duplicate state/work:**
  * `CaptionSession.lastVolatileResult` ([`CaptionSession.swift`](Sources/SpeechPipeline/CaptionSession.swift#L19)) duplicates `store.volatileCaptions` solely for `SessionTranscriptSection` in [`MicrophonePanelView.swift`](Sources/UI/MicrophonePanelView.swift#L549).
  * `routeManager.onRouteChange` ([`CaptionSession.swift`](Sources/SpeechPipeline/CaptionSession.swift#L157-L162)) wraps an already-`@MainActor` callback in another `Task { @MainActor in ... }` and calls `routeManager.refresh()` immediately after `AudioRouteManager` already refreshed.
* **Logging consistency:** `AudioRouteManager` and `SystemInputPickerButton` still use `print(...)` for several errors ([`AudioRouteManager.swift`](Sources/AudioRouting/AudioRouteManager.swift#L114), [`InputPickerControl.swift`](Sources/AudioRouting/InputPickerControl.swift#L146)) instead of `DiagnosticRecorder` / `OSLog`.

---

## 3. Quickest Wins (Highest ROI)

1. **Isolate `session.store` reads out of `LarmindonRootView.body`** (let `CaptionDisplayView` or a thin wrapper read `store`, and cache `hasSonioxCredential` instead of calling `KeychainProviderCredentialStore` inside `body`), and fix `.disabled(session.store.fullTranscript.isEmpty)` in `TranscriptCommands`.
2. **Move Soniox encoding/muxing (`sendAudio`) off `@MainActor`** onto a dedicated actor/background task so resampling, Opus/FLAC encoding, and Ogg CRC-32 never contend with UI frames.
3. **Unify `LiveSpeechAnalyzerTranscriptionSource` onto `AudioCaptureSession`** (eliminating the duplicated Core Audio capture stack, redundant `copyPCMBuffer()`, and 60 Hz unthrottled `levelContinuation` yields).
