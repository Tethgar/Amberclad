# Library filters & collections fixtures — live-probe captures

Sanitized response captures from the Step 3 library-work probe pass
(2026-12-31, read-only Python probes against the lab PMS, **PMS
1.43.6.11212**, owner-token state resolved from the plex.tv resources
endpoint, header-only `X-Plex-Token`). These are the authoritative wire
shapes the filter/collections models in
`Packages/AmbercladCore/Sources/PlexKit/PlexLibraryFilters.swift` were built
against, and the fixtures `PlexKitTests` decode directly (a missing/corrupt
file fails the test — these files are the regression guard for the shapes).

All probes were **read-only**; nothing on the server was created, modified
or deleted.

**Sanitization.** No account JWT, no per-server token, no machine id, no
`librarySectionUUID`, no file paths, no user/host names. Integer section
ids (1 = Movies, 2 = TV Shows) are kept because they are part of the route
keys the client composes (same convention as ratingKeys in the other
fixture sets). Genre/country/year values are public catalog data and are
kept per the Activity-fixtures convention. Response bodies are trimmed to
the load-bearing container keys and row fields; the root `MediaContainer`
wrapper is kept so the files decode as wire shapes.

## The captures

| File | Endpoint | What it proves |
| --- | --- | --- |
| `library-filters-movies.json` | `GET /library/sections/1/filters` | The server-driven field list: 28 `Directory[]` rows of `{title, filter, filterType (string\|integer\|boolean), key, type: "filter"}`. **`key` is the candidate-values route** (`/library/sections/1/genre`), not a child of `/filters` (`/filters/{field}` → 404). The apply parameter (`filter`) is unique within a section. Container keys: `size`, `identifier` (library plugin id), `title1`, `viewGroup: secondary`. |
| `library-filters-tv.json` | `GET /library/sections/2/filters` | 15 fields for shows; value-route `key`s carry a **query suffix** (`/library/sections/2/collection?type=2`) — clients must split path from query. Adds `network` and `unwatchedLeaves` (boolean) vs the movies field set. |
| `library-filter-values-genre.json` | `GET /library/sections/1/genre` | Candidate values: `Directory[]` rows of `{title, key, fastKey}` where `key` is the tag id (`"227"`) and `fastKey` is the server-assembled single-value apply route (`/library/sections/1/all?genre=227`). Year (60), decade (9) and country (41) value routes return the same shape (probe-verified; genre captured as the representative). |
| `library-filter-values-collection-empty.json` | `GET /library/sections/1/collection` | The collections **filter-value** route with zero materialized collections: `size: 0`, no `Directory` rows, `title2: "By Collection"` — server state, not an error. |
| `library-section-collections-empty.json` | `GET /library/sections/1/collections` | The collections **browse** route (documented as returning collection `Metadata[]` in the ratingKey space) with zero collections: a clean `MediaContainer` with `size: 0` and no `Metadata` rows. |
| `library-section-collections.json` | `GET /library/sections/1/collections` after a manual collection existed (2026-12-31) | Populated browse shape: `Metadata[]` rows with `ratingKey` (20638), `title`, `type: "collection"`, `subtype: "movie"`, `childCount` (3) and a **composite poster thumb** (`/library/collections/{rk}/composite/{epoch}?width=400&height=600` — server-relative, no host). |
| `library-filter-values-collection.json` | `GET /library/sections/1/collection` populated | The same collection as a **filter value**: `{title, key: "131861", fastKey: "/library/sections/1/all?collection=131861"}` — the tag-id space, distinct from the browse ratingKey (see the id-space test). |
| `library-collection-items.json` | `GET /library/collections/20638/items` (container paging) | Member browse: `size`/`totalSize` = 3 with plain movie `Metadata[]` rows in the server's natural order. |

## Verified server behavior (probe summaries, 2026-12-31)

1. **Values routes are the field `key`s, not `/filters` children.**
   `GET /library/sections/{id}/filters` → field definitions; each field's
   `key` → its candidate values. `GET
   /library/sections/{id}/filters/{field}` → **404**.
2. **Filter apply semantics** (on `GET /library/sections/1/all`, Movies):
   multiple values of ONE field comma-join and behave as a **union**
   (`genre=227,16` → 173 items vs 140 Action / 117 Adventure alone); the
   repeated-parameter form (`genre=227&genre=16`) is an **intersection**
   (84). Different parameters **AND** (`hdr=1&genre=227` → 88;
   `decade=2020&genre=227` → 47). Value ids and titles are equivalent
   (`genre=227` ≡ `genre=Action` → 140). Booleans apply as `field=1`
   (`hdr=1` → 216; `unwatched=1` → 349).
3. **Boolean value routes return no rows** — their `size` is the match
   count (`GET /library/sections/1/unwatched` → `size: 349`, zero entries).
4. **`duplicate=1` is a real apply parameter** (Movies: one duplicate
   title; TV: one duplicate show) while `duplicates=1` is silently ignored
   (full 353-item section). It is **not** part of the server field list,
   so the client offers it as a built-in row for movie/show sections.
5. **Collections state:** the Movies section has automatic collections
   **enabled** (`autoCollectionThreshold: 2`, `collectionMode: 2` — read
   from `GET /library/sections/1/prefs`, JSON `Setting[]` shape) yet zero
   collections existed at first probe: `sections/1/collections`,
   `sections/1/collection`, `sections/1/all?type=18` (size-0 count probe)
   and `library/all?type=18` all returned clean empties. Automatic
   collections materialize at library scan / metadata-refresh time and are
   **not retroactive**, so the empty state was expected until a refresh
   ran. A user-created **manual** collection (2026-12-31) then populated
   all three collections routes and confirmed the two id spaces: browse
   rows carry the ratingKey (20638) while the collection filter value
   carries the tag id (131861) — clients must not mix them. Member browse
   (`/library/collections/{ratingKey}/items`) pages like any metadata
   container and keeps the server's natural order.
6. **Dead ends (do not retry):** `/library/sections/{id}/filters/{field}`
   → 404; `/library/metadata/all?type=18` → 404 (the global count route is
   `/library/all?type=18`, no `/metadata` segment); the root `/library`
   MediaContainer has no `itemClusters` key; `/hubs?includeCollections=1`
   returned 10 hubs, none a collections hub (no collections exist).

## Client mapping

- `PlexLibraryFilterField` / `PlexLibraryFilterValue` decode the two list
  shapes; `PlexServerClient.splitFieldKey` keeps the TV `?type=2` suffix
  intact while routing values header-only.
- `PlexLibraryFilterSupport.applyQuery` composes selections exactly per
  §2: comma-joined tokens per field, `field=1` booleans, and the
  `duplicate=1` built-in.
- `sectionCollections` / `collectionItems` back the Collections browse;
  `collectionItems` deliberately sends **no** `sort` (members keep the
  server's natural collection order; the route had no populated collection
  to verify a sort param against at capture time).
- The collection **composite thumb** path carries its own
  `?width=&height=` query. `PlexImageLoader` splits the incoming path at
  the first `?` and merges the query items — the path's params win over the
  caller's resize params, which are appended only when the path query lacks
  them. Assigning such a path straight into `URLComponents.path`
  percent-encodes the `?` and the server 404s (placeholder artwork on the
  card); fixed 2026-12-31 and live-verified against the manual collection.
- UI: `Amberclad/Views/LibraryView.swift` (Collections chip + member
  browse, grid/list view types, filter button) and
  `Amberclad/Views/LibraryFilterPopover.swift` (server-driven fields with
  lazy per-field value loading).