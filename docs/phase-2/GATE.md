# Phase 2 Step 0 Gate — AetherEngine inside the sandboxed, hardened app

**Date:** 2026-12-25
**Result:** PASS on build, launch, first frame, ≥10 s playback, framework
embedding/signing, library validation and sandbox — **with one deviation from
the plan's stated expectation:** the engine's loopback HLS listener is bound to
`0.0.0.0` (all interfaces), not `127.0.0.1` only. See "Listener scope" below.

## What was added

- `project.yml`: SPM package `AetherEngine` (`https://github.com/superuser404notfound/AetherEngine`, `from: "7.86.0"`),
  target dependency product `AetherEngine`.
  Resolved pins (recorded in `Amberclad.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`):
  AetherEngine 7.86.0, FFmpegBuild 4.2.2, LibDovi 2.2.0, SMBClient 0.3.1.
- `Amberclad/Playback/PlaybackHost.swift`: the single `@MainActor` owner of one
  `AetherEngine`, one persistent `AetherPlayerView` (`engine.bind(view:)` once),
  and one `PictureInPictureSession(engine:)`. Sets
  `nativeAudioSessionActivationEnabled = true`,
  `ownsVideoNowPlayingSession/Commands = true`, `ownsSoftwareNowPlaying = true`
  before the first `load`. Bridges engine publishers to `AsyncStream<PlaybackEvent>`.
- `Amberclad/Playback/PlaybackGate.swift` (`#if DEBUG` only): `AMBERCLAD_PLAYBACK_GATE=1`
  (or a ratingKey) loads the item's original part through the real
  `PlaybackHost` at position 0, plays 12 s, logs, stops with final teardown,
  quits. No timeline/scrobble reports are sent and it starts at 0 and stops at
  ~12 s, far below the server's 95 % threshold — **no watch-state writes**.

## Command / reproduction

```sh
xcodegen generate
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad -configuration Debug \
  -destination 'platform=macOS,arch=arm64' build
open -n <DerivedData>/Build/Products/Debug/Amberclad.app \
  --env AMBERCLAD_PLAYBACK_GATE=1 \
  --stdout <tmp>/amberclad-stdout.log --stderr <tmp>/amberclad-stderr.log
# while playing (~t+7 s):
lsof -iTCP -sTCP:LISTEN -P -n | grep Amberclad
```

## Evidence

Full stdout log: `docs/phase-2/gate-evidence/step0-gate-stdout.log` (stderr empty).

| Check | Result | Evidence |
| --- | --- | --- |
| Build | **PASS** — `** BUILD SUCCEEDED **`, no warnings in app sources | `xcodebuild … build` (2026-12-25 17:28) |
| Signature / hardened runtime | **PASS** — `Authority=Apple Development: <redacted-apple-id> (<redacted-cn>)`, `TeamIdentifier=<redacted-team-id>`, `flags=0x10000(runtime)` | `codesign -dv --verbose=2 Amberclad.app` |
| Entitlements | **PASS** — unchanged: `app-sandbox`, `network.client`, `network.server`, `get-task-allow` (Debug). **No `disable-library-validation` added.** | `codesign -d --entitlements - Amberclad.app` |
| Sandboxed launch | **PASS** — `GATE start ratingKey=20082 sandboxed=true`; restore + probe + home loaded | gate log lines 1–5 |
| Engine + view + PiP constructed | **PASS** — `PictureInPictureSession` created, `$isPossible` went `true` | `GATE event pipPossible=true` |
| Load + first frame | **PASS** — load returned in 1011 ms; `firstFrameReady=true` ~1 s after start | `GATE load returned in 1011ms duration=7171.3`, `GATE event firstFrameReady=true` |
| ≥10 s playback | **PASS** — playhead 11.71 s at t=12.0 s, ticks monotonic 1.71 → 11.71 | `GATE tick 1…6`, `GATE sample final playhead=11.71` |
| Engine facts | **PASS** — `format=hdr10 route=loopback delivery=streamCopy audioTracks=2 startup=1.00 awaitingDisplay=false error=none` | `GATE sample final` |
| Teardown | **PASS** — `stop(resetDisplayCriteria: true, finalTeardown: true)` → state idle, route none, firstFrame false | gate log lines after final sample; `GATE PASS` |
| Embedded frameworks | **PASS** — `Amberclad.app/Contents/Frameworks/` carries 9 `AetherLib*.framework` (avcodec, avformat, avutil, swresample, swscale, dav1d, avfilter, zimg, zvbi); each `Authority=Apple Development …`, `TeamIdentifier=<redacted-team-id>`, `flags=0x10000(runtime)` | `codesign -dv` per framework; embedded automatically by Xcode's SPM integration — **no re-signing needed** |
| Library validation | **PASS** — frameworks are stamped with our own team identity; engine ran 12 s through `AetherLibav*` with no `Library Validation` / `code signature` fault | no unified-log faults; playback evidence above |
| Sandbox denials | **PASS** — `log show --last 4m --predicate '(process == "Amberclad") AND (sandbox/deny/validation…)'` returned nothing | 0 lines |
| Listener scope | **DEVIATION** — `lsof` showed `Amberclad … TCP *:51652 (LISTEN)` during playback (and the same wildcard bind on the `AetherLib*` engine path) | see below |

### Listener scope (deviation from the plan's "loopback only")

`lsof -iTCP -sTCP:LISTEN -P -n` during playback:

```
Amberclad 83211 <redacted-user>  8u  IPv4 0x… 0t0  TCP *:51652 (LISTEN)
```

Source inspection of the resolved checkout
(`.build/checkouts/AetherEngine/Sources/AetherEngine/Network/HLSLocalServer.swift`):
`bindAndListen` sets `sin_addr = inet_addr("0.0.0.0")` (comment at line ~320:
"binds 0.0.0.0 so an AirPlay receiver can reach it over the LAN (#86)"). The
server protects itself with a per-session 128-bit random `pathToken` path prefix
and caps non-loopback peers at `maxNonLoopbackConnections = 24`; every endpoint
lives under the token prefix. This is **engine behaviour, not a sandbox
entitlement widening** — the app's entitlements are unchanged — but it does mean
the plan's literal "listening on loopback only" check is **not met**: the port
accepts TCP connections from the LAN (authenticated by an unguessable path
token) rather than binding 127.0.0.1. Flagged for the human; the app cannot
change this without patching AetherEngine (LGPL source obligations) or waiting
for upstream to bind loopback until AirPlay engages.

**Human decision (2026-12-25):** accepted as engine behaviour for Phase 2 — do
not patch or fork AetherEngine. Mitigations relied on: random 128-bit path
token on every endpoint, non-loopback peer cap (24 connections), ephemeral
port. SMOKE §11 verifies token-less paths are rejected and the listener closes
on stop; `PLAYBACK-INCREMENT.md` carries the Phase 3 follow-up (engine option /
upstream change to bind loopback unless AirPlay is in use).

## Watch-state hygiene

The gate sends no `/:/timeline`, `/:/scrobble` or `/:/unscrobble` requests
(no sync code is wired into the gate), starts at position 0 and stops at
~11.7 s of a 7171 s item. No server watch-state write occurred.

## Update 2026-12-25 (post-increment): artwork regression step

After the first live playback attempt crashed in `MPMediaItemArtwork`'s
cross-queue request handler (see `PLAYBACK-INCREMENT.md` §7), the gate was
extended to push Now Playing info **with decoded artwork** through
`host.setNowPlayingInfo(NowPlayingMetadata.make(...))` before the bounded run —
the exact path the original gate missed. Re-run after the fix:
`GATE nowplaying artwork pushed bytes=17564`, 12 s playback, `GATE PASS`,
clean exit, no trap. Evidence: `gate-evidence/gate-artwork-stdout.log`.

The gate now runs **two sequential sessions** (regression for the
`AsyncStream` single-consumer defect: the second session must still receive
engine events after the first stops) and probes the Now Playing artwork decode
off-main. Latest run: `GATE PASS … artworkProbe=true secondSession=true`
(`gate-evidence/gate-c1fix-2session-stdout.log`).
