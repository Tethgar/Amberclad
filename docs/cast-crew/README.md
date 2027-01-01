# Cast & crew fixtures — live-probe captures

Sanitized response captures from the cast & crew increment probe pass
(2026-12-31, read-only Python probes against the lab PMS, **PMS
1.43.6.11212**, owner-token state resolved from the plex.tv resources
endpoint, header-only `X-Plex-Token`). These are the authoritative wire
shapes the credits models in
`Packages/AmbercladCore/Sources/PlexKit/PlexCredits.swift` were built
against, and the fixtures `PlexKitTests` decode directly (a missing/corrupt
file fails the test — these files are the regression guard for the shapes).

The probes were **read-only**; nothing on the server was created, modified
or deleted.

**Sanitization.** No account JWT, no per-server token, no machine id, no
user/host names, no server file paths. The captures were fetched with
`?excludeElements=Media,Part` (the official element-filter lever — verified
live: the `Media` key is absent from the responses), which also keeps part
`file` paths out of the fixtures. The one remaining private field the
server embeds (`librarySectionUUID`) was stripped post-capture and the
re-scan is clean. Integer ratingKeys are kept because they are part of the
route keys the client composes (same convention as the other fixture sets);
person `tagKey` hex ids, `filter` values (`actor=<id>` etc.), and public
`metadata-static.plex.tv` headshot URLs are public catalog-agent data.
Person names/characters are public catalog data.

## The captures

| File | Endpoint | What it proves |
| --- | --- | --- |
| `library-metadata-movie-credits.json` | `GET /library/metadata/1169?excludeElements=Media,Part` | A movie's people arrays: `Role[]` 25 entries (`{filter, id, role, tag, tagKey, thumb?}` — 11 entries **without** `thumb`), `Director[]` 1, `Writer[]` 2, **`Producer[]` 7** (the crew array the official People table documents and local PMS emits). No `order` field on any entry (matches the community-measured behavior: local PMS does not emit it). |
| `library-metadata-episode-credits.json` | `GET /library/metadata/1142?excludeElements=Media,Part` | An **episode carries its own** `Role[]` (13), `Director[]` (1), `Writer[]` (2), `Producer[]` (2) — crew does not live only on the parent show. 5 entries without `thumb`. |

## Verified server behavior (probe summaries, 2026-12-31)

1. **`excludeElements=Media,Part` is honored** on the metadata route — the
   `Media` key is absent, which is why these captures contain no part/file
   data at all.
2. **`Producer[]` is real on this server** — every probed item carried 2–7
   producer entries; the official People table documents `Role`/`Producer`/
   `Director`/`Writer` as the four people arrays.
3. **`thumb` is optional on every array** — 6–11 entries per item lack it
   (writers/producers most often); the UI needs a no-photo fallback.
4. **No `order` field** was emitted on any entry of any probed item
   (officially documented as "Display order in cast list"; treat absence as
   "use server array order").
5. **No `GuestStar[]` array** — research (official spec + Plex Web bundle +
   python-plexapi + plx-native) found no such wire array; guest cast rides
   in `Role[]`. The client decodes no guest-star key.
6. **A natural crew∩crew duplicate exists in the movie capture**: Matt Reeves
   appears in both `Director[]` and `Writer[]` (same `tagKey`/`thumb`,
   different record `id`s) — the fixture exercises the merge dedupe
   end-to-end (one card at the director position). No cast∩crew overlap
   occurred in the probed items; that variant plus `thumb`/`tagKey`
   back-fill is pinned by synthetic unit tests (Plex Web dedupes on exact
   name, first position wins, missing fields back-fill across duplicates).

## Client mapping

- `PlexPersonCredit` decodes `{id, filter, tag, role, tagKey, thumb, order}`
  leniently (all optional; `role` maps to the display character).
  `PlexMetadata.director/writer/role` upgrade from name-only `PlexTag` to
  `[PlexPersonCredit]`, plus a new tolerant `producer` field.
- `PlexCreditsSupport.merged` composes the strip: cast first (server
  order), then Director → Writer → Producer; dedupe on exact person name
  with cast position winning and `thumb`/`tagKey` back-filled from the
  duplicate; nameless entries dropped. `label` yields the character for
  cast (when present) and the job title for crew.
- UI: `Amberclad/Views/DetailView.swift` `castCrewSection` — circular
  headshots through the existing token-free absolute-URL artwork path
  (`RemoteImage` → `remoteArtworkData`, HTTPS-only), initials-circle
  fallback when `thumb` is absent.
- Headshot URLs (`https://metadata-static.plex.tv/...`) are public and
  must **never** be sent with the PMS token (the remote-artwork branch
  already guarantees this).