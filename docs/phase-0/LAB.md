# Phase 0 Lab Log

## Test server (confirmed by user, probed 2026-12-24 20:45 EST)

| Field | Value |
| --- | --- |
| Address | `<test-server>:32400` |
| Reachability | Ping 4.5 ms; LAN HTTP works |
| Plex Web | `http://<test-server>:32400/web` → 302 `/web/index.html` |
| Identity (`GET /identity`) | HTTP 200; `apiVersion="1.2.5"`, `claimed="1"`, `version="1.43.6.0-redacted"`, `machineIdentifier="<redacted-machine-id>"` |
| JSON negotiation | `Accept: application/json` on `/identity` → HTTP 200, `application/json` |
| Root `/` without token | HTTP 401 HTML (expected; server is claimed) |
| Direct-IP HTTPS | TLS certificate name mismatch (`<test-server>` not in cert); do not use direct-IP HTTPS. Use `plex.direct` HTTPS from resources or LAN HTTP. |
| Plex Pass | **Verified live:** account roles include `plexpass`; server root `myPlexSubscription=true`; owner features include `pass`, `sync`, `download_certificates` |
| Account auth | **Verified live:** Ed25519 JWT PIN flow completed; 7-day account JWT stored owner-only at `~/.local/share/amberclad-probe/state.json` (0600) |

Local host: MacBook Pro (Apple silicon), macOS 27.3 (26C62), Liquid Retina XDR built-in, Xcode 27.3, XcodeGen 2.49.1, FFmpeg 9.1, Homebrew mpv 0.42.0 / libplacebo 7.387.0. Workspace: local checkout of this repository.

## Phase 0a progress (updated after authorization)

### Auth / discovery — verified live

- **JWT PIN flow works end-to-end** with `amberprobe login`: Ed25519 JWK registered at `POST https://clients.plex.tv/api/v2/pins`, browser auth, poll with `deviceJWT`, returned 7-day JWT stored owner-only (not printed). Account `id=<redacted-account-id>`, title `Owner`, roles include **`plexpass`**, `homeAdmin=true`. Probe state: `~/.local/share/amberclad-probe/state.json` (0600), probe client `<redacted-client-id>`.
- **Resources** (`GET https://clients.plex.tv/api/v2/resources?...`): 1 server, `owned=true`, machine `<redacted-machine-id>`, name `Server`, per-server `accessToken` returned. Connections: 3 local HTTPS `plex.direct` (<redacted-address>, <test-server>, <redacted-address>), 1 remote direct HTTPS (`<redacted-address>...:<redacted-port>`, timed out from LAN), 1 relay HTTPS (`<redacted-address>...:8443`).
- **Local `plex.direct` HTTPS works with normal certificate validation** (`https://<test-server>:32400/identity` → 200, TLS verify 0). Direct-IP HTTPS fails cert check; the app should use resource `plex.direct` URIs.
- **Per-server token works on PMS**: `amberprobe probe` and `snapshot` authenticated to `https://<test-server>...plex.direct:32400` (no -k / no cert bypass).

### Server capabilities — verified live

- Root `/` + `/media/providers`: `friendlyName=Server`, `version=1.43.6.0-redacted`, `myPlexSubscription=true`, `sync=true`, `allowSync=true`, `transcoderVideo=true`, `offlineTranscode=1`; ownerFeatures include `pass`, `sync`, `download_certificates`, `hardware_transcoding`, `dvr`, `webhooks`, `home` (213 features total).
- `/media/providers` exposes library provider features: `content`, `search`, `metadata`, `imagetranscoder`, `promoted` → `/hubs/promoted`, `continuewatching` → `/hubs/continueWatching`, `playqueue` → `/playQueues`, `timeline` → `key=/:/timeline`, `scrobbleKey=/:/scrobble`, `unscrobbleKey=/:/unscrobble`, `universalsearch` → `/library/search`.
- Libraries: **Movies** key `1` (347 items), **TV Shows** key `2` (346 items), **Music** key `3` (0 items). `/web` reachable.
- `/hubs/promoted?count=12` and `/hubs` return 8 promoted hubs: Continue Watching (8), On Deck (7), Popular in Your Libraries, Recently Added in Movies, Santa's Nice List, Recently Added in Music (0), Recently Added in TV Shows, Recent Playlists. `/hubs/continueWatching/items` returns 10 items (mixed movies/episodes, incl. viewOffset).
- Movies section `includeMeta=1` returns server-declared sorts (`titleSort`, `originallyAvailableAt`, `rating`, `audienceRating`, `duration`, `addedAt`, `lastViewedAt`, `mediaHeight`, …) and filters (`genre`, `year`, `decade`, `contentRating`, `collection`, `director`, `actor`, `writer`, …).

### Home profiles & switching — verified live (read-only)

- `GET https://plex.tv/api/home/users` (account JWT, `Accept: application/json`) returns **XML** with 4 profiles: **Owner** (admin, password), **User A** (non-admin, password), **User B** (non-admin, password), **Guest** (restricted guest, no password). UUIDs redacted in logs.
- **Switch flow tested** from admin → User A: `POST https://plex.tv/api/home/users/<redacted-account-id>/switch` → HTTP 201 XML containing a short (20-char) user account token; **no PIN was requested** for admin→home-user switch. (Non-admin switching rules/PIN still need a test when switching from a managed profile.)
- With User A's account token, `GET https://clients.plex.tv/api/v2/resources?...` returned the server with `owned=false` and a **per-server `accessToken`**. That per-server token successfully authenticated `/media/providers` and `/library/metadata/20082` over local `plex.direct` HTTPS.
- **Per-user watch state confirmed:** admin has `viewOffset=138348` on Ray Gunn (`20082`); User A's metadata read returns `viewOffset=null`, `viewCount=null`, `lastViewedAt=null`. This validates the scope isolation requirement with real data.
- Tokens from the switch test were kept in memory only and never written to probe state or fixtures.

### Sync plumbing — verified live (read-only)

- **SSE works:** `GET /:/eventsource/notifications?filters=playing%2Ctimeline` with per-server token → HTTP 200 `text/event-stream`. Captured live frames: `event: playing` / `data: {"PlaySessionStateNotification":{sessionKey, clientIdentifier, guid, ratingKey, url, key, viewOffset, state, …}}` (another client was watching Live TV on the server); `event: ping` at ~10 s. No events from us. Filter is required to avoid unrelated noise.
- **`/:/prefs`** (JSON, per-server token) is accessible and exposes live watched-rule settings. On this test server: **`LibraryVideoPlayedThreshold=95`** (default 90 — proves the client must read server prefs, not hardcode 90%), `LibraryVideoPlayedAtBehaviour="3"` (earliest of threshold/first credits marker), `OnDeckWindow=16`.
- `/:/settings` also returns settings (similar values with `value/defaultValue`); `/:/prefs` is simpler. `/:/progress?...&time=1000&state=stopped` returned an empty body and did not alter Ray Gunn's `viewOffset` (still 138348); not recommended without further verification.
- **Still not verified:** timeline POST, scrobble/unscrobble writes, threshold auto-completion, stopped-position floor and commit lag (avoiding real watch-history mutations until an agreed test item/plan).

### Real fixture inventory (sanitized snapshots saved under `docs/phase-0/fixtures/`)

| Item | Type / ratingKey | Media | Notes |
| --- | --- | --- | --- |
| Ray Gunn (2026) | movie `20082` | MKV, HEVC Main 10, 4K HDR10, AAC 5.1, SRT subs, 2.88 GB | credits marker 6472162–7171292 ms; 2 extras; Range GET verified |
| Interstellar (2014) | movie `1823` | MKV, AV1 Main 10-bit, 4K HDR10, Opus 5.1, PGS subs, 9.14 GB | credits marker 9841804–10144227 ms; 17 extras |
| Star Wars: The Clone Wars (2008) | movie `20117` | MKV, VC1 Advanced 1080p, TrueHD 5.1 + AC-3, PGS subs, 15.83 GB | credits marker; 46 chapters; 8 extras |
| The Crossing (Enterprise S2E18) | episode `1142` (show `469`) | MKV, AV1 Main 10-bit 1080p, Opus 5.1, PGS subs, 1.53 GB | credits + intro markers; 7 chapters; viewOffset 1082000 ms |
| Star Trek: Enterprise | show `469` | 4 seasons (children fixture saved) | grandparent of episode `1142` |

### Downloads mechanism — resolved (research + live probe)

- **Official Download-Queue API** is in PMS OpenAPI v1.2.5: `POST /downloadQueue`, `POST /downloadQueue/{queueId}/add?keys=/library/metadata/{rk}`, `GET /downloadQueue/{queueId}/items[/{itemId}]`, `GET .../item/{itemId}/decision`, `GET .../items/{itemId}/media` (200 file bytes, or 503 + `Retry-After` while transcoding), `DELETE .../items/{itemId}`, `POST .../items/{itemId}/restart`. It produces **server-transcoded, bitrate-capped** output (not original; DV P5 untranscodable) and is optional for a "Compatible" variant. The legacy `/sync/*` API is not in the current spec.
- **Chosen primary for Amberclad:** direct authenticated download of the original part (`Media[].Part[].key` + per-server token, `Range` resume) — the same transport Plezy uses for offline downloads. Live probe verified HTTP 206 + `Content-Range: bytes 0-1023/2883375978` + `Accept-Ranges: bytes` + strong `ETag` + `Content-Type: video/x-matroska` on Ray Gunn's part; total matches `Part.size`. Preserves DV/HDR/Atmos and embedded subtitles; AetherEngine handles local-file remux/playback.
- **Part keys include an analysis stamp** → re-resolve from live metadata by ratingKey before starting/resuming a download. Plex exposes no checksum in part metadata (store local SHA-256 on completion). No DRM on personal media; Plex Pass account is entitled; no bypass used.
- **Embedded subtitles:** requesting `/library/streams/225995` (an embedded English SRT stream on Ray Gunn) returned 501 Not Implemented; embedded streams are read from the original file by AetherEngine, not fetched from the streams endpoint. External/sidecar subtitle URL needs a separate fixture item (pending).
- Agent research recommends primary original-part + optional Download-Queue for compatible variants; reflected in plan §7.1 and Appendix D.6.
- **Not yet done:** write-side watch-state tests (timeline POST, scrobble/unscrobble, threshold auto-completion, settle latency — deferred until an agreed test item), external sidecar subtitle fixture, non-admin/Guest switch + PIN matrix, play queue POST live test, HLS start/stop (decision endpoint contract now verified read-only — see Phase 0b), DV inventory scan.

## Phase 0b live playback (in progress)

Harness: `Tools/PlaybackProbe` — an AppKit host window using `AetherPlayerView` + `engine.bind(view:)`, loading remote Plex original URLs with `LoadOptions(httpHeaders:)`; reads probe state, resolves the per-server token, loads item metadata, plays 20–25 s, logs engine state/format/route/audio. SwiftUI `WindowGroup` in a bare SPM executable did not start its scene; the AppKit `NSApplication` delegate host works.

| Item | Source over Plex original URL | Observed engine result |
| --- | --- | --- |
| Ray Gunn `20082` | MKV, HEVC Main 10, 4K HDR10, AAC 5.1, 38 streams | `load` returned in <1 s; `videoRoute=loopback`, `videoFormat=hdr10`, `audioDelivery=streamCopy`, `hasFirstFrameReadyForDisplay=true` at ~1 s; played 26 s smoothly, playhead advancing; teardown clean |
| Interstellar `1823` | MKV, AV1 Main 10-bit, 4K HDR10, Opus 5.1, PGS | `videoRoute=loopback`, `videoFormat=hdr10`, `audioDelivery=bridged` (Opus bridged for AVPlayer), first frame <1 s; played the 20 s run smoothly |
| Clone Wars `20117` | MKV, VC1 Advanced 1080p, TrueHD 5.1 + AC3, PGS | `videoRoute=software` (AetherEngine's own decoder/render layer), `videoFormat=sdr`, `audioDelivery=decoded` (TrueHD decoded, no height trait), first frame <1 s; playhead advancing smoothly |
| The Crossing `1142` | MKV, AV1 1080p, Opus 5.1, PGS, intro/credits markers | `videoRoute=loopback`, `videoFormat=sdr`, `audioDelivery=bridged`, first frame <1 s; played 16 s smoothly |

- **Architecture correction from live probing:** AetherEngine hosts and swaps its own layers inside one persistent `AetherPlayerView` (AVPlayerLayer on native/loopback or remote bypass; AVSampleBufferDisplayLayer on the software/VC1 path) and owns PiP via `PictureInPictureSession(engine:)`, Now Playing opt-ins (`ownsVideoNowPlayingSession/Commands`, `ownsSoftwareNowPlaying`), and subtitles. Amberclad must **not** build its own AVPlayerLayer/PiP controller as the plan initially assumed; the persistent surface is an `AetherPlayerView` moved across portals, bound once to one long-lived `AetherEngine`. See `docs/PLAN.md` §5.1/§5.3 (updated).
- Observed timings on the test machine: first frame ~1 s after `load` for 4K HDR10 MKV over local `plex.direct` HTTPS; load returned immediately while still `loading` then published `playing`/first-frame. AV1 4K HDR10 used the native loopback path on this machine; VC1 + TrueHD used the software decoder + decoded audio path.
- **Not yet verified in this harness:** Dolby Vision (no DV fixture on test server yet), PGS subtitle on/off rendering, seeks/rate/reload, HDR10 visual/EDR headroom measurement, sandboxed build, PiP (`PictureInPictureSession`), Now Playing, picture corner masking, memory/CPU.

### Transcode decision endpoint — contract verified live (read-only; never starts a transcode)

`amberprobe decision <ratingKey> [host:port] [--no-mde] [--platform <name>]` — `GET /video/:/transcode/universal/decision` (defaults: MDE mode on, `--platform Windows`). Every rejection below is a bare `400 Bad Request` HTML page; all findings reproduced on PMS 1.43.6.11212, 2026-12-24, and isolated one variable at a time:

1. **Platform whitelist (server quirk).** Mac-like `X-Plex-Platform` values — `Mac`, `macOS`, and lowercase `mac` (all tested) — or `Linux` → **400 for every decision request**, at any platform version (1.0–27.3 tested), with any params. Windows/iOS/Android/tvOS → 200 (iOS re-confirmed with a plausible `18.0` platform version; the probe maps a version per claimed platform). The rest of the API (`/identity`, libraries, metadata) accepts macOS identities fine — the probe's own default identity (`macOS`) was the original cause of its decision 400s. Plex Web's own bundle gates on a `decisionEndpoint` feature and builds URLs via a shared transcoder path. **Implication:** Amberclad must claim a supported platform for decision calls (probe defaults to `--platform Windows`) or skip the decision and rely on the engine + fallback; re-test on other PMS versions before depending on either.
2. **`path` must be raw.** `/library/metadata/{rk}` with **unencoded slashes** → 200. Percent-encoded `%2F` → 400. A part key (`/library/parts/...`) → 400. (The probe builds the query string manually to keep `path` byte-exact; note `URLComponents`/`URLQueryItem` was verified via a Swift one-liner to leave `/` in query values unencoded — it encodes `|`/`&`/`=`/space — so manual building is a guarantee, not a workaround for slash encoding.)
3. **`hasMDE=1` rules.** Requires `mediaIndex`; **`partIndex=-1` is rejected together with `hasMDE`** (use `partIndex=0` or omit). Without `hasMDE`, `partIndex=-1` is fine. `offset`/`location`/`context`/`subtitles`/`directPlay`/`directStream`/`fastSeek`/`mediaBufferSize` are each accepted in both modes.
4. **Profile directives.** `add-transcode-target(...&replace=true)` → **400 in legacy (no-`hasMDE`) mode**; `replace=true` accepted in MDE mode. The subtitle `add-transcode-target` works either way. `add-direct-play-profile(...)` is **not a real directive** — the server ignored it (verdict unchanged) and Plex Web 4.162.1's bundle (inspected on the server) never sends it; real directives observed there: `add-transcode-target(...)`, `add-limitation(...)`. PLAN.md §4.5/§4.6 updated accordingly.
5. **Profile-Extra encoding channel (not isolated).** The probe sends `X-Plex-Client-Profile-Extra` as a **raw header** (unencoded `|`/`&`/`(`/`)`) → 200 with profile-sensitive verdicts. Plex Web sends it **URL-encoded as a query parameter** (its `serializeParams` splits `X-Plex*` values into the query) → also 200 in testing. Raw-header vs encoded-query was not isolated as a variable; the app should follow Plex Web (encoded query) or validate both channels in Phase 1.

Verdicts observed (generic profile + the probe's `add-transcode-target` set for mp4/mkv HLS + webvtt subtitles):

| Mode | Ray Gunn `20082` (HEVC 4K HDR10) | Interstellar `1823` (AV1 4K HDR10) | Clone Wars `20117` (VC1+TrueHD) | Crossing `1142` (AV1 1080p) |
| --- | --- | --- | --- | --- |
| Legacy | `directPlay=3000` (no direct-play profile for protocol http/mkv/hevc), `transcode=general=1001` "Conversion OK" | `3000` (…av1) / `1001` | `3000` (…vc1) / `1001` | `3000` (…av1) / `1001` |
| MDE (`hasMDE=1`) | `mdeDecisionCode=1000` "Direct play OK", `Part decision="directplay"` | same | same | same |

- Legacy verdicts are **profile-sensitive** (the 3000 text names the exact container/codec the claimed profile lacks) — this is the useful signal for planner pre-checks. MDE verdicts were **identical for all four titles and unaffected by an `add-limitation` restriction** on this build — a server-delivery decision, not a client-profile decision.
- Responses echo full metadata/streams, `allowSync=1`, and `resourceSession` bound to the client identifier. Ray Gunn's decision XML also confirms audio is **AAC 5.1** (not TrueHD) and HDR10 via `colorTrc=smpte2084`/`bt2020nc`.
- **Planner impact:** the decision endpoint stays an *optional* pre-check, not a dependency — the engine ingests original parts directly (verified above) and fallback HLS URLs can be constructed without it. If used: claim a supported platform, prefer legacy mode for profile-sensitive verdicts, never send `replace=true` there.

### DV/Atmos fixture sourcing — researched + approved 2026-12-24; **agent-driven acquisition in progress**

User chose "agent researches legal demo sources," then **approved the full acquisition plan (①+②+③+④) on 2026-12-24**, then overrode the download step with **"Do the download and required work yourself"** — all downloads/verification are agent-run. Exact URLs, sizes, checksums, licensing notes, and the verification gate live in `docs/phase-0/fixture-acquisition.md`; `Tools/verify-dv-fixtures.sh` runs the DOVI-record/checksum/per-frame-RPU checks (smoke-tested 2026-12-24: correctly rejects a non-DV clip). Findings (web-research; all URLs verified 2026-12-24):

| Source | License/provenance | Covers | Size | Notes |
| --- | --- | --- | --- | --- |
| FFmpeg FATE suite (`fate-suite.ffmpeg.org`) | Hosted for FFmpeg testing; `dv84.mov` "generated ourselves with an iPhone; no copyright issue" (FFmpeg dev, 2021) | **Real P8.4 footage** (`hevc/dv84.mov`); synthetic P5/P7/P8.1 parser fixtures (`mov/dovi-p{5,7,81}.mp4`, KB-scale); **P7** `mov/dovi-p7-hvce.mp4` + `mkv/dovi-p7-hvce.mkv` (2026-05) | ≤3.5 MB | KB files are parser tests, not visual clips |
| Jellyfin Test Videos (`repo.jellyfin.org/test-videos/`) | **CC BY-SA 4.0** | P5, P8.1, P8.4 MP4 — 1080p/4K/8K, SHA256 sidecars | 46–277 MB each | Best openly-licensed playable set; MP4-only, no P7; audio/content-type unstated — verify post-download |
| Dolby Vision Browser Test Kit (`ott.dolby.com/browser_test_kit/`) | ©2024 Dolby official test kit (no open-license text) | **P5, P8.1, P8.4** DASH/HLS + MP4 zips; **E-AC-3 JOC (Atmos) + AAC** — the only verified legal Atmos source | e.g. `UHD_DoVi_24fps_Profiles.zip` ≈500 MB | Site 403s non-browser fetchers — download via browser |
| `quietvoid/dovi_tool` (GitHub) | **MIT** | Raw RPU/EL fixtures (muxed dual-layer HEVC vector, `fel_orig.bin`, editor configs) | KB | Not playable; legal basis to **synthesize** MEL/FEL test streams |
| Dolby Developer "Glass Blowing" streams | Unverified (likely account-gated) | P5/P8.1 MP4/HLS/DASH + Atmos variants | Unknown | Secondary option with a Dolby dev account |
| Internet Archive (`2018_Dolby_Vision_CES_Videos`, `2024-home-theater-demos`) | **None found** (unverified "public domain" claim) | DV P5 MKV/TS, claimed Atmos/DD+ | 3 MB–2.2 GB | Not recommended |

- **Gaps (explicit; updated after acquisition):** the "no legal ready-made **playable P7 MEL/FEL MKV**" gap is **closed** — Wayback CDX found archived 200-captures of the MakeMKV `dvtest/` files (makemkv.com itself now 404s; directory snapshot `web.archive.org/web/20220413150320/...` was the earlier lead). P7-FEL/P7-MEL/P8.1/P5 are downloading from the archive (see acquisition results below); licensing is the same informal MakeMKV-issued test-file basis — lab-only. FATE still has no P5 MKV (dvtest P5 Amaze covers 4K60 P5 instead). E-AC-3 JOC outside Dolby's kit: **closed by Amaze's Atmos bed** and by the archived `24fps.zip` Patterns Of Nature set.
- **Taxonomy note (matches PLAN.md):** P8.1/P8.4 are single-layer BL+RPU (8.1 = PQ/HDR10-compatible base, 8.4 = HLG-compatible base per TN3145); enhancement layers exist only in P7.
- **Verification before adding any file to the matrix** (mislabeled-HDR10-as-DV is a real risk): `ffprobe -show_entries stream_side_data_list -select_streams v` → expect "DOVI configuration record" with `dv_profile`/`rpu_present_flag`; per-frame RPU via `ffprobe -show_entries frame=side_data_list -read_intervals "%+#2"`; `dovi_tool extract-rpu`; MediaInfo strings like `Dolby Vision, Version 1.0, dvhe.05.09, BL+RPU` (P5) / `dvh1` dual-layer (P7). No DOVI side data / no `dvcC` = not DV.
- **Inventory scan (2026-12-24, read-only):** the test library contains **no Dolby Vision items** — 347 movies + 346 shows + 15,429 episodes scanned; no DOVI fields in any list or detail response (the only "dovi" substring hits were person names: Ludovica/Ludovic/Bardovi). Fixtures below are therefore the sole DV sources for the matrix.
- **Proposed acquisition plan (approved in full 2026-12-24 — agent downloads):** ① Jellyfin P5/P8.1/P8.4 1080p+4K set (~700 MB, checksum-verified); ② FATE `dv84.mov` + dovi fixtures (~5 MB); ③ Dolby kit `UHD_DoVi_24fps_Profiles.zip` (~500 MB, browser download; also the Atmos/JOC check); ④ dovi_tool MEL/FEL synthesis + Wayback dvtest attempt. Verified files get uploaded to the test server and re-scanned for DOVI fields.

### DV/Atmos fixture acquisition — agent-driven results (2026-12-24; staging root `~/Downloads/AmbercladFixtures/`)

**① Jellyfin set — complete, 6/6 verified.** Downloaded from canonical `repo.jellyfin.org` (needs browser UA; `syd1.mirror.jellyfin.org` documented as fallback) with `.sha256sum` sidecars — **all checksums OK**. `Tools/verify-dv-fixtures.sh jellyfin`: profiles match filenames exactly — P5 (compat id 0), P8.1 (compat id 1), P8.4 (compat HLG id 4) × 1080p (level 5) + 4K (level 9), all `rpu=1`, per-frame RPU hits. **Caveat: all six are video-only synthetic patterns (no audio tracks)** — ideal for the DV video/RPU delivery matrix, zero audio value.

**② FATE suite — complete, 6/6 verified.** `dv84.mov` = **real P8.4 footage** (compat id 4/HLG, 3.3 s/100 frames, AAC stereo, per-frame RPU). `dovi-p7-hvce.mkv` + `.mp4` = **genuine dual-layer P7 (`el=1`, compat 6)**; `dovi-p7.mp4` = P7 `el=1 bl=0` RPU variant; `dovi-p5.mp4` P5; `dovi-p81.mp4` P8 compat 1. dovi_tool 2.3.5 (built from release) `extract-rpu` works on the P7 MKV (399-byte RPU) but rejects the .mov and its remuxes ("Invalid PPS index" on the iPhone-derived `dv84.mov`) — for those files the ffprobe DOVI record + per-frame RPU is the verification gate. **Tooling fix:** the verify script's per-frame check originally used `ffprobe -show_entries frame=side_data_list`, which silently emits nothing on ffprobe 9.1 — replaced with the reliable `-show_frames` + grep form (now 2/2-frame hits everywhere).

**④ Wayback dvtest — the "no legal playable P7 MEL/FEL" gap is CLOSED.** CDX API proved the MakeMKV `dvtest/` directory files were archived with HTTP-200 captures through 2025 (original makemkv.com URLs now 404). Download pattern `https://web.archive.org/web/<ts>id_/<original-url>`:

| File | Capture | Size | Status |
| --- | --- | --- | --- |
| `P5_Dolby_Amaze.mkv` | 20250605011342 | 189 MB | **Downloaded + fully verified** (below) |
| `P7_FEL_GIJoe_The_Rise_of_Cobra.mkv` | 20250605011312 | 375 MB | Downloading (detached resume loop) |
| `P7_MEL_GIJoe_The_Rise_of_Cobra.mkv` | 20240712052246 | 209 MB | Downloading |
| `P81_GlassBlowing2_3840x2160@59_94fps_15200kbps.mkv` | 20250605011340 | 328 MB | Downloading |
| `P4_LG_Dolby_Trailer_4K_Demo.mkv` | 20250523214801 | 240 MB | Skipped — P4 not in the delivery matrix |

**Amaze verification (the flagship):** 56 s 4K60, `dvhe.05.09` "BL+RPU, no metadata compression", 10-bit BL / 12-bit VDR, per-frame RPU (3/3), **audio = E-AC-3 with "Commercial name: Dolby Digital Plus with Dolby Atmos"** — 5.1 bed (L R C LFE Ls Rs) + 1 LFE bed channel @48 kHz. This is official Dolby test content, closing the "no verified legal E-AC-3 JOC outside Dolby's kit" gap without needing the kit's zips at all. Licensing: informal MakeMKV-issued test files (Dolby test signals) — **lab-only, same handling as the dvtest set**.

**③ Dolby Browser Test Kit — direct download impossible; Wayback partial archive obtained.** `ott.dolby.com` 403s every non-browser request (CloudFront TLS-fingerprint block — even with full browser headers and on help pages); the in-app browser's file retrieval caps at 5 MiB, too small for the ~500 MB zips. But Wayback CDX shows the kit's **`source_mp4s/24fps.zip` (548 MB) IS archived** (200 capture, ts `20250614022156`); a range-request peek at its central directory reveals the official **"Patterns Of Nature" clips: P5, P8.1 (HDR10 base), P8.4 (HLG base) at SD/HD/FHD/UHD — every file with `DD+JOC-768Kbps` (Atmos)** plus per-tier `license.txt`. The exact `UHD_DoVi_24fps_Profiles.zip` capture itself was a 403 (unavailable). The archived **clear-stream manifests** (`clear/p5/24/{dash.mpd,master.m3u8}`, `clear/p81/24/dash.mpd`, saved to `dolby/`) independently confirm the kit layout: `audio/ec-3/16-JOC` renditions (CHANNELS="16/JOC") + AAC fallback, `dvh1.05.01/.03/.06` video — but **segments are not archived**, so streaming-shape tests will use remuxed MP4s instead. `24fps.zip` downloads in the same detached loop (~300 KB/s Wayback throttle; `download.log` tracks progress).

**AetherEngine playback runs (2026-12-24) — first end-to-end local-file DV + Atmos proofs.** PlaybackProbe gained `--file <path>` (bypasses Plex resolution; loads a `file://` URL with empty headers — mirrors the future offline-download path). Results:

- **Amaze (real 4K60 P5 + Atmos):** `videoFormat` transitioned `sdr → hdr10 → dolbyVision` (engine reclassified after RPU analysis), **`videoRoute=loopback`**, **`audioDelivery=streamCopy`** (JOC passed through, no transcode), first frame <1 s after `load`, playhead tracked wall-clock for 18 s of 4K60 decode (1.30 → 17.50 s, no stalls), clean teardown to idle. Log: session temp `playback-amaze.log`.
- **FATE `dovi-p7-hvce.mkv` (dual-layer P7 `el=1`, single-frame parser fixture):** `videoFormat=dolbyVision`, `videoRoute=loopback`, `audioDelivery=noAudioInSource` (correct — video-only fixture), `duration=0.042` s → `ended` with firstFrame=true, zero errors, clean teardown. **The engine accepts real dual-layer P7 through the native loopback path and classifies it as DV** — P7→display behavior (P8.1 conversion under default traits) is confirmed on the dvtest P7-FEL/MEL files when they land.

**Tooling:** dovi_tool 2.3.5 built (release); MediaInfo 26.12 installed (definitive JOC/Atmos labels); `Tools/verify-dv-fixtures.sh` gained the ffprobe-9.1 fix + `./dovi/dovi_tool/...` path fallback. Verification totals so far: **13 files DV-verified** (6 FATE + 6 Jellyfin + Amaze); 3 dvtest MKVs + `24fps.zip` in flight; remaining steps: verify on arrival → run the same AetherEngine `--file` pass over P7 FEL/MEL + P8.1 + Patterns Of Nature → upload manifest for the test server (blocked on library access — see below).

**Inventory scan (read-only, conclusive):** the test library contains **zero Dolby Vision items** — 347 movies + 346 shows + 15,429 episodes; no DOVI fields in list or detail contexts. The only "dovi" substring matches were person names (Ludovica/Ludovic/Bardovi) in metadata. The fixtures are therefore the sole DV sources for the matrix.

**Blocked on user:** test-server library access — no SSH/SMB path to the volume behind `/media/Movies/...` (<test-server>). Verified files cannot be staged into a library section until the user provides access or uploads them; then re-scan for DOVI fields and run the T05–T10 delivery-mode matrix.

### Write-side watch state — live-verified 2026-12-24 (user-approved item: The Crossing ep `1142`)

Three temp-dir Python scripts (not repo files; logs under the session temp dir) drove `POST /:/timeline`, `PUT /:/scrobble`, `PUT /:/unscrobble`, `GET /library/metadata/{rk}`, and `GET /status/sessions` with the per-server token + `X-Plex-Client-Identifier`/`X-Plex-Session-Identifier`; tokens were never printed. Server prefs (read earlier): **threshold=95, behaviour=3, OnDeckWindow=16**. Pre-test state: `viewOffset=1082000`, `viewCount` absent, `lastViewedAt=1798162498`; duration 2,573,627 ms; markers intro@60,414 / credits@2,518,251 — note the JSON marker field is **`startTimeOffset`**, not `startTime` (an app must not assume `startTime`).

1. **Timeline ack XML.** Every `/:/timeline` POST answers HTTP 200 with `<MediaContainer size="0" playbackState="progress|complete|ignore" skipCount="0" viewCount="N" viewOffset="N|-1">` — the server's decision plus resulting state (`-1` = cleared). Directly usable for client reconciliation instead of blind refetch.
2. **First report past the threshold is `ignore`d.** A session's first timeline report at 97% was acked `playbackState="ignore"` (`viewCount=0 viewOffset=-1`) and changed nothing — reproduced twice (explicit fresh session UUID; and no session header at all). A session established first at a realistic position (playing@10% → `progress`) makes the later past-threshold report count. **App rule:** never send a completion-shaped report as a session's first report.
3. **Progress.** Established session, playing@10% → ack `progress`; `viewOffset` := reported `time` exactly (257,362 ms); `lastViewedAt` stamped; visible in metadata reads within **~0.03–0.05 s** on LAN (commit is effectively synchronous with the response here).
4. **Threshold auto-complete.** Established session, playing@97% (past threshold 95) → ack `complete`; `viewCount` 0→1, `viewOffset` cleared, `lastViewedAt` re-stamped; latency **~0.05 s**. The threshold fired on its own — no credits-marker involvement needed on this build. Confirms the never-both rule: a completed `playing` report must not be followed by a scrobble (double count).
5. **Scrobble/unscrobble.** `PUT /:/scrobble` → 200, empty body; `viewCount` 0→1, `lastViewedAt` restamped, **and `viewOffset` cleared** (watched items carry no position — diverges from the community note). `PUT /:/unscrobble` → 200, empty; clears `viewCount` **and `lastViewedAt`** (diverges from the "keeps history" note — do not rely on `lastViewedAt` surviving unscrobble). Both visible in ~0.03 s; neither emits an SSE event (matches the Phase 0a observation). GET also answered 200 for both.
6. **`stopped` position window (near both ends).** `stopped`@60 s → dropped, prior position kept (floor confirmed; community 1.43.4: 60 s dropped / 120 s kept). `stopped`@97% (~1.3 min before the end) → **not stored**, in both a completed-item and an unwatched-item context. `stopped`@50% (mid) → **stored** (ack `progress`, position kept, both in an unwatched context). So `stopped` persistence is windowed near both ends (the end boundary is unmeasured); `playing` is the reliable sub-threshold position path (stored at 10/42/50%). Sessions disappear from `/status/sessions` after `stopped` (client identifier count → 0).
7. **Session visibility.** `/status/sessions` (JSON) lists active sessions as full `Metadata` items with a `Player` sub-dict (`address`, `device`, `platform`, `platformVersion`, `product`, `state`, `userID`, `relayed`, `remotePublicAddress`, `secure`, `local`, `machineIdentifier`, …) plus `sessionKey`/`updatedAt`/`viewOffset`/`duration`/`title`/`ratingKey` — everything a "now playing on other devices" UI needs; there is no separate `Session` sub-dict.
8. **Restore.** The item was returned to its pre-test shape: `viewOffset=1082000` (exact), `viewCount` absent, no live sessions. Only residue: `lastViewedAt` re-stamped by the restore writes (`1798169055` vs pre-test `1798162498`) — there is no clean way to restore a past timestamp, and the field only drives On Deck ordering.

**Still unmeasured (Phase 4 / S-matrix):** the exact end-proximity boundary for `stopped`; rewatch play-count semantics (scrobble on an already-watched item); multi-device conflict resolution (last-write-wins-by-arrival remains a hypothesis); settle windows under fault-injected lag; parent/leaf bulk behavior for show/season mark-watched.

## Phase 0a checklist

- [x] Test server reachable; identity and Plex Web verified
- [x] Plex JWT PIN sign-in authorized (Ed25519 device key + 7-day JWT) — nonce refresh still to verify with fixtures/expiry
- [x] Resources fetch: server `accessToken`, `connections[]`, owned/shared flags; local `plex.direct` HTTPS verified (no cert bypass)
- [x] Home users list (4 profiles) + admin→User A switch → resources token exchange (`owned=false`, per-user watch state verified); non-admin/Guest switch + PIN matrix still to test
- [x] Server `/` + `/media/providers` JSON: `ownerFeatures`, `myPlexSubscription=true` (Plex Pass), provider feature keys
- [x] Hubs (`/hubs`, `/hubs/promoted?count=12`, `/hubs/continueWatching/items`); `/hubs/sections/{id}` still to verify
- [x] Sections + count probes; paged `/all` + `includeMeta=1` sorts/filters sample
- [x] Item detail with `includeMarkers=1&includeChapters=1&includeExtras=1&includeGuids=1&skipRefresh=1`; DOVI fields not yet found in items (HDR10 confirmed on Ray Gunn/Interstellar; no DV item yet)
- [ ] Search `/hubs/search` mixed containers/HTML errors
- [ ] Play queue `POST /playQueues` (episode `continuous=1`)
- [x] Decision endpoint contract verified live (read-only, both modes, platform/path/hasMDE/directive rules — see Phase 0b decision section); direct part URL verified via Range GET
- [ ] HLS start/stop (`/video/:/transcode/universal/start.m3u8`) + transcode session lifecycle
- [ ] Stream selection PUT (`audioStreamID`/`subtitleStreamID`)
- [x] Timeline POST fields/ack XML, threshold `playing` auto-viewCount (`complete` ack; first-past-threshold report `ignore`d), `stopped` floor + end-proximity window, settle latency (~0.05 s LAN); `/:/prefs` read verified (server threshold=95, behaviour=3, OnDeckWindow=16) — see Phase 0b "Write-side watch state"; heartbeat cadence under real playback still to observe
- [x] Scrobble/unscrobble PUT + refetch confirmation (scrobble also clears `viewOffset`; unscrobble also clears `lastViewedAt`; ~0.03 s visibility; no SSE events; GET also answered) — same section
- [x] SSE `/:/eventsource/notifications?filters=playing,timeline` verified (JSON frames + ~10s ping); WebSocket path still optional/unverified
- [x] **Authenticated original-part Range GET** (206, Content-Range matches Part.size, ETag, Accept-Ranges) verified with per-server token — **chosen primary download transport**
- [x] Download-Queue API contract researched (OpenAPI v1.2.5); optional "Compatible" variant only; not yet exercised live (requires POST queue + add on test account/item when implementing)
- [ ] Verify non-Pass vs Pass part behavior (account has Pass; not needed for 1.0, note if cheap), multi-part item handling, external sidecar subtitle fetch fixture
- [x] Save sanitized fixtures under `docs/phase-0/fixtures/` (tokens redacted; verify before sharing)
- [x] DV/Atmos fixture **sourcing researched + acquisition approved in full (①+②+③+④)** (2026-12-24): legal sources identified — Jellyfin CC BY-SA P5/P8.1/P8.4, FFmpeg FATE real-P8.4 + P7 parser fixtures, Dolby Browser Test Kit (only legal E-AC-3 JOC source), MIT dovi_tool for MEL/FEL synthesis. **P7 MEL/FEL gap since CLOSED** — Wayback CDX found archived 200-captures of the MakeMKV dvtest files. Checklist `docs/phase-0/fixture-acquisition.md`, verification gate `Tools/verify-dv-fixtures.sh` — see Phase 0b "DV/Atmos fixture acquisition — agent-driven results"
- [x] Confirm whether any library item is Dolby Vision — **none** (2026-12-24 full inventory scan: 347 movies + 346 shows + 15,429 episodes; no DOVI fields in list or detail contexts; the only "dovi" substring matches were person names — Ludovica/Ludovic/Bardovi — in metadata)
- [ ] **DEFERRED (user decision 2026-12-25 — "mark the testing as to be completed later; continue building the UI"):** finish dvtest P7-FEL/P7-MEL/P8.1 + `24fps.zip` downloads (detached loop still running; `~/Downloads/AmbercladFixtures/download.log`), verify them (`Tools/verify-dv-fixtures.sh` + dovi_tool + mediainfo), AetherEngine `--file` passes, and test-server upload. **Upload additionally blocked on library access** (no SSH/SMB to `/media/Movies/...` on <test-server>). Resume with the T05–T10 delivery-mode matrix once fixtures are staged — see Phase 0b "DV/Atmos fixture acquisition — agent-driven results"

## Phase 0b checklist (HDR/DV + AetherEngine runtime gate)

- [x] Resolve/pin AetherEngine `7.86.0` via SPM in `Tools/PlaybackProbe` (resolved FFmpegBuild 4.2.2, LibDovi 2.2.0, SMBClient 0.3.1); `swift build` succeeded with Xcode 27.3 / Swift 6.4 and `import AetherEngine` compiles (build ~29 s; `.build` ≈ 2 GB debug; dynamic AetherLib*/FFmpeg frameworks produced).
- [x] Local LICENSE/licensing.md review confirms LGPL-3.0 + App Store/DRM exception, static SPM link with exact-tag source pointer obligation, FFmpeg dynamic LGPL, trait-gated patent components off by default.
- [x] Remote Plex original URL + `httpHeaders` → AetherEngine loopback (`Ray Gunn` HEVC 4K HDR10, `Interstellar` AV1 4K HDR10, `The Crossing` AV1 1080p, `Clone Wars` VC1/TrueHD software route) — all reached first frame and played 15–26 s
- [x] **Local-file AetherEngine runs on DV fixtures** (2026-12-24, `PlaybackProbe --file`): dvtest `P5_Dolby_Amaze.mkv` (56 s 4K60 P5 + E-AC-3 JOC Atmos) → `videoFormat=dolbyVision`, `videoRoute=loopback`, `audioDelivery=streamCopy`, first frame <1 s, real-time 4K60, clean teardown; FATE `dovi-p7-hvce.mkv` (dual-layer P7 `el=1`) → `dolbyVision` + loopback + `noAudioInSource`, no errors — first end-to-end DV + Atmos passthrough and P7-acceptance proofs, and the template for the offline-download path
- [ ] Wrap the AppKit probe in a sandboxed .app harness with `network.client` + `network.server`; verify loopback under sandbox
- [ ] Seeking, rate, startPosition, reloadAtCurrentPosition, stop/teardown under load
- [ ] Subtitles: PGS/ASS/SRT enable/disable; native renditions vs overlay; PiP captions
- [ ] PiP (`PictureInPictureSession`) native + software routes; Now Playing flags/commands; corner mask on `AetherPlayerView`
- [ ] Measure CPU/memory/startup and compare with expectations
- [ ] DV delivery-mode matrix: file URL vs local loopback HLS vs Plex Direct Stream HLS for P5/P8.1/P8.4
- [ ] P7 MEL/FEL → P8.1 (default traits; record FEL policy), E-AC-3 JOC copy, DTS bridge
- [ ] Plex remux/transcode comparison for the same fixtures (non-DV fallback source)
- [ ] First-frame/CPU/memory/teardown measurements on test machine
- [ ] License notices/source-offer draft and dependency review
