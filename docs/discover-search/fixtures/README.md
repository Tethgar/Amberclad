# Discover catalog-search fixtures

Sanitized wire-shape captures for Plex's global catalog (Discover) search —
the query behind app.plex.tv search for titles that may not be on your
server — captured live 2026-12-29 from
`GET https://discover.provider.plex.tv/library/search`. Field names/types
are live-observed; results are public catalog data (TMDB/metadata artwork
URLs, Plex catalog GUIDs) and carry no token, server-address, or
account-identifier values; the round-trip capture additionally includes the
querying account's aggregate watchlist counts and membership timestamps.

Request shape for every capture: `GET /library/search` with `query`,
`searchTypes=movies,tv`, `searchProviders=discover,PLEXAVOD`, `limit`,
`Accept: application/json`, and the account's plex.tv token in the
`X-Plex-Token` header only (except the anonymous run below). Each fixture
wraps the capture in a probe summary; the raw wire shape lives under the
`response` key as the `MediaContainer` **contents** (the probe unwrapped the
outer `MediaContainer` envelope).

- `discover-search-dune.json` — canonical capture (`limit=20`, token run).
  `response`: `MediaContainer{identifier:"tv.plex.provider.discover", size
  (group count), suggestedTerms[], SearchResults:[{id:"external",
  title:"More Ways To Watch", size, SearchResult:[{Metadata, score}]}]}`.
  Result `Metadata`
  fields: `Genre[], addedAt, art, duration, guid ("plex://movie/<24-hex>" /
  "plex://show/<24-hex>"), key, originallyAvailableAt, ratingKey (the same
  24-hex value), slug, source, thumb, title, type, year`. There is no
  `summary`, `rating`, `Guid[]`, or `Media[]` — this is the complete search
  result metadata.
- `discover-search-dune-no-token.json` — same query without `X-Plex-Token`:
  `HTTP 200`, identical shape. The search read tolerates anonymous access;
  the app still sends the profile token (header-only) for consistency with
  the watchlist client.
- `discover-search-dune-limit5.json` — `limit=5` returns **10** results:
  the limit floor is 10.
- `discover-search-dune-container-start20.json` — `X-Plex-Container-Start=20`
  returns the same first 20 items in the same order: container pagination is
  ignored; `limit` is the only lever.
- `discover-search-dune-include-metadata.json` — `includeMetadata=1` yields
  byte-identical `Metadata`: no enrichment; the parameter is a no-op.
- `discover-search-dune-roundtrip.json` — watchlist-consumption evidence.
  The first result's `ratingKey` ("Dune" 1984) was used directly against
  the watchlist actions with the owner token (captured 2026-12-29 after the
  probe's net-zero guard and numeric-`watchlistedAt` parse fixes):
  `PUT /actions/addToWatchlist?ratingKey=…` → `200 {"MediaContainer":{"size":0}}`
  and list `totalSize` `<N>` → `<N+1>`; `GET /library/metadata/<key>/userState`
  then shows `UserState[0].watchlistedAt` (numeric epoch);
  `PUT /actions/removeFromWatchlist?ratingKey=…` → `200` and the count
  returned to `<N>` with `watchlistedAt` absent (net-zero). The probe summary
  records `watchlistedAfterAdd: true` / `watchlistedAfterRemove: false` and
  `skippedAlreadyWatchlisted: false` (the guard skips both mutations when
  the item is already watchlisted). This confirms the catalog-search
  `ratingKey` **is** the watchlist Discover key — no lookup step is needed.

Same-session notes: `searchProviders=PLEXAVOD` alone answers
`400 {"Error":{"error":"Bad Request","message":"Invalid value provided for
searchTypes or searchProviders!"}}` — the value must begin with `discover`.
Across four test queries only the `external` ("More Ways To Watch") group
ever appeared; the AVOD `plex` ("Free On Demand") group was never observed,
so clients should request `discover,PLEXAVOD` and pass through whatever
groups arrive. Tokens are never included in fixtures.