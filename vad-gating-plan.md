# VAD Gating for Server Backends

Plan from 2026-10-14 for sending audio to server backends (Soniox now, others later) only
while someone is speaking, using Apple's `SpeechDetector` instead of bundling Silero or
another model. Rationale is recorded next to each item, same as `worklist.md`.

## Framing

- **This is an experiment with two goals:** less battery drain when speech is
  intermittent, and possibly better accuracy because the server never hears non-speech.
  Cost is not a goal. Soniox charges for the full stream duration, so an open socket
  sending keepalives costs the same as one sending silence.
  - **Battery depends on the net effect.** Gating saves radio time: a cellular or Wi-Fi
    radio that isn't sending a packet every 20 ms can drop to a lower power state.
    Encoding time is saved too. But the detector is a second `SpeechAnalyzer` running
    the whole time, so the savings have to exceed its cost. Phase 0 measures the
    detector's cost alone, and phase 2 measures gated against ungated.
  - **Accuracy might improve.** Silence, HVAC hum and a TV in the next room never reach
    the server, so it has nothing to invent words from. On the other hand, the server
    loses context across gaps, and late onsets clip words. Shadow mode can show clipping
    risk but not accuracy gains; that needs A/B runs on the same audio (see Testing).
  - Uplink bytes drop too: about 4.3 KB/s for Opus and 32 KB/s for PCM, for every second
    the gate is closed. That's a side benefit, not a goal.
- **The real cost is missed words.** A gate that opens late clips the first syllable. For
  someone reading captions to follow a meeting, a clipped word is worse than a wasted
  kilobyte. That's why phase 0 measures in shadow mode before anything gets dropped,
  which also follows the existing `context_dump.md` advice not to start with destructive
  VAD.
- **Idle disconnect is out of scope for now.** Closing the stream after a long silence
  is the only way gating would cut the bill. Cost isn't a goal, and an idle socket
  sending keepalives uses little power, so it stays in phase 3 as a note.

## Can we use SpeechDetector instead of Silero?

Probably yes. The SDK supports it at the type level; whether it works standalone at
runtime still has to be tested on hardware.

- The on-device path already runs one:
  `LiveSpeechAnalyzerTranscriptionSource.swift:168` builds
  `SpeechDetector(detectionOptions:reportResults: true)` next to the transcriber and reads
  `result.speechDetected` to drive the level meter. The `vadSensitivity` setting already
  maps to `SpeechDetector.SensitivityLevel`.
- In the iOS 27 SDK `.swiftinterface`, `SpeechDetector` is a plain `SpeechModule`, so
  `SpeechAnalyzer(modules: [detector])` type-checks with no transcriber. Each
  `SpeechDetector.Result` carries a `range: CMTimeRange` and `resultsFinalizationTime`, so
  detections can be lined up with exact positions in the audio stream rather than with
  wall-clock arrival time.
- `AnalyzerInput(buffer:bufferStartTime:)` lets us stamp each buffer with our own sample
  counter. The detector's timeline then matches the stream we feed the gate, and no
  arrival-time guessing is needed.
- **Answered 2026-10-24: it must pair with a transcriber, and the runtime enforces it with
  a crash.** `prepareToAnalyze` on a detector-only analyzer hits a `fatalError` inside
  Speech.framework: `Speech/SpeechDetector.swift:230: Fatal error: Cannot create
  SpeechDetector-only worker; use with a transcriber module`. Reproduced on macOS 27
  with a standalone probe. The first shadow run on the iPhone (iOS 27.0.1) crashed the app
  as soon as it started, which is presumably the same trap; confirm against the `.ips`. A
  `fatalError` can't be caught, so a "try standalone, fall back" design isn't possible.
- **Now using the fallback:** the detector is paired with the cheapest transcriber we can
  configure, and the transcriber's output is ignored (`SpeechActivityDetector`). If that
  costs too much energy, then consider Silero via Core ML.
- **Open, and possibly worse:** on macOS 27, the paired detector returned **zero results**
  in every configuration tried: real (`say`) speech with pauses, detector listed first or
  second, with and without `bufferStartTime`, with and without volatile transcriber
  results, real-time pacing, and high sensitivity. The transcriber produced results on the
  same audio every time. If iOS does the same, `SpeechDetector` gives us nothing and the
  gate needs another signal: the transcriber's own result ranges (`audioTimeRange`), or
  Silero. Look at `results` in `vad_window` and `vad_shadow_summary`.
- **First paired run on the iPhone (2026-10-24, bundle `0C096B1D`):** no crash.
  `vad_detector_prepared` arrived in 257 ms, with assets reported only `supported` and
  nothing installed. Results then failed immediately with `RecogRejected`, giving 0 results
  over 7 s. The shadow hadn't reserved its locale, while the on-device path reserves
  `en_US` on the same phone and works, so the shadow now reserves too. The next run should
  show whether that was the cause. `vad_detector_prepared` now logs `locale`, `reserved`,
  per-module asset status and `installed_locales`. Failures name the module that failed
  (`detector`, `transcriber`, `analyzer`) along with the error's domain and code.
- **Second paired run (2026-10-24, bundle `048A2523`, three starts):** the reservation
  idea is ruled out. Assets were `installed` for both modules and `en_US` was installed.
  `reserved: false` most likely means "already held", which is also what macOS returned.
  Every start failed with **`detector: RecogRejected (SFSpeechErrorDomain 1)`**. The
  detector's own results stream rejects; the transcriber is fine. On macOS the on-device
  path's exact settings (`.fastResults`, `.volatileResults`, `.audioTimeRange`) also gave
  zero detector results. Apple's docs describe the detector as a way to "gate
  transcription by the presence of voices", which reads as an internal gate for the
  transcriber, not a speech-activity signal for our own use.
- **Still to check:** in on-device mode, does Microphone panel → VAD state ever read
  "Speech detected"? That label comes only from detector results. "Speech recognized"
  means transcriber activity, and "VAD error: …" means the detector failed there too.
  If it never says "Speech detected", `SpeechDetector` is a dead end on iOS 27. The gate
  would then use the transcriber's own result ranges (`audioTimeRange`, already used by
  the on-device path) or Silero. The on-device level meter's detector input would also be
  dead code.

## Phase 0 — Detector spike and shadow mode (no behavior change)

- [x] **`SpeechActivityDetector`** (`SpeechActivityDetector.swift`): one `SpeechAnalyzer`
  holding only a `SpeechDetector`. It installs assets if `AssetInventory` says any are
  needed, converts to `bestAvailableAudioFormat`, and stamps each buffer with
  `bufferStartTime` from a running stream position. Behind the `SpeechActivityDetecting`
  protocol, so tests can script results.

  *Why:* this one component is all the gate needs from Apple, and it can be reused for
  the plot-only VAD gap in `worklist.md` ("Plot-only mode has no VAD").

- [x] **A tee that doesn't steal frames.** `SpeechActivityShadow.tee` reads
  `capture.frames` once and forwards every frame to Soniox before doing anything else.
  It then queues the frame for the detector on a separate task, with up to ~10 s of
  backlog while the analyzer prepares. `CaptionSession.providerAudioFrames` wires it in
  only when the setting is on.

  *Why:* gating then stays independent of any one provider, so a second backend gets it
  for free. Don't put it inside `SonioxTranscriptionSource`.

- [x] **Shadow logging.** `SimulatedSpeechGate` (`SpeechGateModel.swift`) replays the
  phase-2 gate from detector results, using 300 ms onset padding and 1 s hangover.
  `ShadowTokenAudit` checks each of Soniox's finalized words against the stretches the
  gate would have withheld. Soniox reports words through
  `SonioxTranscriptionSource.onFinalizedWords`, mapped to capture time with its
  existing `SonioxStreamTimeline`. No transcript text is logged.

  Turn it on with Settings → Server Transcription → **Log speech detection
  (experiment)**. It uses the VAD sensitivity setting and takes effect at the next start.

### Reading the diagnostics (category `vad`)

| Event | When | What to look at |
| --- | --- | --- |
| `vad_detector_prepared` | First frame | `asset_status`, `installed_assets`, `prepare_ms`, `analysis_rate`. If this is missing, it never prepared. |
| `vad_detector_failed` | On error | `stage` (`prepare` or `results`) and `message`. A failure here is the "must pair with a transcriber" answer. |
| `vad_result` | First 40 results | `start_ms`/`end_ms` show how big the ranges are and whether they're contiguous. `lag_ms` is time from capture to result. |
| `vad_window` | Every 30 s of audio | `results` still growing means the detector is alive. `coverage_lag_ms` is how far behind it's running. |
| `vad_segment` | Each simulated open stretch | Stream-time bounds, for lining up with what was said. |
| `vad_withheld_token` | First 60 per run | A Soniox word the gate would have withheld. `clipped=true` means over half of it was withheld. See below for reading `since_close_ms` and `until_open_ms`. |
| `vad_shadow_summary` | ~8 s after Stop | Totals: `withheld_fraction`, `tokens_clipped` / `tokens_partial` / `tokens_evaluated`, and the `onset_lag_*`, `result_lag_*`, `result_length_*` histograms. |

How to read a withheld token:
- **Small `until_open_ms`:** the gate reopened just after the word, so more onset padding would have saved it.
- **Small `since_close_ms`:** the gate had only just closed, so a longer hangover would have saved it.
- **Both large:** the detector missed the speech entirely.

`onset_lag_p95_ms` plus the padding is roughly the pre-roll a real gate needs.

- [ ] **Answer on hardware, then record the answers here.** **First turn on Settings →
  Server Transcription → Log speech detection (experiment), then Stop → Start.** It's off
  by default and nothing is logged without it. The 2026-10-17 to 10-24 runs were all
  wasted this way. `transcription_start_requested` now records `speech_detection_shadow`
  and `vad_sensitivity`, so an export shows whether the experiment was on.
  `vad_detector_prepared` should appear within a second of Start.
  - Does a detector-only analyzer produce results? Does it need assets?
  - Detection lag: how far behind real time does `resultsFinalizationTime` run? This
    sizes the pre-roll buffer.
  - Result granularity: how often do results arrive, and how long are the ranges?
  - Energy cost, from the existing `ProcessEnergyReading` diagnostics, with and without
    the detector.
  - How it behaves on TV, music, crosstalk, and the hearing-aid streaming route.

## Phase 1 — Keepalive (useful even without gating)

- [ ] **`SonioxRealtimeClient.sendKeepalive()`** sends the text frame
  `{"type":"keepalive"}`. It is valid in `.streaming` only. Follow the existing
  `sendPing()` pattern, and remember that `finish()` must remain an empty *text* frame.

- [ ] **An idle-audio timer in `SonioxTranscriptionSource`.** If no audio has been sent
  for 8 s, send a keepalive and repeat every 8 s. Soniox's limit is 20 s; 5–10 s is
  common. The timer keys on "time since last `sendAudio`", not on gate state, so it also
  covers today's gaps: interruptions, capture restarts after route changes, and a
  stalled tap.

  *Why first:* it's small and testable with the fake transport and `AsyncDelay`. It is
  a real fix by itself, since a phone call longer than 20 s currently looks like a dead
  socket. Gating can't ship without it.

- [ ] **Fix the stall watchdog.** `watchForStall` assumes Soniox "answers roughly once a
  second while it receives audio." While no audio is being sent, the server is probably
  silent too, so the 20 s watchdog would treat every pause as a dead socket and
  reconnect. Only count a stall when audio *was* sent during the window. Keep relying on
  the 15 s WebSocket ping to catch a dead connection during pauses, and make a failed
  ping count as connection loss instead of only being logged. (Verify on hardware
  whether Soniox replies to keepalives at all.)

## Phase 2 — Gating behind a setting (default off)

- [ ] **Gate state machine keyed to stream time, not wall clock:**
  - *Closed:* keep a ring of the last ~N ms of frames. N is detection lag plus padding,
    taken from phase 0, probably 500–1000 ms. Send nothing; phase 1 keepalives run.
  - *Opening:* when the detector reports speech starting at `range.start`, send the ring
    from `range.start - padding` onward, then go live.
  - *Open → hangover → closed:* close only after ~1–1.5 s of continuous no-speech
    results. The hangover also supplies the ~200 ms of trailing silence Soniox wants
    before it finalizes.
  - Pre-roll means each speech onset sends a burst faster than real time. Check that
    Soniox accepts it. Their file-streaming use suggests yes.

- [ ] **Encoders stay continuous across gaps.** Don't call `startStream()` again: the
  Opus/FLAC stream just omits the closed time. The encoder can hold at most one partial
  packet across a close. Check that this doesn't delay the last word. If it does, flush
  on close.

- [ ] **Separate accounting.** Track `gated_ms` separately from
  `dropped_disconnected_ms`. Gated audio was dropped on purpose and must not look like
  loss. Add gate-closed fraction, bytes saved, and onset count to `run_completed` and to
  the send-window events. `SonioxStreamTimeline` only appends frames that were sent, and
  each span keeps its own `capturedAt`, so lag math already handles gaps. Pre-roll
  frames will show honestly older ages at each onset.

- [ ] **Reconnect while closed.** Reconnect immediately, as now. A lazy reconnect on the
  next speech would save little, since billing is per stream, and would add delay at the
  worst moment.

- [ ] **UI.** The server meter's colour stays token-driven (the end-to-end signal from
  `ServerAudioLevelReporter`). Add the gate state as a row in the Microphone panel's
  diagnostics section. No new animation.

- [ ] **Setting.** Add "Send audio only during speech" under the server settings, off by
  default. Reuse `vadSensitivity` and relabel it from "On-device VAD sensitivity" to
  "VAD sensitivity". Use the usual flow: `@AppStorage` key in `PreferencesView` and
  `LarmindonRootView` → `CaptionSession.start(...)` → `makeSource`. It takes effect at
  session start.

## Phase 3 — Optional, each measured separately

- [ ] **Manual finalize at gate close** (`{"type":"finalize"}`). Final captions would
  land sooner after each pause. Soniox warns that it "can significantly reduce
  diarization accuracy," and diarization is on. Also rate-limit it: Soniox says
  excessive finalize calls may cause disconnections, so allow at most one every few
  seconds. Ship only if A/B runs show speaker labels hold up. Handle the `<fin>` marker
  token in `SonioxSentenceAccumulator`.
- [ ] **Idle disconnect.** After M minutes closed, end the stream cleanly. On the next
  onset, reconnect and send the pre-roll once connected. This is the only item that
  lowers the Soniox bill. The costs are connect latency (keep the ring long enough to
  cover it) and resetting speaker labels for each stream.

## Testing

- **Accuracy A/B:** play the same recordings (quiet room, HVAC, TV in background,
  crosstalk, long pauses) once ungated and once gated, and compare the transcripts. Look
  for missing words, invented words during non-speech, and changes in speaker labels.
  Repeated controlled inputs are the approach `eval-plan.md` proposes. Even without the
  WER scorer, counting differences by hand over a few recordings answers the question.
- **Battery A/B:** a fixed-length session with intermittent speech, ungated against
  gated, on the same network (try both cellular and Wi-Fi). Compare
  `ProcessEnergyReading` and the battery drop. Include a detector-only run so the
  detector's cost can be separated from the radio savings.
- Unit tests (macOS `CoreTests`): the gate state machine driven by a fake detector event
  stream; keepalive timing with `AsyncDelay`; the stall watchdog not firing while gated;
  `gated_ms` kept separate from dropped audio; pre-roll slicing at sample boundaries.
- Hardware only: detector behaviour, detection lag, energy, clipped onsets, and
  diarization with finalize. The iOS Simulator only proves the code compiles.
