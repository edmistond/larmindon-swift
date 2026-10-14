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
- **Unproven:** at least one third-party write-up says `SpeechDetector` "must pair with a
  transcriber." The SDK doesn't enforce that, but the runtime might: the detector could
  produce no results, throw, or need locale assets reserved through `AssetInventory`.
  Phase 0 answers this on a real device. SpeechAnalyzer doesn't run in the iOS Simulator.
- **Fallback if it won't run standalone:** pair the detector with the cheapest
  transcriber we can configure and ignore the transcriber's output. If that costs too
  much energy, then consider Silero via Core ML. Don't start there.

## Phase 0 — Detector spike and shadow mode (no behavior change)

- [ ] **`SpeechActivityDetector`**, a small class in `Sources/SpeechPipeline`: one
  `SpeechAnalyzer` with only a `SpeechDetector`, a `DynamicAudioBufferConverter` to
  `bestAvailableAudioFormat`, and input stamped with `bufferStartTime` from a running
  sample count. It outputs `(range, speechDetected)` events on an `AsyncStream`.

  *Why:* this one component is all the gate needs from Apple, and it can be reused for
  the plot-only VAD gap in `worklist.md` ("Plot-only mode has no VAD").

- [ ] **A tee that doesn't steal frames.** `capture.frames` is a single-reader
  `AsyncStream`, and multiple readers don't each get every frame. Put a
  `VoiceActivityGate` stage between `capture.frames` and
  `SonioxTranscriptionSource.start(audioFrames:)` in `CaptionSession`
  (`CaptionSession.swift:369`). It reads each frame once, feeds the detector, and
  forwards the frame. In shadow mode it forwards everything.

  *Why:* gating then stays independent of any one provider, so a second backend gets it
  for free. Don't put it inside `SonioxTranscriptionSource`.

- [ ] **Shadow logging.** Log `vad_segment` events (start/end in stream ms, capture
  instant) and, per run, the fraction of time the gate *would have* been closed. The
  key metric: **Soniox tokens whose timestamps fall inside a would-be-closed range.**
  Each one is a word the gate would have clipped. `SonioxStreamTimeline` already maps
  stream milliseconds back to capture instants, so attributing tokens is cheap.

- [ ] **Answer on hardware, then record the answers here:**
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
