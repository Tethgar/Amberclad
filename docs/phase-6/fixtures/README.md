# Phase 6 fixtures — live-probe captures (Step 16)

Sanitized response captures from the Phase 6 live-probe pass
(`AMBERCLAD_LIVE_PROBE=1`, `Tools/AmberProbe` against the lab PMS at
`<test-server>:32400`, **PMS 1.43.6.11212**, existing owner-only state). These
are the authoritative wire shapes the `/downloadQueue` models in
`Packages/AmbercladCore/Sources/PlexKit/PlexDownloadQueue.swift` were tightened
against, and the fixtures `PlexKitTests/PlexDownloadQueueTests.swift` decodes
directly (a missing/corrupt file fails the test — these files are the regression
guard for the model tightening). A later pass (D14, 2026-12-27) added three
evidence-only captures — see *D14 restricted-item captures* below.

**Sanitization.** Every file was scrubbed before landing here: no account JWT,
no full client identifier, no raw `X-Plex-*` values. The probe client is
referenced only by its 8-char `e27e00ea…` prefix (the Phase 0 convention). The
one transient server-assigned identifier — the `TranscodeSession.key`
(`/transcode/sessions/<uuid>`) in the processing capture — is **redacted** to
`<redacted-session-id>`: it belongs to a transcode session that cleanup deleted
(`GET /transcode/sessions` → `size: 0`), so it carries no analytical value, and
redacting it keeps tracked files free of dashed UUIDs. Everything else is a
true capture, verbatim.

## The captures

| File | Endpoint | What it proves |
| --- | --- | --- |
| `download-queue-create.json` | `POST /downloadQueue` | The queue id lives under `MediaContainer.DownloadQueue[0].id` — **not** under `id`/`ID`. The queue is stable across re-POSTs (id `1`); `status:"done"` rides at the queue level; `owner`/`itemCount` are internal queue fields; the server echoes the caller's `clientIdentifier` (redacted here). |
| `download-queue-add.json` | `POST …/add?keys=…` | The add answer is `MediaContainer.AddedQueueItems[{key, id}]`. The server hands out a **monotonic** item id (`2`); `key` is the library key `/library/metadata/1142`. |
| `download-queue-items-error.json` | `GET …/items` (macOS identity) | The platform-whitelist **refusal**: `status:"error"`, `error:"decisionError"`, and a `DecisionResult` carrying only `generalDecisionCode: 2004` ("Could not construct decision request"). No `TranscodeSession` — a refused decision never transcodes. |
| `download-queue-items-processing.json` | `GET …/items` (Windows identity) | A whitelisted platform gets a **successful** decision and a live transcode: the full `DecisionResult` trio (direct-play `3000` "no direct play video profile … av1", general `1001` "Conversion OK", transcode `1001`) plus a `TranscodeSession` mapping av1→h264 / opus→aac / mkv→mp4 under `context:"static"` (the offline-download context), with hardware vaapi decode/encode. Item id `3` — monotonic after item `2` was deleted (ids are never reused). |
| `download-queue-delete.json` | `DELETE …/items/{id}` | The delete answers **204 with an empty body** (`{status:204, bodyIsEmpty:true}`) — the client must treat it as success and never try to decode a body. |
| `entitlement-401.json` | media/entitlement probe (bad token) | The server's `401 Unauthorized` shape (HTML body) for an invalid bearer — the client maps 401/498 to `.tokenExpired`. |
| `entitlement-404.json` | media/entitlement probe (dead key) | The `404 Not Found` shape for a removed/nonexistent ratingKey (`999999999`). |
| `part-key-refresh.json` | `GET /library/metadata/1142` ×2 | Original-part **key stability**: the part key and its `updatedAt` are identical across two resolutions (`keysStable: true`) — the "re-resolve by ratingKey before using a part key" discipline (PLAN §6.2) holds for this item. |
| `part-range.json` | original-part Range probe | `Accept-Ranges: bytes`, **206 Partial Content**, `Content-Range` total matching `partSize` (1 533 410 819), an `ETag`, header-only bearer acceptance, and a SHA-256-consistent single-range probe (`bytes=0-0`). Mirrors the Phase 0 lab range evidence; supersedes nothing. |

## Two recorded gaps (never fabricated)

**DV Profile 5 server refusal — fixture-BLOCKED.** The probe library carries no
Dolby Vision Profile 5 item (the same reason D8 stays BLOCKED), so the server's
refusal shape for an untranscodable DV item could not be captured. The only
guard for this case remains the client-side block
(`DownloadsKit`'s `CompatibleQueuePolicy.isBlockedDolbyVisionProfile5`, applied
before any queue request), which is verified by unit tests using an inline
fixture. Do not invent a capture for it.

**Media-ready shape — PROVISIONAL.** Within the bounded capture window (8 poll
rounds) the transcode never finished, so the 2xx *ready* media response (the
bytes / url shape) was **never observed**. What **was** observed: while the item
is still processing, the media endpoint answers **404** — not the 503 +
`Retry-After` the OpenAPI v1.2.5 sketch guessed. Evidence: the scrubbed
`download-queue-1142-windows.log` (staging) records `media probe -> HTTP 404`
on polls 0–7 while the item sat at `deciding`/`processing`. The model maps both
404 and 503 to `.backpressure` and keeps polling on the status cadence; the
2xx-ready path stays provisional until a capture actually completes a transcode.

## Item-id monotonicity

Across the two runs the server's item ids strictly increase — macOS add → `2`,
Windows add → `3` — and a deleted id is never reused (the queue id stays `1`
throughout). `PlexKitTests` pins this sequence so a future shape drift that
reintroduces id reuse fails loudly.

## D14 restricted-item captures (2026-12-27)

Three sanitized captures from the D14 probe pass (same gating and
token discipline — the switch/per-user tokens stayed memory-only, never printed or
persisted). Unlike the Step 16 captures above, these are **evidence, not test inputs**
(no `PlexKitTests` decode). They evidence the SMOKE D14 restricted-item subcase using
managed user **Test** (`restricted=yes`; "Older Kid" rating restriction; TV-Shows-only
library access):

| File | Probe | What it proves |
| --- | --- | --- |
| `home-users.json` | `home-users` | The account's five home profiles, sanitized (titles generalized, id prefixes redacted, admin/restricted/password/guest flags preserved): Owner (admin), User A + User B (non-admin, unrestricted), Guest (restricted guest), **Test (restricted)** — the D14 profile. |
| `as-user-6972.json` | `as-user 6972 --user Test` | **The D14 signal:** a Movies item ("5th Passenger") the restricted user cannot see — `GET library/metadata/6972` → **404** while the server resource stays visible (`serverVisibleToUser=true`, `userOwnedServer=false`). PMS answered 404 (not 403) for the restricted item — it hides existence; the engine maps 404 → `.remoteRemoved` (unit-covered). |
| `as-user-1142.json` | `as-user 1142 --user Test` | Positive control: a TV Shows item ("The Crossing") the same user **can** see (200) — the rating passes the Older Kid filter, so the 404 above is the library-access restriction. The `librarySectionUUID` in the body preview is redacted to `<redacted-section-uuid>` (tracked-files-free-of-dashed-UUIDs convention, same as `TranscodeSession.key`). |
