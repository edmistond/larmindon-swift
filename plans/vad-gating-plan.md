# VAD Gating for Server Backends: Parked

Status as of 2026-10-24: **parked, code removed.** This file records what was tried and
learned, so the next attempt doesn't repeat the dead ends. The original plan dates from
2026-10-14.

The experiment's code (shadow tee, simulated gate, token audit, Soniox finalized-word
hook, settings toggle) was added in `a8a1927`, `e25f62f`, `64efd46`, `2433b19` and
`f43db61`, then removed in a single revert. To resume, restore those files from `f43db61`
rather than rewriting them. Only the `DynamicAudioBufferConverter` extraction from
`a8a1927` was kept. The on-device pipeline uses it.

## Goal (revised)

- **Battery only:** stop sending audio to Soniox during long quiet stretches, so the radio
  can drop to a low-power state.
- **Accuracy is not a goal.** Soniox doesn't invent words during silence in real use,
  so withholding non-speech has nothing to fix, and gating risks clipped onsets and lost
  context.
- **Cost is not a goal.** Soniox bills for the full stream, whether it carries audio or
  keepalives.

## Expect modest savings

- Savings only come from pauses longer than the radio's tail timer, which is roughly
  5–10 s on cellular and shorter on Wi-Fi. Today audio goes out about 10 times a second,
  which keeps the radio fully awake. Shorter pauses save almost nothing.
- The screen is on while captions are read, and it probably dominates total drain.
  Expect single-digit percent savings. That's an estimate and hasn't been measured.
- The savings come from sending no packets at all, not from a lower bitrate.

## What we learned about Apple's `SpeechDetector` (iOS 27, macOS 27)

**It can't be used as a gate.**

- **Detector-only analyzer:** `prepareToAnalyze` hits a `fatalError` inside
  Speech.framework: `Speech/SpeechDetector.swift:230: Fatal error: Cannot create
  SpeechDetector-only worker; use with a transcriber module`. A `fatalError` can't be
  caught. Reproduced on macOS 27 with a standalone probe. On the iPhone it crashed the
  app at every shadow start, including relaunches.
- **Paired with a transcriber, iPhone (iOS 27.0.1):** prepares fine (61–257 ms), then
  the detector's own results stream throws `RecogRejected (SFSpeechErrorDomain 1)`
  within a second. This happened on every start, with assets `installed` for both
  modules and `en_US` installed and reserved. The transcriber is not the module that
  fails (bundles `0C096B1D`, `048A2523`).
- **Paired, macOS 27:** no error, but **zero** detector results in every configuration
  tried. That included real speech with pauses, either module order, with and without
  `bufferStartTime`, the on-device path's exact transcriber options (`.fastResults`,
  `.volatileResults`, `.audioTimeRange`), real-time pacing, and high sensitivity. The
  transcriber produced results on the same audio every time.
- Apple's docs describe the detector as a way to "gate transcription by the presence of
  voices, saving power otherwise used by attempting to transcribe". That reads as an
  internal gate for the transcriber, not a signal for apps to read.
- **The on-device path gets no results either.** On the iPhone, Microphone panel → VAD
  state only ever showed "No speech" or "Speech recognized". "Speech recognized" comes
  from the transcriber; the detector never reported "Speech detected". It didn't error
  either. Its result handling was removed (2026-10-24), but the module stays in the
  on-device analyzer, configured exactly as before (`reportResults: true`, sensitivity
  from settings), with its results drained unread. Its documented job is gating the
  transcriber internally. Apple doesn't document whether `reportResults: false` turns
  that off, so the flag wasn't changed.

## Capture findings that shape any future gate

These are field observations, not measurements:

- **Voice processing on, with Opus, is the expected Soniox setup.** It improves handling
  of David's accent, overall caption quality, and speaker diarization. With PCM, voice
  processing used to hurt diarization; that result doesn't carry over to Opus.
- **Opus bitrate is a tradeoff.** 24–32 kbps holds up better on marginal signal, but is
  much worse on David's accent. 50–80 kbps is noticeably better on the accent. Adaptive
  bitrate, dropping only when the connection struggles, is a possible separate feature.

## If this is picked up again

1. **Start with a loudness gate that tracks the noise floor, not an ML model.** With
   voice processing on, noise suppression makes real silence quiet, so a threshold set
   relative to the tracked noise floor is credible. It has almost no detection lag, so a
   pre-roll of about 200–300 ms should be enough. Telling a TV from a person doesn't
   matter when the goal is battery. Use a relative threshold, because voice processing's
   automatic gain control moves the absolute level around.
2. Run it in shadow mode first, reusing the removed tee, simulated gate and token audit.
   Measure two things: the quiet fraction of real sessions, which bounds the battery
   win, and the words that would be clipped.
3. Only consider Silero (via Core ML) if the loudness gate clips real speech. Its CPU
   cost is probably small next to running Apple's transcriber, but measure it.
4. Don't use a `SpeechTranscriber` (directly or via its result ranges) to drive the gate.
   Running on-device recognition to save radio power is probably a net loss.
5. Before shipping any real gate:
   - **Keepalive:** send `{"type":"keepalive"}` as a text frame after 8 s with no audio
     sent, and every 8 s after that. Soniox closes the stream after 20 s without audio.
     Key the timer on time since the last send, not on gate state. Keep `finish()` an
     empty *text* frame. Keepalive is worth having even without gating, for phone calls
     and stalled taps longer than 20 s.
   - **Stall watchdog:** `watchForStall` assumes Soniox answers about once a second
     while it's receiving audio. Only count a stall when audio was actually sent during
     the window, and make a failed 15 s ping count as connection loss.
     *Update (stream resume, #12):* on a resumable stream the app now sends Soniox's JSON
     ping every 4 s, and each pong reaches the source as a `.heartbeat` event. The stall
     timeout there is 8 s. So the watchdog stays fed during gated silence without
     depending on audio. Check that this still holds before adding a separate rule.
   - **Accounting:** track gated time separately from dropped-while-disconnected time.
     Keep the encoder continuous across gaps, so no `startStream()` per onset.
   - **Stream resume interplay:** keepalives count as client messages, so they go into
     `SonioxOutboundLog` and are resent on a resume like audio. That should work as is.
     Gated silence also keeps the log small.
   - **What to reuse from resume:** the pre-roll needs the same ordering fix as the resume
     replay in `SonioxRealtimeClient.resume(using:)`. While the backlog drains, new frames
     join the queue behind it (`isReplaying`, with the queue re-read on every pass), and
     live sending starts only once it's empty. The log's drop-oldest cap carries over too,
     switched from bytes to duration. The log itself isn't a ring buffer: it holds
     *encoded* wire messages, numbered and trimmed by pongs. The pre-roll has to hold raw
     frames ahead of the encoder, because Opus can't skip packets without breaking the
     Ogg page sequence.
6. **Always tell the tester which setting to enable.** The first week of shadow runs
   produced no data because the experiment toggle, off by default, was never turned on.
