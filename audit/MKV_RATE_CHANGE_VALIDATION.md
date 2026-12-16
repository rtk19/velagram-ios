# MKV rate-change latency follow-up

November 16, 2026.

## Changes

- `TitleSourcesView.swift`: make the scanner environment callback `@MainActor @Sendable`, including the helper accepting it. This fixes the non-Sendable `EnvironmentKey.defaultValue` warning without suppressing concurrency checking.
- `TelegramPlayerView.swift`: bound MKV VLC presentation caching to 150 ms for local files and 200 ms for HTTP, replacing the default 1-second local cache and explicit 3-second HTTP cache. Telegram's separate 16 MB byte prefetch remains unchanged. The VLC decoder, audio pitch processing and clock-master selection remain unchanged.
- Menu changes replacing temporary 2× send the newly selected rate once, without first queueing an unnecessary restore to the old base rate. The native AVPlayer branch retains its existing behavior.
- `TelegramPlayerSurfaces.swift`: accept rate settings while VLC is paused, skip redundant native rate commands, and configure the engine's timestamp/interpolation cadence to 100 ms. Visible elapsed labels remain coalesced to approximately 1 Hz.
- `PlayerSessionIntegrationTests.swift`: add local and loopback HTTP checks for hold, release, menu faster/normal, repeated hold, menu override during hold, and paused selection/resume.

No seeks/reopens are introduced to simulate a speed change. An experimental VLC low-delay flag did not consistently improve the measurements and is not included in the final code.

## Measurement

The test verifies the new media-clock slope in two consecutive sampling windows. It logs the timestamp-confirmation delay and estimates queued playback lag from media-time advancement:

`deltaMedia = oldRate * lag + newRate * (wallTime - lag)`

This separates queued-rate lag from late clock reporting: VLC can extrapolate an older rate until its next audio-master timestamp arrives, then correct its exposed time. The timing estimate uses the newly verified slope and accumulated media advancement, rather than a requested-rate property or acknowledgement. Small negative estimates within 250 ms of clock quantization are treated as zero latency. The acceptance bound is one second of estimated media lag.

This is a clock-based estimate, not a microphone or high-speed-camera measurement of the first audible/visible change. Both the estimate and raw confirmation delay are printed in test results.

Relevant upstream API/source references: [VLCKit player API](https://videolan.videolan.me/VLCKit/interface_v_l_c_media_player.html), [VLCKit clock interpolation](https://github.com/videolan/vlckit/blob/master/Sources/Playback/VLCMediaPlayer.m), [VLC input/presentation clock buffering](https://github.com/videolan/vlc/blob/master/src/input/es_out.c).

## Baseline

Before the buffering changes, the new test reproduced delayed transitions on the iPhone Simulator. Clock confirmation took:

| Action | Local | HTTP |
| --- | --- | --- |
| Hold to 2× | 1.926 s | 3.955 s |
| Release to normal | 2.026 s | 4.052 s |
| Menu faster | 1.926 s | 3.950 s |
| Menu normal | 2.124 s | 3.972 s |

Artifact: `build/MKVRateLatencyBaseline.xcresult`. These are raw confirmation times, not the advancement-based onset estimate used below; they must not be used to claim an exact percentage improvement in audible/visible response.

## Final verification

- **Simulator:** all **323 tests in 37 suites passed**, 130.115 seconds, `build/MKVRateFinalRegression.xcresult`. Includes the scanner callback build, native playback regressions, and local/HTTP rate checks. No compiler warnings in the final optimized phone build.
- **Physical iPhone 14 Pro Max:** **five focused Release tests passed**, 47.903 seconds, `build/MKVRatePhoneAccepted.xcresult`. Includes all 14 rate transitions, ten open/close cycles, native AVPlayer speed restoration, MKV seeking/timing/Hebrew subtitles/PiP clock bridge, and 1080p H.264/AC-3 local/HTTP playback.
- Phone build: `Release`, `-O`, `ENABLE_TESTABILITY=YES`, incremental Swift compilation (`SWIFT_COMPILATION_MODE=singlefile`). The pinned native VLCKit binary and codecs were not changed. The tested build is installed on the phone.

Physical rate-transition estimates:

| Action | Local media lag | Loopback HTTP media lag |
| --- | --- | --- |
| Hold to 2× | 0.503 s | 0.704 s |
| Release to normal | 0.583 s | 0.653 s |
| Menu faster | 0.712 s | 0.582 s |
| Menu normal | 0.569 s | 0.575 s |
| Hold again | 0.536 s | 0.561 s |
| Menu selection during hold | 0.653 s | 0.681 s |
| Paused selection/resume | 0.006 s | Within clock quantization of zero |

All estimates passed the one-second bound. Raw timestamp-confirmation delays are also retained in the result bundle; they can exceed the advancement-based lag because of VLC's clock refresh. These are backend tests calling the same session methods used by the hold/menu UI, using real native decoding and UIView drawables. They do not measure a camera-recorded first visible/audible response or validate every real-world MKV codec/network condition.

A first 400 ms HTTP candidate missed the bound in two phone menu cases (1.030 and 1.011 seconds), so the HTTP presentation queue was reduced to 200 ms and the unchanged acceptance limit was rerun. A subsequent attempt was invalidated by an active call/audio interruption and iOS audio-session activation failures. After the user stopped that audio/call, the final focused run above passed. A transient Xcode device-discovery failure was resolved before the successful run.

Reproduce the focused physical check using the final built products:

```sh
xcodebuild test-without-building -project Velagram.xcodeproj -scheme Velagram \
  -configuration Release -destination 'platform=iOS,id=DEVICE_UDID' \
  -derivedDataPath build/MKVDevice \
  '-only-testing:VelagramTests/PlayerSessionIntegrationTests/matroskaRateTransitionsTakeEffectPromptly(streamed:)' \
  '-only-testing:VelagramTests/PlayerSessionIntegrationTests/tenOpenCloseCyclesRetireDecodersAndIgnoreLateCallbacks()' \
  '-only-testing:VelagramTests/PlayerSessionIntegrationTests/nativeEnginePlaysWithSystemTracksAndRestoresTemporarySpeed()' \
  '-only-testing:VelagramTests/PlayerSessionIntegrationTests/matroskaUsesOneClockAndExposesTracksTimingAndPiPBridge()' \
  '-only-testing:VelagramTests/PlayerSessionIntegrationTests/fullHDAC3SurroundUsesDefaultVLCClock(streamed:)' \
  -parallel-testing-enabled NO
```

## Remaining checks

Confirm uninterrupted playback/audio sync with the user's demanding HEVC/10-bit sources and poor-network uncached streams. The smaller presentation buffer prioritizes rate responsiveness; those conditions can still cause rebuffering. The earlier performance-overhaul report remains the source for broader UI/profile acceptance gaps and pre-existing baseline UI failures.

## Validated source fingerprints

SHA-256 after final verification:

- `Velagram/Features/TitleSourcesView.swift`: `7e0c144d25e5b056a6deba9f427ac3c6dd1b5832e5fc641dfeb5bb762aec1de8`
- `Velagram/Telegram/TelegramPlayerSurfaces.swift`: `be199e9e398e0c91bf078206d9d6a1940703e1d46244614009e61286db4d6c36`
- `Velagram/Telegram/TelegramPlayerView.swift`: `75052a1e665e24e4302a96ed0611e39517f0b6777654500b0ba312e3cddd155f`
- `VelagramTests/PlayerSessionIntegrationTests.swift`: `8f504f3e0433103ef53c1f722682a798d59c1a608a0407523964271624f86fb5`
