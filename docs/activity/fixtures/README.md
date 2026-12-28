# Activity fixtures — live-probe captures

Sanitized response captures from the Activity-feed probe pass (2026-12-27,
`Tools/AmberProbe` read-only `sessions` / `sessions-history` commands against
the lab PMS, **PMS 1.43.6.11212**, owner-token state). These are the
authoritative wire shapes the Activity models in
`Packages/AmbercladCore/Sources/PlexKit/PlexActivity.swift` were built
against, and the fixtures `PlexKitTests/PlexActivityTests.swift` decodes
directly (a missing/corrupt file fails the test — these files are the
regression guard for the shapes).

**Sanitization.** Every file was scrubbed before landing here: no account
JWT, no per-server token, no full Plex client identifier. Plex client
identifiers in sessions payloads (`Player.machineIdentifier`, `Session.id` —
observed as `<16-hex>-com-plexapp-android`) are replaced with
`<redacted-client-id>`. Network address fields (`address`,
`remotePublicAddress`, `publicAddress`) are replaced with
`<omitted-network-address>` (the feed never needs them). Every dashed-UUID
value — the transient playback identifiers (`Player.playbackId`,
`Player.playbackSessionId`) — is replaced with `<redacted-uuid>`, keeping
tracked files free of dashed UUIDs (the Phase 6 fixtures convention). The
plex.tv avatar URL (`User.thumb`) is kept verbatim: the established sanitize
convention treats `thumb`/`art` as non-secret, and the URL shape is part of
the captured wire shape. The root `MediaContainer` wrapper is kept so the
files decode as wire shapes. The secret sanitize pass re-runs at write time.

## The captures

| File | Endpoint | What it proves |
| --- | --- | --- |
| `sessions-live.json` | `GET /status/sessions` | A live session row is a full library `Metadata` item plus nested identity dicts: `User{id (String), thumb (absolute plex.tv avatar URL), title}`, `Player{state, userID (Int), device, platform, product, …}`, `Session{id, bandwidth, location}`. **Attribution rides in the row** — no separate lookup needed for "watching now". Captured mid-playback: one session (User B on Plex for Android (TV), movie 20042, `viewOffset`/`duration` present). |
| `sessions-history.json` | `GET /status/sessions/history/all?X-Plex-Container-Start=0&X-Plex-Container-Size=50` | Per-user watch history: 50 rows of `totalSize: 881`. Each row carries `accountID` (Int — owner rows use the PMS-local id `1`; home-user rows use the user's plex.tv account id, e.g. User B `123456789`), `viewedAt` (Int epoch seconds), `historyKey`, `ratingKey`, `key` (`/library/metadata/{rk}` — deep-linkable), `thumb`, and episode context (`parentTitle`/`parentIndex`/`index`, `grandparentTitle`). Container keys: `Metadata`, `offset`, `size`, `totalSize`. |

## Verified server behavior (probe summaries, 2026-12-27)

These behaviors come from the run summaries of the probe commands
(`amberprobe sessions`, `amberprobe sessions-history
[--account-id N] [--start N] [--size N]`) and are reproducible against the
lab server; raw run logs were not published.

- **Ordering:** rows page **ascending** by `viewedAt` (oldest first). A
  tail page (`--start 876 --size 5`) returned the newest rows (same-day
  `viewedAt`), confirming the newest rows live at the container's end.
- **`accountID` filter is server-honored:** `accountID=123456789` dropped
  `totalSize` 881 → 483 and returned only that home user's rows (the probe
  prints exactly what the server returned — no client-side filtering).
- **`/status/accounts`** (community-guessed account-id→name map) answered
  **404** on 1.43.6.11212 — it does not exist. Account→name attribution
  instead uses the home-users listing (`PlexCloudClient.homeUsers`,
  Phase 0a-verified): home-user `id` values match history `accountID`s;
  the owner's rows (PMS-local id `1`) never match a home user, and the
  signed-in account owns the server.
- **Friends activity is not observable:** no public Plex API exists for it
  (research verdict 2026-12-27 — the plex.tv friends endpoint is retired;
  the official Activity Feed is internal cloud-only). Feed scope is the
  signed-in account's server users (user decision 2026-12-27).
