# Watchlist fixtures

Sanitized wire-shape captures for the Plex account watchlist. All values are
synthetic placeholders while preserving the live field names/types observed on
2026-12-28 from `discover.provider.plex.tv` (API host moved from
`metadata.provider.plex.tv` in August 2025).

- `watchlist-page.json` — one `GET /library/sections/watchlist/all` page
  (`includeCollections=1&includeExternalMedia=1&includeGuids=1`,
  `X-Plex-Container-Start=0`, `X-Plex-Container-Size=2`). Pins the Discover
  `ratingKey` (24-char hash), `guid` (`plex://movie/<key>` / `plex://show/<key>`),
  absolute `metadata-static.plex.tv` artwork URLs, `Guid[]` external IDs, a
  nested `Media[]` tree whose `Part.id` is a **string** (provider metadata does
  not follow the PMS Int `PlexMedia` model; the client strips `Media` before
  decoding the grid item), and `userState: false`.

Live mutations verified on the same date with the owner token:
`PUT /actions/addToWatchlist?ratingKey=<discoverKey>` and
`PUT /actions/removeFromWatchlist?ratingKey=<discoverKey>` both answer
`200 {"MediaContainer":{"size":0}}`; list membership changed `561 → 562 → 561`.
A switched Plex Home managed profile token also read its own watchlist
(`200`, `totalSize: 0`). Tokens are never included in fixtures.
