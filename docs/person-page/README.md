# Person-page fixtures — live-probe captures

Sanitized response captures from the person-page increment probe pass
(2026-12-31, read-only Python probes: **PMS 1.43.6.11212** for the local
route with the resolved server token; `discover.provider.plex.tv` for the
two cloud routes with the plex.tv **account JWT** — the people routes are
token-walled, a missing/invalid token 401s). Header-only `X-Plex-Token`
everywhere; no token, account id, server address, or host name appears in
these files. These are the authoritative wire shapes the models in
`Packages/AmbercladCore/Sources/PlexKit/PlexPersonClient.swift` decode
against, and the fixtures `PlexKitTests` decode directly (a missing or
corrupt file fails the test).

The probes were **read-only**; nothing on the server or account was
created, modified, or deleted.

## The captures

| File | Route | What it proves |
| --- | --- | --- |
| `discover-person-bio.json` | `GET https://discover.provider.plex.tv/library/people/{tagKey}` (account JWT, `Accept: application/json`) | The bio route returns `MediaContainer.Metadata[]` with ONE row: `title` (person name), `thumb` (absolute public headshot), `summary` (full biography), `bornAt`/`diedAt` (`"YYYY-MM-DD"` strings), `birthPlace`, `knownFor` (string), `CreditType[] {type, count, title}` (count-descending role summary — Producer 359 / Writer 195 / Director 43 / Actor 4 / Editor …), `External[] {id, source, sourceTitle, url}` (social links), plus `Image`, `key`, `slug`, `ratingKey`, `metadataId`, `type`. Unknown persons answer 200 with `totalSize: 0` (community-documented; not re-verifiable behind the token wall). |
| `discover-person-credits.json` | `GET …/library/people/{tagKey}/credits?X-Plex-Container-Start=0&X-Plex-Container-Size=100` (account JWT) | The container key is **`CreditGroup`** (verified live; the community DTOs also accept `Metadata`, so the decoder stays tolerant of both). Seven groups — Director(14), Producer(19), Writer(8), Actor(1), Appearances(9), Editor(1), Additional Credits(2) — each `{title, type, Credit[] {order, Metadata}}` (Metadata is a single object on the wire; the decoder also tolerates an array). Credit rows carry `art, key, originallyAvailableAt, publicPagesURL, ratingKey, slug, thumb, title, type, year` plus observed extras `imdbRatingCount` (most rows), `playableKey` (some groups), `skipChildren` (some groups) — the decoder is lenient; `ratingKey` is the **hex Discover id** (the join key for "on this server" badges), `thumb` absolute public, `type` movie/show. Group `type` values seen: director/producer/writer/actor/appeared/editor/other — treat as open strings, group by `title`. |
| `pms-person-media.json` | `GET {pms}/library/people/{tagKey}/media` (server token) | The local filmography route returns **full metadata rows** the app's existing `PlexMetadata` decoder handles: `title`, `type` (movie AND show rows in one capture), `year`, `ratingKey`, `originallyAvailableAt`, `duration`, `thumb` (server-relative `/library/metadata/{rk}/thumb/…`), `summary`, `studio`, `rating`, `librarySectionID/Key/Title`, `guid` (`plex://movie/<hex>` / `plex://show/<hex>` — an early probe misread this as null via a case-sensitive key lookup), trimmed `Role[]/Director[]/Writer[]` (**bare `{tag}` samples** — Let Me In's visible cast is truncated to 3 entries; the person's own credit lives server-side), `Genre[]/Country[]`. The row guid tails are the local↔global badge join keys — no full GUID-index scan needed on a person page. Part `file` paths were stripped post-capture (the only private field present). |

## Verified server behavior (probe summaries, 2026-12-31)

1. **Token wall on both Discover people routes** — no token → 401 "You must
   provide a token!"; invalid token → 401 "Invalid token". The older
   "answers unauthenticated" community note (measured 2026-07) is stale.
   The app always holds the account JWT when signed in; a missing/expired
   JWT degrades the page to PMS-only.
2. **Only `tagKey` navigates** — the hex person id (e.g.
   `5d77682de6d55c002040bab6`) works on both Discover routes and on the
   PMS `/media` route. Numeric person ids are **role-specific**
   (`actor=`/`director=`/`writer=` differ for the same human — the
   `docs/cast-crew/` movie fixture carries Matt Reeves as both
   `director=7208` and `writer=7209` with one shared tagKey), so the
   numeric id is never the navigation key.
3. **`GET /library/people/{tagKey}` (the PMS tag-record route) 404s for a
   tagKey** on this server — the route exists in the official spec but is
   not a reliable person-page input here; the app does not call it.
4. **`/media` is one cross-section request** — no per-section fan-out and
   no `?actor=` queries needed for a person page (those remain the
   browse-by-person levers). `viewGroup` is unreliable; group rows by
   `type`.
5. Episode/series context arrives via `parentTitle`/`grandparentTitle` on
   show-typed rows' episodes when present (this capture has show rows
   without episode expansion — the Detail route handles episodes).

## Client mapping

- `PlexPersonClient` (Discover host, account-JWT parameter, header-only
  token — same transport pattern as `PlexDiscoverSearchClient`):
  `personBio(tagKey:)` → `PlexPersonBio?` (nil on 200-empty; throws on
  401 so the caller can degrade), `personCredits(tagKey:)` →
  `[PlexPersonCreditGroup]` with `X-Plex-Container-Size: 100` and a
  bounded start-loop.
- `PlexServerClient.personMedia(tagKey:)` → `[PlexMetadata]` (existing
  decoder; server token).
- `PlexPersonSupport` pure policy: roles line = first two `CreditType`
  titles joined `", "` (Plex Web's rule), life line from UTC-pinned
  `yyyy-MM-dd` formatters (never shifts a calendar day by timezone),
  filmography most-recent-first per group after ratingKey dedupe
  (`originallyAvailableAt` then `year`), stable group order by first
  appearance.
- UI: `Amberclad/Views/PersonView.swift` behind `Route.person(tagKey:name:)`;
  `CastCrewCard` taps push the route when `tagKey` exists. "On this
  server" badges join global credit rows to the local `/media` rows via
  their `plex://` guid tails (`PlexPersonSupport.plexTailIndex`).