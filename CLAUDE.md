# Larmindon (Swift)

SwiftUI-native live captioning app for **macOS and iOS 26+ only** — never targets any
earlier OS version. Uses Apple's built-in **SpeechAnalyzer / SpeechTranscriber** APIs for
on-device transcription. (Native rewrite of an earlier captioning app.)

## Source control: git

This repo uses **plain git**. There is no `.jj` directory, so `jj` commands will fail
here.

**Checkpoint every turn** — after making changes, `git add` the relevant paths and
`git commit`. Don't wait to be asked. Prefer many small checkpoints over one large one:
builds get tested on real hardware, so being able to roll back one bad change without
losing the good ones matters.

## Tooling: use `rtk`

Prefer **`rtk`** (Rust Token Killer) as a proxy for shell tool calls to save tokens — e.g.
`rtk grep`, `rtk git ...`. The Claude Code hook rewrites most commands transparently, but
reach for it deliberately on grep/search/git/build output where filtering helps.

## Plans and briefs

Plan, brief, and worklist documents (`.md` and `.html`) live in `plans/`, not the project
root. Links from them to code use `../`.

## Build & test

Use `./scripts/check.sh` for the full local gate: pinned-tool preflight, lint,
check-runner regression tests, Tuist generation, macOS unit tests (Debug and Release),
iOS unit tests, and
unsigned app/widget builds. `lint`, `format`, `test`, and `build` select focused subsets.
See README for explicit setup and `scripts/checks-toolchain.json` for tool pins.
Do not regenerate `.swiftlint-baseline.json` to hide new violations. Length
metrics are advisory; CI is deferred. `all`/`lint`/`format` check formatting using
the active Xcode's `swift-format` and `.swift-format` without changing files. Xcode
is pinned only to its major version because it auto-updates from the App Store; a
point update can shift `swift-format` results, so suspect that first when untouched
code starts failing format checks.
Keep broad formatting sweeps in separate checkpoints. Test/build commands treat
Swift compiler warnings as errors while retaining Swift 6 language checking.

Tuist-generated project (`Project.swift` → `Larmindon.xcworkspace`). Schemes/targets:

- `LarmindonKit` — framework with all the real code (`Sources/Core`, `SpeechPipeline`,
  `AudioRouting`, `UI`, `Debug`). Both apps depend on it.
- `Larmindon` — iOS app (`Sources/App/**`). **This scheme has no macOS destination.**
- `Larmindon-macOS` — macOS app (same `Sources/App/**`).
- `CoreTests` — unit tests (`Tests/CoreTests/**`).
- `LarmindonTestHost` — blank iOS app supplying a window scene for layout tests;
  it has no capture/diagnostics startup and is not a shipped app dependency.

Compile-check (iOS sim):
```
xcodebuild -workspace Larmindon.xcworkspace -scheme Larmindon \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' build
```
For macOS use `-scheme Larmindon-macOS`. If `Project.swift` changes, regenerate with `tuist generate`.

## Testing constraints

- **SpeechAnalyzer does not work in the iOS Simulator.** It must run on a physical device.
  The iOS Simulator build only confirms the code *compiles*, not that transcription works.
- The user runs **on-device builds from Xcode** for live functional testing. Don't attempt to
  verify transcription/audio behavior yourself — leave that to the user and just report what
  compiles.

## Architecture notes

- **Settings** persist via SwiftUI `@AppStorage` (UserDefaults). Every key and default lives
  beside its type in `Sources/Core/UserPreferences.swift` (appearance in
  `ThemePreferences.swift` beside it); views use those constants, never string literals.
- **Session settings take effect at Start**, not live. `LarmindonRootView` calls
  `session.startIfIdle(kind:settings: .load())`; `SessionSettings`
  (`Sources/Core/SessionSettings.swift`) reads one snapshot from UserDefaults, grouped as
  provider, capture, per-provider, and caption settings. Changing one mid-session requires
  Stop → Start. To add a setting: key and default in `UserPreferences.swift`, a field in the
  right `SessionSettings` group plus its line in `load(from:)`, the Settings control, and a
  `SessionSettingsTests` case. The nine-argument `start(...)` is a compatibility adapter.
- **Providers** are the cases of `TranscriptionMode` (`appleSpeech`, `soniox`; stored raw
  values `onDevice`/`server` must never change). Code outside the enum asks its capability
  properties (`consumesSessionAudio`, `reportsResultsDuringSilence`, `requiresCredential`,
  `credentialAccount`) and never compares cases.
- **One capture path.** Every provider takes audio from `AudioCaptureSession` (created in
  `CaptionSession.startWithSessionCapture`) through `SessionAudioTranscriptionSource`; no
  source opens the microphone. Each provider's `levelMeter` picks what the meter colour
  means. Apple's `SpeechDetector` still gates its own transcriber, but cannot serve as a
  shared VAD stage (see `plans/vad-gating-plan.md`).
- `CaptionSession` (`@MainActor @Observable`) owns the active `TranscriptionSource`
  (`live` = `LiveSpeechAnalyzerTranscriptionSource` or `SonioxTranscriptionSource`,
  `fake` = `FakeTranscriptionSource`), the `CaptionStore`, and the `AudioRouteManager`.

### macOS audio capture — don't undo these

Selecting an input **inside the app**, without touching macOS system audio settings, is a
core feature. These constraints were established by debugging real failures; each has a
diagnostic signature in `larmindon-diagnostics-*` bundles.

- **AVAudioEngine is only used for the system default input.** Every other device is read
  directly through a Core Audio IOProc (`SharedMacOSAudioDeviceCapture`), routed by
  `MacOSAudioCaptureStrategy.forDevice`.
  Setting `kAudioOutputUnitProperty_CurrentDevice` on the input node returns `noErr` but
  does **not** re-plumb the node — it keeps the previous device's format, so the tap
  installs at the wrong rate and `engine.start()` fails with
  `kAudioUnitErr_FormatNotSupported` (-10868).
- **Voice processing is never enabled on macOS.** It spans input and output as one duplex
  unit built across whatever the default input and default output are. Those are separate
  devices with independent sample rates, and a mismatch fails engine start with
  `kAudioUnitErr_FailedInitialization` (-10875). It also creates an aggregate device,
  which changes the Core Audio device list, which used to retrigger capture and loop. iOS
  applies the same processing through the audio session category/mode instead and is
  unaffected — keep the preference iOS-only.
- **Install taps with a `nil` format.** A format disagreeing with the bus makes
  `installTap` raise an Objective-C exception that Swift cannot catch, taking the app down.
  Buffer conversion downstream is format-agnostic and handles whatever arrives.
- **Don't restart capture on every device-list change.** `CaptionSession` tracks
  `activeInputDeviceID` and only restarts when the captured device actually changed
  identity, which is what happens on unplug/reconnect.

### Soniox shutdown

Ending a session cleanly means sending an empty WebSocket **text** frame (`client.finish()`),
then
waiting for the server to flush remaining tokens, send `finished: true`, and close. That
takes a couple of seconds. Don't make it an empty *binary* frame: Soniox's docs say either
works, but the server treats zero-length binary as an empty audio chunk, never sends
`finished`, and every stop times out. `SonioxTranscriptionSource.stop()` is re-entrancy-safe on
purpose: a second stop arriving mid-finish would fall through to `cancel()` and discard
those final tokens. `CaptionSession.stopActive` also clears user-visible state *before*
awaiting teardown, so Stop registers on the first press.

### Soniox stream resume

Streams start with `enable_reconnect`. A dropped connection first tries to rejoin the same
stream (`SonioxRealtimeClient.resume(using:)`) for Soniox's 20 s idle window, replaying
whatever the server never acknowledged, then falls back to a fresh stream. Close codes
matter: **1000 ends the stream** server-side, anything else leaves it waiting (and billed)
for a reconnect. So abandoning a dropped socket uses 1001, and every deliberate
`cancel()` uses 1000. Resume is only for drops: Stop never rejoins, and each Start is a
new stream.

Speaker numbers are per stream, so lines carry a speaker *scope* (`SpeakerKey`) and
names are keyed by it. `CaptionStore.beginSpeakerScope()` runs on every source start
and on `.speakerNumberingRestarted`, which the source sends when a fresh stream
replaces a dropped one. A successful resume keeps the stream, so it sends none.
