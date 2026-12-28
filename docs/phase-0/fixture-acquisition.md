# DV/Atmos/P7 fixture acquisition checklist

**Approved 2026-12-24 — full plan ①+②+③+④; user then ordered "Do the download and required work yourself" — agent downloads everything.** Sources researched by web-research (summary table in `docs/phase-0/LAB.md` § "DV/Atmos fixture sourcing"; live results in § "DV/Atmos fixture acquisition — agent-driven results").

**Status 2026-12-24: 13/17 files downloaded + DV-verified (FATE 6/6, Jellyfin 6/6, dvtest P5 Amaze 1/1 with Atmos).** **DEFERRED 2026-12-25 (user decision):** remaining downloads (dvtest P7-FEL, P7-MEL, P8.1 + Dolby `24fps.zip`; detached loop may still finish them — check `~/Downloads/AmbercladFixtures/download.log`), their verification, and the test-server upload/matrix all move to "completed later." Server upload was blocked on library access regardless.

Rules:

1. Download into a staging folder outside the repo (suggested: `~/Downloads/AmbercladFixtures/{jellyfin,fate,dolby,dovi,dvtest}/`).
2. **Verify every file before it joins the matrix** — mislabeled HDR10-as-DV is a real risk. Run `Tools/verify-dv-fixtures.sh <staging-dir>` from `~/Downloads/AmbercladFixtures` (needs `ffprobe` + optionally `./dovi/dovi_tool/target/release/dovi_tool`; Jellyfin checksum sidecars verified automatically). A file only counts as DV when ffprobe shows a **DOVI configuration record** (`dv_profile`, `rpu_present_flag`, …); HDR10 files have no `dvcC`/DOVI side data.
3. Upload verified files to the test server library (a dedicated `Fixtures` section is cleanest), rescan, then the agent re-checks DOVI fields from live metadata and runs the DV delivery-mode matrix (T05–T10). **Blocked: no SSH/SMB access to the volume behind `/media/Movies/...` on <test-server>.**
4. Licensing: Jellyfin set is **CC BY-SA 4.0** ("courtesy of Gnattu" — attribution required if anything is redistributed/published). FATE files: hosted for FFmpeg testing; `dv84.mov` provenance explicitly self-generated ("no copyright issue"). Dolby kit: ©2024 Dolby official test kit, **no open license text — local testing only, never redistribute**. dovi_tool: MIT. Wayback dvtest: informal license only ("no harm to share"), provenance claim unverified — **lab-only**.

## ① Jellyfin Test Videos — playable P5/P8.1/P8.4 (CC BY-SA 4.0, ~607 MB) — ✅ COMPLETE

Canonical host `repo.jellyfin.org` 403s default curl UAs — **browser User-Agent required** (mirror `syd1.mirror.jellyfin.org` documented as fallback, not needed).

| File | Size | URL (path + `.sha256sum` sidecar for each) | Verified |
| --- | --- | --- | --- |
| P5 1080p | ~48 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%201080p%20DV%20P5.mp4` | ✅ P5 L5 |
| P5 4K | ~158 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%204K%20DV%20P5.mp4` | ✅ P5 L9 |
| P8.1 1080p | ~46 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%201080p%20DV%20P8.1.mp4` | ✅ P8 compat-1 L5 |
| P8.1 4K | ~120 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%204K%20DV%20P8.1.mp4` | ✅ P8 compat-1 L9 |
| P8.4 1080p | ~51 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%201080p%20DV%20P8.4.mp4` | ✅ P8 compat-4 L5 |
| P8.4 4K | ~184 MB | `https://repo.jellyfin.org/test-videos/HDR/Dolby%20Vision/Test%20Jellyfin%204K%20DV%20P8.4.mp4` | ✅ P8 compat-4 L9 |

All six: SHA-256 sidecars OK, DOVI record matches filename, per-frame RPU. **Caveat confirmed: all six are video-only synthetic patterns (no audio tracks)** — video/RPU matrix value only. 8K variants exist but are unnecessary for the matrix.

## ② FFmpeg FATE suite — real P8.4 + P7 parser fixtures (~4.8 MB) — ✅ COMPLETE

| File | Size | URL | Verified |
| --- | --- | --- | --- |
| `dv84.mov` | ~3.5 MB | `https://fate-suite.ffmpeg.org/hevc/dv84.mov` | ✅ **Real P8.4 footage** (HLG compat id 4, 3.3 s/100 frames, **AAC stereo**, per-frame RPU) |
| `dovi-p5.mp4` | ~4.1 KB | `https://fate-suite.ffmpeg.org/mov/dovi-p5.mp4` | ✅ Synthetic P5 parser fixture |
| `dovi-p7.mp4` | ~8.8 KB | `https://fate-suite.ffmpeg.org/mov/dovi-p7.mp4` | ✅ P7 `el=1 bl=0` RPU variant |
| `dovi-p81.mp4` | ~3.8 KB | `https://fate-suite.ffmpeg.org/mov/dovi-p81.mp4` | ✅ Synthetic P8.1 parser fixture |
| `dovi-p7-hvce.mp4` | ~652 KB | `https://fate-suite.ffmpeg.org/mov/dovi-p7-hvce.mp4` | ✅ **Genuine dual-layer P7 `el=1`** compat 6 |
| `dovi-p7-hvce.mkv` | ~657 KB | `https://fate-suite.ffmpeg.org/mkv/dovi-p7-hvce.mkv` | ✅ **Genuine dual-layer P7 `el=1`**; dovi_tool `extract-rpu` works (399-byte RPU) |

dovi_tool rejects the .mov and its remuxes ("Invalid PPS index" — iPhone-derived `dv84.mov`); for those the ffprobe DOVI record + per-frame RPU is the gate. There is no P5 MKV in the current listing (dvtest P5 Amaze covers 4K60 P5 instead).

## ③ Dolby Vision Browser Test Kit — ✅ WORKAROUND FOUND (direct download impossible)

`ott.dolby.com` **403s every non-browser request** (CloudFront TLS-fingerprint block — even full browser headers and help pages fail); the in-app browser's file retrieval caps at 5 MiB, too small for the zips. Findings:

- The exact `UHD_DoVi_24fps_Profiles.zip` Wayback capture is itself a **403 — unavailable**.
- **`https://ott.dolby.com/browser_test_kit/source_mp4s/24fps.zip` (548 MB) IS archived** (200 capture, ts `20250614022156`) → download via `https://web.archive.org/web/20250614022156id_/https://ott.dolby.com/browser_test_kit/source_mp4s/24fps.zip`. Central-directory peek confirms official **"Patterns Of Nature" clips: P5, P8.1 (HDR10 base), P8.4 (HLG base) at SD/HD/FHD/UHD — every file with `DD+JOC-768Kbps` (Atmos)** + per-tier `license.txt`. Download in flight.
- Archived **clear-stream manifests** saved to `dolby/`: `clear-p5-24.mpd`, `clear-p5-24.m3u8`, `clear-p81-24.mpd` (pattern `ott.dolby.com/browser_test_kit/clear/{p5,p81,p84}/<fps>/{dash.mpd,master.m3u8}`). They confirm the kit layout: `audio/ec-3/16-JOC` (CHANNELS="16/JOC") + AAC fallback renditions, `dvh1.05.01/.03/.06` video. **Segments are not archived** — streaming-shape tests must remux the MP4s instead.
- No P7 in the kit. ©2024 Dolby Laboratories; local testing only.

## ④ P7 MEL/FEL — ✅ GAP CLOSED via Wayback dvtest (synthesis no longer needed)

CDX API proved the MakeMKV `dvtest/` files were archived with HTTP-200 captures through 2025 (makemkv.com itself now 404s the whole directory). Download pattern: `https://web.archive.org/web/<timestamp>id_/<original-url>` (raw file, no Wayback wrapper).

| File | Capture ts | Original size | Status |
| --- | --- | --- | --- |
| `P5_Dolby_Amaze.mkv` | 20250605011342 | 189 MB | ✅ **Verified: 56 s 4K60 `dvhe.05.09` BL+RPU (10-bit BL/12-bit VDR), per-frame RPU, E-AC-3 "Dolby Digital Plus with Dolby Atmos" — 5.1 bed + LFE bed channel @48 kHz** |
| `P7_FEL_GIJoe_The_Rise_of_Cobra.mkv` | 20250605011312 | 375 MB | ⏳ Downloading |
| `P7_MEL_GIJoe_The_Rise_of_Cobra.mkv` | 20240712052246 | 209 MB | ⏳ Downloading |
| `P81_GlassBlowing2_3840x2160@59_94fps_15200kbps.mkv` | 20250605011340 | 328 MB | ⏳ Downloading |
| `P4_LG_Dolby_Trailer_4K_Demo.mkv` | 20250523214801 | 240 MB | Skipped — P4 not in the delivery matrix |

dovi_tool synthesis (MIT) remains available as a fallback if any archive file fails verification. Informal license — **lab-only, never redistribute**.

## Verification (gate for the matrix)

- Automatic: `Tools/verify-dv-fixtures.sh <dir>` — per-file DOVI configuration record (`dv_profile`, `dv_level`, `rpu_present_flag`, `el_present_flag`, `bl_present_flag`, `dv_bl_signal_compatibility_id`), per-frame RPU presence (first 2 frames), audio codec summary, Jellyfin `.sha256sum` checks, dovi_tool P7 EL detail when available. **Run from `~/Downloads/AmbercladFixtures`.** (Fixed 2026-12-24: per-frame check now uses `-show_frames` + grep — ffprobe 9.1's `-show_entries frame=side_data_list` silently emits nothing.)
- Manual spot checks:
  - `ffprobe -v error -show_entries stream=codec_tag_string,codec_name -show_entries stream_side_data_list -select_streams v "file"` → expect `side_data_type=DOVI configuration record`
  - `ffprobe -show_frames -select_streams v -read_intervals "%+#2" "file" | grep "side_data_type=Dolby Vision RPU"` → expect hits
  - `mediainfo "file"` → definitive DV string (`Dolby Vision, Version 1.0, dvhe.05.09, BL+RPU, …`) + audio "Commercial name" (Atmos detection)
  - `dovi_tool extract-rpu "file"` (profiles 4/5/7/8) for P7 EL/MEL detail (`disable_residual_flag`, etc.) — works on MKV; rejects some .mov-derived files
- Pass criteria: DOVI record present **and** `dv_profile` matches the intended profile; P7 files additionally checked for EL presence. Anything without a DOVI record is treated as HDR10 regardless of filename.

## AetherEngine playback gate (per fixture, local file)

`PlaybackProbe --file <path> --seconds 18` (added 2026-12-24; `file://` load with empty headers — mirrors the offline-download path). First full proof: **Amaze → `videoFormat=dolbyVision`, `videoRoute=loopback`, `audioDelivery=streamCopy` (JOC passthrough), first frame <1 s, real-time 4K60, clean teardown.** Repeat for P7-FEL/P7-MEL (expect P7 handling per PLAN.md traits), P8.1, and Patterns Of Nature MP4s.

## Coverage map after acquisition (updated)

| Gate (Phase 0b checklist) | Covered by | Status |
| --- | --- | --- |
| DV file URL + loopback for P5/P8.1/P8.4 | Jellyfin set + FATE `dv84.mov` (real P8.4) + Amaze (real P5 4K60) | ✅ verified; AetherEngine loopback proven on Amaze |
| Plex Direct Stream HLS for DV MP4 | Jellyfin MP4s / Dolby Patterns Of Nature MP4s | ✅ files available; server upload blocked |
| E-AC-3 JOC (Atmos) copy | **Amaze (verified JOC bed)** + Dolby `24fps.zip` (all clips DD+JOC) | ✅ gap closed |
| P7 MEL/FEL → P8.1 (default traits, FEL policy) | **Wayback dvtest P7-FEL + P7-MEL (real files)**; dovi_tool synthesis as fallback | ⏳ downloading |
| P8.1 4K60 official signal | dvtest `P81_GlassBlowing2` (3840x2160@59.94) | ⏳ downloading |
| DV streaming shapes (HLS/DASH) | Kit manifests (structure) + remuxed MP4s (segments not archived) | ⚠️ degraded — remux path only |

**Remaining gaps:** DTS fixture samples (DTS bridge test), external sidecar subtitle fixtures (PGS/ASS/SRT), real streaming-segment DV shapes (Dolby segments not archived), and real-disc P7 FEL licensing (dvtest files are informal test signals — lab-only).
