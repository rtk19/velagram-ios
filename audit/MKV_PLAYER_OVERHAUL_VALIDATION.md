# MKV player overhaul — implementation and validation

Date: November 16, 2026. Validated implementation: `4bfdc8734f4f0b64f0b05646cdde8943cf6f01cd` plus the player-overhaul changes captured in `build/MKVPlayerOverhaulValidated.xcarchive`. The PRD's older baseline is not the checkout used for this implementation.

**Status: implemented; fixture tests passed on Simulator and a physical iPhone; full release acceptance is pending.** Automated fixture results are not measurements of visible-frame touch latency, frame time, battery use, memory retention, or post-close CPU.

Subsequent scanner-concurrency and MKV rate-latency work is recorded in [MKV_RATE_CHANGE_VALIDATION.md](MKV_RATE_CHANGE_VALIDATION.md), including the newer 323-test regression and focused physical-phone results.

## Validation scope

After the recorded builds/tests, this shared checkout received concurrent source-selection/download changes in `TitleSourcesView.swift`, `TelegramDownloads.swift`, `VelagramApp.swift`, and overlapping edits in `LibraryStore.swift`, `Views.swift` and `TelegramPlayerView.swift`. Those later changes are not covered by the 321-unit / 14-device results below. The archived build is the validated reference; the combined current checkout needs verification after concurrent work settles. That work was left untouched.

## Changes

| File | Change |
| --- | --- |
| `Velagram/Telegram/PlayerGestures.swift` | Deliver the first tap synchronously. Resolve a nearby second tap as the double-tap action without a second overlay toggle or a recognizer failure timeout. Preserve the native recognizer path, hold, pinch and touch exclusions. Add interaction signposts. |
| `Velagram/Telegram/TelegramPlayerSurfaces.swift` | Separate native engine ownership into `PlayerEngineAdapter`; serialize VLC retirement and replacement across sessions; retain the drawable until VLC reaches a terminal state. Move blocking stop off-main and yield for queued VLC state changes. Serialize audio-session activation/deactivation in an actor with owner tokens. |
| `Velagram/Telegram/TelegramPlayerView.swift` | Add lifecycle/generation guards and awaitable, idempotent close; route next-item/catch-up switches through retirement. Introduce `PlayerUIState` with equality-checked transitions, separate raw clock from observed elapsed labels, extract the timeline view, index overlapping captions, publish captions only on changes, throttle track queries, and gate detailed statistics. Checkpoint every 15 seconds (configurable 10–20), on pause/seek/background/end/close. Measure media advancement independently from requested and acknowledged speed; settle after transitions and exclude buffering, pauses and seeks. Reconcile late pause acknowledgements with the latest resume intent. |
| `Velagram/Core/LibraryStore.swift` | Ordered immutable progress, watched-episode and source-history snapshots encode and write atomically off-main, preserving existing filenames and ISO-8601 dates. Expose an async durability barrier. Backup export/import waits for pending progress. |
| `Velagram/Services/VelagramStore.swift` | Playback saves only the existing profile progress document, without broad `persist()`. Preserve profile separation with captured keys and in-memory snapshots; discard cached snapshots on backup restore. |
| `Velagram/Features/Views.swift` | Await backup export/import durability without blocking the UI. |
| `Velagram/Telegram/PlaybackDiagnostics.swift` | Retain lightweight transfer counters while disabling trace directory creation and per-event JSON writes unless recording is explicitly enabled. |
| `Velagram/Telegram/GoogleCastPlayback.swift` | Use a 15-second checkpoint cadence and capture final remote progress on Cast session end. Retain the progress client on its owning actor. |
| `VelagramTests/TelegramPlaybackTests.swift` | Add synchronous tap/double-tap, media-clock speed, false rate-acknowledgement, overlapping Hebrew caption, and ordered persistence round-trip tests. Coordinate legacy bridge-test cleanup. |
| `VelagramTests/PlayerSessionIntegrationTests.swift` | Measure 1×/1.25×/1.5×/2× using real VLC playback over local and loopback Telegram HTTP sources; test ten open/close cycles, late callbacks, cancellation before start, and nonblocking dismissal. |
| `VelagramTests/PlaybackProgressTests.swift`, `VelagramTests/ScannerAndPlayerTests.swift`, `VelagramTests/SubtitlePipelineTests.swift` | Await the asynchronous durability contract before reopening stores or exporting/importing backups. |
| `VelagramUITests/VelagramUITests.swift` | Account for the immediate first-tap overlay response, correct the current Live TV title expectation, and use a 90-second native interaction fixture instead of a four-second clip for longer control/gesture checks. |
| `VelagramUITests/Fixtures/NativeInteraction.mp4`, `Velagram.xcodeproj/project.pbxproj` | Add and register a compact H.264/AAC/mov_text UI-only fixture. Existing unit-test media is unchanged. |

The VLC binary, decoder selection, Telegram byte-range transport and persisted schemas remain unchanged. The existing glass appearance remains pending device frame-time A/B testing.

## Before/after code-level behavior

These are inspected scheduling changes, not Instruments measurements.

| Work | Before | After |
| --- | --- | --- |
| Ordinary overlay tap | Must wait for double-tap recognizer failure | First tap invokes the action immediately; second tap resolves the double action |
| Player progress checkpoint | Every playback-second transition, including broad profile persistence | Progress-only snapshot every 15 monotonic seconds plus lifecycle checkpoints |
| Progress encoding / atomic writes | On main actor | Ordered detached worker tasks |
| Elapsed labels | Share 5 Hz session position changes | Separate observed clock, approximately 1 Hz; raw clock stays unobserved |
| Caption lookup | Filter all earlier cues at every tick | Cached interval tree; publish only a changed displayed string |
| Detailed VLC statistics / JSON trace | Every second in production | Opt-in recording; lightweight counters remain available |
| Engine stop | Fire-and-forget stop with independently launched next sessions | Serialized stop, terminal-state wait, drawable detach, then replacement |
| Speed assertion | Requested/reported rate | Media-time delta divided by monotonic wall-time delta over a six-second stable window |

## Automated evidence

- **Final iPhone Simulator regression: 321 unit tests in 37 suites passed**, 114.722 seconds, followed by the MKV controls/gestures UI test passing in 23.381 seconds: `build/MKVVerifiedFinal.xcresult`. Covers real VLC local/HTTP playback, speed, seeking, subtitles/Hebrew, native AVPlayer, progress migration/durability, cancellation, ten sequential closes, and dismissal during a queued source switch. Existing opt-in live-service/device tests remain conditional.
- **iPad Simulator unit regression: 321 tests in 37 suites passed**, 115.840 seconds, `build/MKVCoalescedRegression.xcresult`; a later run including the drawable handoff also passed all 321 units in 110.844 seconds, `build/MKVCompletedRegression.xcresult`. The latter bundle's separate iPad UI test failed at the subtitle-menu step, as detailed below.
- **Physical iPhone 14 Pro Max, iOS 27.0.1, Release: 14 tests in two suites passed**, 112.862 seconds, `build/MKVPhysicalReadyTests.xcresult`. All eight real VLC speed cases passed. Ten open/close cycles passed the synchronous dismissal <100 ms and awaited retirement <3 seconds assertions; retired drawables detached and late callbacks did not resume playback. These are fixture tests using UIView drawables, not full screen-level touch/frame or memory benchmarks.
- **Unsigned Release archive succeeded:** `build/MKVPlayerOverhaulValidated.xcarchive`. No compiler warnings in the final archive invocation. This is a local archive, not a signed/distributed release. The physical test application was signed and installed by Xcode's test action.
- **Physical profiling did not succeed.** `xctrace list devices` lists the iPhone under “Devices Offline,” although CoreDevice/Xcode can run tests. Time Profiler attachment by both process ID and application name failed with “Cannot find process.” No usable physical trace, main-thread stack capture, before/after CPU comparison, visible-frame latency percentiles, or retained-memory curve is claimed.
- Initial device runs failed before decoding with “Session activation failed.” After the user kept the phone awake and in the foreground, the complete physical suite passed. A method-filtered invocation executed only five pure tests; its successful status is not playback evidence. Release test invocation uses `ENABLE_TESTABILITY=YES` for `@testable import`, without changing shipping build settings.

### UI failures and baseline comparison

The initial full UI run executed **19 tests: 13 passed, five failed, one skipped**, with 14 failed assertions: `build/MKVAllUITests.xcresult`. After correcting the stale “Live television” expectation to “Live TV” and using longer native media, Live navigation and MKV controls passed in the five-target follow-up. Three native/live-control tests still failed.

A separate build of unchanged production sources at `4bfdc8734f4f0b64f0b05646cdde8943cf6f01cd`, using the same updated test code and 90-second native fixture, reproduced all three failures on the same iPhone Simulator: `build/MKVUIBaselineVerified.xcresult`.

| UI check | Changed build | Unchanged production baseline |
| --- | --- | --- |
| Live channel swipe / focused EPG | Fails to find the expected channel/EPG controls after gestures | Same failure |
| Direct-native control visibility | Controls do not meet the test's auto-hide expectation | Same failure |
| Telegram-native settings visibility | Auto-hide / reveal expectations fail | Same failure |
| iPad MKV subtitle menu | “Find or import subtitles…” not found after opening the menu | Same failure in `build/MKVBaselineiPadControls.xcresult` |

These are pre-existing UI acceptance gaps under this test setup, not passing checks. Catalog source-picker setup also failed before playback because no “View Details” card appeared; that test was not included in the baseline comparison. Physical UI parity still needs manual verification.

### Measured physical playback speed

Release, iPhone 14 Pro Max, bundled H.264 fixture. HTTP uses the real Telegram byte-range server with a cached fixture and fixture transport over loopback; this is not an uncached Telegram-network benchmark.

| Requested | Local measured | Loopback Telegram HTTP measured |
| --- | --- | --- |
| 1× | 0.978× | 0.982× |
| 1.25× | 1.227× | 1.286× |
| 1.5× | 1.474× | 1.465× |
| 2× | 1.945× | 1.961× |

All eight are within ±10%, using media-time advancement over a six-second stable monotonic-clock window. Initial settling, pauses, seeks and actual playback stalls discard measurement windows; read-ahead fill notifications alone do not discard a window while the media clock continues advancing. The fixture results do not establish HEVC/10-bit/4K performance, uncached network behavior, subjective audio quality, or UI frame time. Existing 1080p H.264/AC-3 local and loopback playback regressions also passed on the phone.

The longer native UI fixture is generated solely from the existing bundled fixture:

```sh
ffmpeg -stream_loop -1 -i VelagramTests/Fixtures/TelegramNativePlayback.mp4 \
  -t 90 -map 0 -vf scale=160:-2 -r 10 -c:v libx264 -preset veryfast -crf 40 \
  -c:a aac -b:a 8k -ar 16000 -ac 1 -c:s mov_text -movflags +faststart \
  VelagramUITests/Fixtures/NativeInteraction.mp4
```

## Reproduction

Full Simulator units, using an available Simulator identifier:

```sh
xcodebuild test -project Velagram.xcodeproj -scheme Velagram \
  -configuration Debug -destination 'platform=iOS Simulator,id=SIMULATOR_UDID' \
  -derivedDataPath build/MKVOverhaul -skip-testing:VelagramUITests CODE_SIGNING_ALLOWED=NO
```

Physical Release player tests (select whole Swift Testing suites to avoid silently matching zero parameterized methods):

```sh
xcodebuild test -project Velagram.xcodeproj -scheme Velagram \
  -configuration Release ENABLE_TESTABILITY=YES \
  -destination 'platform=iOS,id=DEVICE_UDID' \
  -derivedDataPath build/MKVDevice \
  -only-testing:VelagramTests/PlayerOverhaulUnitTests \
  -only-testing:VelagramTests/PlayerSessionIntegrationTests
```

Detailed playback diagnostics are off by default. Enable the `player.diagnosticsEnabled` UserDefaults boolean before creating a session (for example with Xcode launch arguments `-player.diagnosticsEnabled YES`), reproduce, then export the playback trace. Signposts use subsystem `com.refael.Velagram`, category `PlayerInteraction`.

## Remaining physical acceptance checklist

No before/after Instruments captures were collected. A1/A2 and the CPU/memory portions of A5 remain unaccepted; A7 is incomplete. Physical fixture speed and bounded-close assertions passed, but do not replace the remaining measurements. Restore Instruments connectivity, then:

1. Install a signed Release build on the complainant's phone and a physical iPad. Record OS, device, battery/thermal conditions, fixture codec and resolution. Populate realistic IPTV/EPG data.
2. Capture the original baseline and changed build with Time Profiler, SwiftUI view-body/property analysis, Animation Hitches/Core Animation, and Allocations/Leaks. Save traces with matching workloads. Collect main-thread stacks; verify no progress JSON encoding/writing or EPG serialization in touch/render paths.
3. Measure at least 50 first-tap-to-visible-frame samples: p95 ≤100 ms, p99 ≤200 ms. Signposts identify handler dispatch; a handler signpost alone is not a visible-frame measurement. Repeat 30 overlay animation cycles and report p95 frame time. Compare glass with a plain translucent background under the same conditions.
4. Run local, cached Telegram, uncached Telegram byte-range, direct HTTP MKV and MP4 control sources. Cover H.264/AC-3, HEVC/10-bit and a demanding/4K fixture when appropriate. Measure all four speeds, including paused selection, resume, seek, hold-to-2× and release. Check pitch, audio sync and truthful limitation reporting under sustained overload.
5. Verify embedded/imported SRT/VTT/ASS, Hebrew/RTL and subtitle/audio delays; scrub, zoom, lock/unlock, rotation, VoiceOver, AirPlay, PiP, Cast and next-episode handoff.
6. Repeat ten opens/closes and rapid source switches. Record that dismissal is immediate, decoder/network activity ends within three seconds, CPU returns toward baseline and retained player memory does not grow monotonically. Inspect local HTTP tasks and download leases; retain intentional background downloads.
7. Exercise poor network, simultaneous downloads, background/foreground, phone/Bluetooth interruptions, close while opening/seeking, and resuming the populated library. Verify progress survives normal close/background and that prior saved data and downloaded files remain available.

Engine comparison remains conditional on failures demonstrated after these fixes; no dependency/version change or alternate decoder was introduced without benchmarks.
