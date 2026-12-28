# Activity increment — server-user activity feed (History tab replacement)

**Date:** 2026-12-27. **Scope:** the user-approved five-step plan (2026-12-27): replace the
local History tab with a server-activity feed — **Watching now** (`GET /status/sessions`) plus
per-user **Recently watched** (`GET /status/sessions/history/all`) — over the users of the
signed-in account's server, then close out with docs and gates.

**Status:** Step 0 (probe commands + wire captures) landed; Step 1 (PlexKit
activity client + published fixtures) landed; Step 2 (Activity tab UI, route
swap, `HistoryView` removal) landed; Steps 3–4 (this close-out + final gates)
land as the increment-closing commit. `swift test` **671 green, 0 failures** (PlexKit 98 =
81 baseline + 17 activity tests); `xcodebuild` Debug builds with **zero Swift compiler
warnings** (app target; the pre-existing test-target warnings from earlier phases remain
unchanged and out of scope — a separate cleanup is proposed). The feed was verified live
against the lab server (PMS 1.43.6.11212) on 2026-12-27.

## 1. What landed, by step

### Step 0 — probe commands and wire captures

- `Tools/AmberProbe`: read-only, non-gated `sessions` and `sessions-history [--account-id
  N] [--start N] [--size N]` commands (full authenticated JSON, no 4000-byte truncation).
  Publication composition: root `MediaContainer` kept, network addresses omitted, dashed-UUID
  values and full Plex client identifiers (`<16-hex>-com-plexapp-*`) redacted, secret sanitize
  pass re-run at write time.
- Two live captures published under [fixtures/](fixtures/README.md): `sessions-live.json`
  (attribution embedded per row) and `sessions-history.json` (50-row ascending page,
  `totalSize` 881). Verified server behaviors: ascending paging, server-honored `accountID`
  filter (881 → 483), `/status/accounts` → 404 (does not exist).

### Step 1 — PlexKit activity client

- `PlexKit/PlexActivity.swift`: typed models (`PlexActivitySession`/`User`/`Player`/`Session`
  info, `PlexActivityHistoryRow`/`Page`) and the read-only client surface
  (`activitySessions()`, `activityHistory(start:size:accountID:)`,
  `recentActivityHistory(size:accountID:)` = totalSize probe + last full page, two GETs).
  Tolerant id scalars (`accountID`/`userID`/`User.id` String-or-Int → String;
  `librarySectionID` String-or-Int → Int); pure helpers: attribution resolver, deterministic
  newest-first ordering, last-page paging with clamped page size.
- `PlexKitTests/PlexActivityTests.swift`: 17 tests pinning the published captures, fixture
  hygiene (no dashed UUIDs / client identifiers / IPs / tokens), tolerant scalars, the
  resolver table, ordering/paging edges, the two-GET recent flow + size clamp, session-row
  identity uniqueness, and bearer-header-only discipline.
- Resolver semantics (refined during verification): home-user ids match `PlexHomeUser.id`;
  the observed PMS-local owner id `1` resolves to `.you`; **any other unmatched or missing id
  is `.unknown`** — a shared-server or stale-listing row is never mislabeled as the signed-in
  user.

### Step 2 — Activity tab UI

- `Amberclad/Views/ActivityView.swift`: **Watching now** (15 s light poll while visible) and
  **Recently watched** (newest-first via `newestFirst`; Load more steps an `oldestStart`
  offset by exact page size, dedupe by row identity (`historyKey`; composite fallback)); rows deep-link to the item page;
  attribution byline (name text + initials chip — the name text also carries VoiceOver);
  inline error rows surface stale-data failures next to the rows they failed to replace,
  with honest retry labels; Refresh disabled while a Load-more is in flight.
- `Route.history` → `Route.activity`; sidebar row becomes Activity (`person.2`);
  `HistoryView.swift` deleted. **Option A** (user decision 2026-12-27): full UI replacement —
  the local history *recording* machinery (`SyncCoordinator.historyItems/deleteHistoryEntry`,
  `AppState` history actions, SyncKit) stays dormant and untouched, per the sync-adjacent
  project rule.

### Steps 3–4 — close-out and gates

- This document + a README progress section; final gates (package tests, zero-warning build)
  and an independent verifier pass on the combined increment diff; closing commit after user
  confirmation.

## 2. Wire truth

The authoritative shapes and verified behaviors live in
[fixtures/README.md](fixtures/README.md); the decoding contract lives in
`PlexKit/PlexActivity.swift`'s header doc. Key facts: sessions rows carry embedded
`User{id, thumb, title}` + `Player{state, userID, device, platform, product}` +
`Session{id, …}`; history rows carry `accountID` (owner rows use the PMS-local id `1`, home
users their plex.tv account id) and `viewedAt` epoch seconds; the history container pages
**ascending** with `totalSize`, so the newest rows sit at the container's end.

## 3. Decisions, simplifications and limitations

- **Scope is server users only.** Plex exposes no public friends-activity API (research
  verdict 2026-12-27: the plex.tv friends endpoint is retired; the official Activity Feed is
  internal cloud-only). Never build on fabricated/unverified wire shapes.
- **v1 simplifications (approved with the plan):** initials user chips — no plex.tv avatar
  fetches; newest ~100 history rows with Load more.
- **Load-more gap (documented in code):** rows landing server-side between loads leave a
  small gap until the next full Refresh; dedupe keeps list identity stable.
- **Page-size assumption:** contiguity assumes the server honors `X-Plex-Container-Size`
  exactly (page-size honoring is capture-verified only for size 50; the size-100 page was
  issued and rendered live on 1.43.6 but its exact honoring was not capture-verified).
- **Owner-id observation:** `ownerAccountID = "1"` is the PMS-local owner id observed on
  1.43.6.11212; on a server where owner history rows carry another local id, owner rows
  degrade to `.unknown` — the safe direction (never misattributed).
- **Polling:** only Watching now polls (15 s); history refreshes on appear and on manual
  Refresh. The feed is read-only — nothing here writes sync or watch state.

## 4. Verification

- **Per-step gates:** full `swift test` (baseline 654 → 671 with the 17 activity tests),
  zero-warning `xcodebuild` with real recompilation, independent verifier passes. Step 1:
  round 1 FAIL (stray `try` warnings masked by a stale incremental build, a false README
  redaction claim, session-id collision) → fixed → PASS-with-minors, minors folded. Step 2:
  round 1 FAIL (unsurfaced error state, stale doc reference, VoiceOver-invisible session
  attribution, strandable Load-more gate) → fixed → PASS-with-minors; residuals folded
  (Refresh disabled during in-flight Load-more; honest retry label).
- **Live UI (2026-12-27):** Activity tab rendered against the lab server — live 882-row
  feed newest-first with correct attribution ("User B" via home-user match),
  episode lines, relative times and posters; "Watching now" empty state correct (no active
  session at capture time — the sessions fixture's Android TV row was captured during the
  earlier Step 0/1 probe window).
- **Not live-exercised:** the Load-more scroll interaction and the inline-error path (no
  server outage simulated). Optional manual checks: click Load more once and confirm the
  next older 100-row page loads below the existing rows without duplicates; stop the server
  and click Refresh to see the inline error rows.

## 5. Open items

- Optional manual checks above (Load-more click, error-row rendering) fold into the next
  human/hardware session if desired.
- plex.tv avatar fetches for user chips remain out of scope until an authenticated wire
  shape is verified (same discipline as every other surface).
- Per-user filtering UI is out of scope for v1; the server-side `accountID` filter exists
  and is unit-covered for future use.