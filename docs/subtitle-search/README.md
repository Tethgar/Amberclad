# Subtitle-search fixtures — live-probe captures

Sanitized response captures from the Step 2 subtitle-search probe pass
(2026-12-30, read-only Python probes against the lab PMS, **PMS
1.43.6.11212**, owner-token state, header-only `X-Plex-Token`). These are
the authoritative wire shapes the subtitle-search models in
`Packages/AmbercladCore/Sources/PlexKit/` were built against, and the
fixtures `PlexKitTests` decode directly (a missing/corrupt file fails the
test — these files are the regression guard for the shapes).

The apply cycle was run **net-zero**: each `PUT` apply was followed by the
documented discard route, and the item's final stream list was verified to
contain only its original embedded tracks.

**Sanitization.** No account JWT, no per-server token, no machine/section
identifiers. OpenSubtitles release names (`title`,
`extendedDisplayTitle`) are replaced with synthetic `Sample.*` names (the
repo convention forbids scene/release tags in tracked files).
`librarySectionUUID` → `<redacted-section-uuid>`; `Part.file` →
`<omitted-file-path>`; the part-key change epoch → synthetic `1700000000`;
sidecar dialogue lines → `<redacted-dialogue>` (timecode/structure kept).
Public catalog data (movie title, `plex://` guid, ratingKey, stream ids) is
kept per the Activity-fixtures convention. The root `MediaContainer`
wrapper is kept so the files decode as wire shapes.

## The captures

| File | Endpoint | What it proves |
| --- | --- | --- |
| `subtitle-search-en.json` | `GET /library/metadata/{rk}/subtitles?language=en&hearingImpaired=0&forced=0` | Search results are `MediaContainer.Stream[]` rows: `id` (Int), `key` (`/library/streams/{id}` — the apply handle), `streamType` 3, `canAutoSync` false, `codec`/`format` (`srt`), `language`/`languageTag`/`languageCode` (`English`/`eng`/`eng`), `providerTitle` (`OpenSubtitles`), **`score` as a string**, `sourceKey`, `title` (release name), `displayTitle` (`English` / `English SDH`), `extendedDisplayTitle`, optional `hearingImpaired: true` on SDH rows. Container keys: `Stream`, `identifier` (`com.plexapp.plugins.library` — the library plugin id, not a machine id), `size`. |
| `subtitle-applied-part.json` | `GET /library/metadata/{rk}?includeExternalMedia=1` after a `PUT` apply (trimmed to the stream-relevant shell) | An applied search subtitle lands as a **part-level** stream (`Media[].Part[].Stream[]`), never at the Metadata level: same row fields plus `selected: true`, `canAutoSync: true`, `transient: "1"`, `userID`, `key`, and the release `title`. The installed stream carries a **new id** (candidate `228033` → installed `228036`). Embedded subtitle streams have no `title`/`key`/`transient` — installed search subs are identified by those fields. `Part.id` (10261) is the discard-route handle. |
| `subtitle-sidecar-sample.txt` | `GET /library/streams/{id}.{ext}` for an installed stream | The sidecar bytes are served directly: HTTP 200, `Content-Type: text/html`, body is the SRT text (structure kept, dialogue redacted). Decoders sniff the real format; the `.{ext}` suffix mirrors the stream `codec`. |

## Verified server behavior (probe summaries, 2026-12-30)

1. **Search requires a 2-letter `language`.** No `language` param → **400**
   (HTML body); 3-letter (`eng`) → **500**. `hearingImpaired`/`forced` are
   `0`/`1` params. Results are **not score-sorted** (observed order 6732,
   7067, 33032) — clients sort by `score` descending. A cold provider query
   exceeded a 25 s timeout once; warm queries returned in ~2–5 s, so the
   client needs a generous timeout plus a loading state.
2. **Apply is async.** `PUT /library/metadata/{rk}/subtitles?key=<urlencoded
   Stream.key>` → 200 with an empty body; the installed stream appeared at
   the part level after ~5 s (poll `GET .../library/metadata/{rk}?includeExternalMedia=1`
   and inspect `Media[].Part[].Stream[]`). The PUT does not report the
   installed stream id — clients match by `title`/`languageCode` (falling
   back to `title` alone) and may accept at most one newly-appeared
   `transient` stream after the PUT; a pre-existing unrelated `transient`
   stream must never stand in for the applied candidate.
3. **Discard is a part-selection PUT, not DELETE.**
   `PUT /library/parts/{partId}?allParts=1&subtitleStreamID=0` → 200 empty;
   the installed stream detached and vanished from the part's stream list.
   `DELETE /library/streams/{id}.{ext}` → **400** both while the stream was
   installed and after discarding it (the blob-store record persists; the
   detach route is part selection).
4. **Scope.** Documented for movie + TV libraries (OpenSubtitles.com-backed
   since 2023-12); the client gates the search affordance on the item type.

## Client activation note

Amberclad activates an applied subtitle **without a playback reload**: the
sidecar bytes (`/library/streams/{id}.{ext}`, fetched with the token in
request headers) are written to a sandbox temp file, and the local file is
registered with the engine's external-subtitle API
(`AetherEngine.addExternalSubtitleTrack`) — the token never reaches the
engine. The track publishes in `subtitleTracks` as an `isExternal` track
selectable through the normal subtitle menu.
