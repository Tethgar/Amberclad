# Detail trailers & extras fixtures — live-probe captures

Sanitized response capture from the Step 4 probe pass (2026-12-31,
read-only Python probes against the lab PMS, **PMS 1.43.6.11212**,
owner-token state resolved from the plex.tv resources endpoint,
header-only `X-Plex-Token`). This is the authoritative wire shape the
extras models in
`Packages/AmbercladCore/Sources/PlexKit/PlexExtras.swift` were built
against, and the fixture `PlexKitTests` decodes directly (a missing/corrupt
file fails the test — this file is the regression guard for the shape).

The probe was **read-only**; nothing on the server was created, modified
or deleted.

**Sanitization.** No account JWT, no per-server token, no machine id, no
`librarySectionUUID`, no file paths, no user/host names. Integer ratingKeys
are kept because they are part of the route keys the client composes (same
convention as the other fixture sets). The `iva://` guid is the public
Internet Video Archive provider endpoint (wire truth for provider-hosted
clips), clip titles are public catalog data, and part keys are the
server-relative proxy paths the client loads. Unlike the library-filter
captures, this response is kept **full** — every clip row ships because the
row fields (subtype/extraType/Media/Part) are all load-bearing for the
playable/ordering policy.

## The capture

| File | Endpoint | What it proves |
| --- | --- | --- |
| `library-metadata-extras.json` | `GET /library/metadata/7881/extras` | The attached-extras route: `MediaContainer {identifier, size: 11, Metadata[]}` of `type: "clip"` rows with `subtype` (`trailer`/`interview`/`behindTheScenes`/`sceneOrSample`), numeric `extraType` (1/3/5/6 in the capture), `duration` (ms), server-relative `thumb`, `index`, and provider `guid`s of the form `iva://api.internetvideoarchive.com/2.0/DataService/VideoAssets({id})`. |

## Verified server behavior (probe summaries, 2026-12-31)

1. **The route exists and is per-item.**
   `GET /library/metadata/{ratingKey}/extras` returns the attached clips.
   There is no global clip listing worth using: `/library/all?type=19`
   returned a clean `size: 0` container for this library, so the per-item
   route is the supported surface.
2. **Provider-hosted clips arrive proxied.** The `iva://`-guided clips
   (Pass-gated CinemaTrailers/Internet Video Archive content) ship ordinary
   `Media[]`/`Part[]` rows whose part `key` is a server-relative PMS proxy
   path (`/services/iva/assets/{id}/video.mp4?fmt=4&bitrate=…`), with
   `protocol: "mp4"` and `premium: true` on the media (the Pass gate; the
   probing account holds Plex Pass). One clip carried 3 media variants
   (bitrates); the interview carried 1.
3. **Extras ratingKeys resolve like any metadata.**
   `GET /library/metadata/7882` (a trailer row from the capture) returns
   full `Media`/`Part` rows — which is why playback reuses the normal item
   path with no special wiring.
4. **Subtype/extraType pairing observed:** `trailer`↔1, `interview`↔3,
   `behindTheScenes`↔5, `sceneOrSample`↔6. `extraType` alone is not a
   complete taxonomy; both fields decode, and the label policy prefers
   `subtype` with `extraType` as fallback.

## Client mapping

- `PlexExtraClip` / `PlexExtrasResponse` decode the shape, reusing the
  lenient `PlexMedia`/`PlexPart` models (part `key` is the playability
  signal).
- `PlexExtrasSupport.playable` implements "ship whatever plays" (user
  decision 2026-12-30): only clips with at least one part carrying a key
  are offered. `ordered` puts trailers first, then behind-the-scenes,
  interviews, scenes, unknown last (stable by server `index`, then title).
  `label` feeds the row meta line.
- `metadataExtras(ratingKey:)` routes header-only like every server call.
- UI: `Amberclad/Views/DetailView.swift` (`trailersExtrasSection` +
  `ExtraCard`); tap plays through the normal `app.play(ratingKey:)` path.
  Clips never write watch state: `PlaybackCoordinator` suppresses the sync
  session and every sync event for `type == "clip"` (user decision
  2026-12-31), so trailers/scenes stay out of history and scrobbles.
