# Phase 1 — UI Increment (2026-12-25)

First app-target increment: the shell, onboarding, and browsing screens wired to real
Plex data. Playback, downloads, and the sync engine are **not** in this increment;
the plan's §2.3 player screen and §3.1 `PlaybackHost`/`SyncKit`/`AmbercladStore`
targets arrive in later phases.

## What landed

| Area | Files | Notes |
| --- | --- | --- |
| Project | `project.yml`, `Amberclad.xcodeproj` | XcodeGen-generated; app target + local SPM package. Regenerate with `xcodegen generate` after editing `project.yml`. |
| Core | `Packages/AmbercladCore/Sources/PlexKit/*.swift` | Identity, JWT PIN auth (Keychain), cloud client, typed server client, connection ranking. No SwiftUI/AppKit imports. |
| Core tests | `Packages/AmbercladCore/Tests/PlexKitTests/PlexFixtureDecodingTests.swift` | 13 tests: sanitized Phase 0a fixture decoding (incl. account/resources/search-hubs), redaction, connection ranking, and a stubbed-`URLProtocol` snapshot of the `PUT /:/scrobble|unscrobble` request contract. Missing fixtures fail rather than skip. |
| Theme | `Amberclad/Theme.swift` | SwifTube design-system port; amber default accent; Liquid Glass helpers; scroll-edge fades. |
| State | `Amberclad/AppState.swift` | Session phase machine, route + forward stacks, server failover (`serverRequest`, remembers the winning base URL), hoisted search state, persisted settings, toasts. |
| Artwork | `Amberclad/PlexImageLoader.swift` | Token-header (`X-Plex-Token`) image fetcher on an ephemeral session with an in-memory `NSCache` — tokens never appear in URLs or on-disk caches. |
| Shell | `Amberclad/AmbercladApp.swift`, `Amberclad/Views/RootView.swift`, `Views/SidebarView.swift` | Hidden title bar, icon rail, custom route stack, ⌘[ / ⌘] / ⇧H. |
| Screens | `Views/SignInView.swift`, `HomeView.swift`, `LibraryView.swift`, `SearchView.swift`, `DetailView.swift`, `SettingsView.swift`, `Components.swift` | See README "Phase 1 progress". |

## Build / run

```sh
xcodegen generate          # after project.yml changes
xcodebuild -project Amberclad.xcodeproj -scheme Amberclad \
  -configuration Debug -destination 'platform=macOS,arch=arm64' build
cd Packages/AmbercladCore && swift test
```

Signing uses the stable **"Apple Development"** identity (team `<redacted-team-id>`,
the certificate's OU — its CN misleadingly shows `<redacted-cn>`), Manual style,
sandbox on with `network.client` + `network.server` (the latter reserved for
AetherEngine's loopback remux server). A stable signature keeps the Keychain
ACL anchor stable across rebuilds; the earlier ad-hoc (`-`) signing changed
the anchor every build and triggered repeated keychain-access prompts.
Notarized Developer ID distribution still needs the same team at release time.

## Deliberately deferred (no dead UI)

- **Play buttons** toast "Playback host arrives in the next increment" — honest
  placeholder until `PlaybackHost` + `AetherPlayerView` land (Phase 2).
- **Downloads / Watchlist / History / Playlists** sidebar rows are absent rather
  than shown disabled; they appear with their phases (PLAN §2.6).
- **Home-user switch UI**: profiles are fetched and listed in Settings, but the
  switch flow (PIN matrix for managed users) is untested (Phase 0 deferral) and
  the picker ships later.
- **Library caching/offline banners**: Home data lives in `AppState` for instant
  back-navigation; Library pages reload per visit. SQLite cache + outbox land
  with `AmbercladStore`/`SyncKit`.
- **Trickplay/marker UI, playback info panel**: Phase 2 with the player.

## Verifier follow-up (2026-12-25)

An independent verification pass over the increment returned FAIL
with 3 Critical + 9 Major findings. All were fixed in-place:

- **C1** `completeSignIn` cancelled its own poll task → every in-flight call
  threw `.cancelled` and sign-in always failed. Now clears the handle instead;
  cancellation only happens in `cancelSignIn`/`resetSession`.
- **C2** `currentUser` required a string `id`; real accounts send a JSON
  number. `parseAccount` accepts both; fixture test added.
- **C3** watch-state writes used `POST` with swapped params and a part key.
  Replaced with the live-verified contract: `PUT /:/scrobble|unscrobble?identifier=com.plexapp.plugins.library&key={ratingKey}`,
  no part-key re-resolution GET; covered by a request-snapshot test.
- **M1** `/hubs/search` decodes `MediaContainer.Hub[]` (live-captured into
  `docs/phase-0/fixtures/search-hubs.json`), flattened movie→show→episode.
- **M2** ⌘] was a no-op and search state died on Back: real forward stack +
  search query/results hoisted into `AppState`.
- **M3** tokens rode in artwork URLs through the shared `URLCache`: replaced
  with `PlexImageLoader` (token in request header, memory-only cache) and
  ephemeral, cookie-free sessions for all Plex clients.
- **M4** stale grids/pages on route changes: `.id(sectionID)` / `.id(ratingKey)`
  reset view state per route.
- **M5** watch-state toggles from cards/search now refresh the owning list
  (Home reload, Library reload, search re-run).
- **M6** show pages no longer render a Mark Watched button that could only
  fail (shows have no media of their own; leaf traversal lands with SyncKit).
- **M7** Home drops the duplicate `home.continue` hub, music hubs, and
  playlists; `videoLibraries` no longer includes `artist` sections.
- **M8** `serverRequest` remembers the failover-winning base URL; artwork and
  subsequent requests follow it.
- **M9** episode loading has distinct loading/error/empty states with retry.

Also fixed: token-expiry during library load no longer clobbers the
signed-out phase with the failure screen; `PlexRedactor` also strips JSON
`"token":"…"` forms; the live `resources.json` fixture had its `accessToken`
scrubbed.

Remaining known gaps (Minor findings, deliberately open): in-flight view tasks
can still touch state briefly after sign-out (views are discarded, effects are
cosmetic); Keychain delete-then-add is not atomic; the dynamic-range chip
mapping is untested against a DV fixture (fixture testing deferred); people/collection
search hubs are not surfaced yet (title hubs only).

## Known rough edges

- `DetailView` poster overlap uses negative offsets; fine at default window
  sizes, may want `AppWindowMetrics`-style clamping later.
- Episode-row watch-state refresh reloads only the season list, not the parent
  show's leaf counts (next-up badges will need a show reload when they land).
- Search keeps no recent-search history yet (local SQLite arrives with Store).
- Sign-in handoff must use the code-prefilled `app.plex.tv/auth#` deep link:
  strong (JWK-bound) PINs return ~28-character codes that the human-entry
  `plex.tv/link` page (4 characters) cannot accept. A "We were unable to
  complete this request" page usually means the PIN expired — start sign-in
  again for a fresh one.