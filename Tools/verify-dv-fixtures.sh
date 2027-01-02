#!/bin/bash
# Amberclad Phase 0 — DV fixture verification gate.
# Usage: verify-dv-fixtures.sh <directory>
#
# Checks every media file in <directory> (recursively):
#   1. DOVI configuration record via ffprobe (dv_profile, dv_level, rpu/el/bl
#      present flags, BL compatibility id) — the ONLY accepted proof of DV.
#   2. Per-frame RPU presence (first 2 frames).
#   3. Audio codec summary (Atmos/E-AC-3 JOC shows as eac3; verify JOC separately).
#   4. Jellyfin .sha256sum sidecar checksums when present next to the file.
# A file with no DOVI side data is reported MISLABELED-HDR10 (or NOT-DV),
# regardless of its filename.
set -u

DIR="${1:-}"
if [[ -z "$DIR" || ! -d "$DIR" ]]; then
  echo "usage: $0 <directory-with-media-files>" >&2
  exit 2
fi
if ! command -v ffprobe >/dev/null 2>&1; then
  echo "error: ffprobe not found (brew install ffmpeg)" >&2
  exit 2
fi

DOVI_TO=""
if command -v dovi_tool >/dev/null 2>&1; then
  DOVI_TO="dovi_tool"
elif [[ -x ./dovi_tool/target/release/dovi_tool ]]; then
  DOVI_TO="./dovi_tool/target/release/dovi_tool"
elif [[ -x ./dovi/dovi_tool/target/release/dovi_tool ]]; then
  DOVI_TO="./dovi/dovi_tool/target/release/dovi_tool"
fi

pass=0; fail=0; skipped=0; checksum_fail=0
echo "== DV fixture verification: $DIR =="
echo "dovi_tool: ${DOVI_TO:-not found (P7 EL detail will be skipped)}"
echo

while IFS= read -r -d '' f; do
  echo "---- $(basename "$f")"
  file_failed=0

  # Jellyfin checksum sidecar
  if [[ -f "$f.sha256sum" ]]; then
    if (cd "$(dirname "$f")" && shasum -a 256 -c "$(basename "$f").sha256sum" >/dev/null 2>&1); then
      echo "  checksum: OK (.sha256sum)"
    else
      echo "  checksum: MISMATCH — do not use this file"
      file_failed=1
      checksum_fail=$((checksum_fail+1))
    fi
  fi

  # DOVI configuration record
  sd="$(ffprobe -v error -show_entries stream=codec_name,codec_tag_string \
        -show_entries stream_side_data_list -select_streams v "$f" 2>/dev/null)"
  if grep -q "DOVI configuration record" <<<"$sd"; then
    profile="$(grep -o 'dv_profile=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    level="$(grep -o 'dv_level=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    rpu="$(grep -o 'rpu_present_flag=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    el="$(grep -o 'el_present_flag=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    bl="$(grep -o 'bl_present_flag=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    compat="$(grep -o 'dv_bl_signal_compatibility_id=[0-9]*' <<<"$sd" | head -1 | cut -d= -f2)"
    vcodec="$(ffprobe -v error -select_streams v -show_entries stream=codec_name \
              -of default=nw=1:nk=1 "$f" 2>/dev/null | head -1)"
    echo "  DV: YES — profile=${profile:-?} level=${level:-?} rpu=${rpu:-?} el=${el:-?} bl=${bl:-?} bl_compat_id=${compat:-?} (video: ${vcodec:-?})"
    if [[ $file_failed -eq 0 ]]; then
      pass=$((pass+1))
    else
      fail=$((fail+1))
    fi

    # Per-frame RPU presence (first 2 frames); -show_entries frame=side_data_list
    # silently emits nothing on ffprobe 9.x — the full -show_frames dump is reliable.
    rpu_frames="$(ffprobe -show_frames -select_streams v \
                  -read_intervals "%+#2" "$f" 2>/dev/null | grep -c "side_data_type=Dolby Vision RPU" || true)"
    echo "  per-frame RPU (first 2 frames): ${rpu_frames} hit(s)"

    # P7 EL detail via dovi_tool when available
    if [[ -n "$DOVI_TO" && "${profile:-}" == "7" ]]; then
      echo "  dovi_tool extract-rpu (P7 EL/MEL detail):"
      "$DOVI_TO" extract-rpu "$f" 2>&1 | sed 's/^/    /' | head -20 || echo "    (extraction failed — check container/EL manually)"
    fi
  else
    echo "  DV: NO DOVI configuration record — treat as NOT DV (mislabeled HDR10/SDR risk)"
    file_failed=1
    fail=$((fail+1))
  fi

  # Audio summary
  audio="$(ffprobe -v error -select_streams a \
            -show_entries stream=codec_name,channels,channel_layout \
            -of csv=p=0 "$f" 2>/dev/null)"
  if [[ -n "$audio" ]]; then
    echo "  audio: $(tr '\n' ';' <<<"$audio")"
  else
    echo "  audio: (none)"
    skipped=$((skipped+1))
  fi
  echo
done < <(find "$DIR" -type f \( -iname '*.mp4' -o -iname '*.mkv' -o -iname '*.mov' -o -iname '*.m4v' -o -iname '*.hevc' \) -print0 | sort -z)

echo "== Summary: $pass DV-verified, $fail not-DV/mislabeled/checksum-failed, $checksum_fail checksum mismatches, $skipped video-only =="
echo "Only DV-verified files with a matching expected dv_profile and valid checksum join the matrix."
[[ $fail -eq 0 && $checksum_fail -eq 0 && $pass -gt 0 ]]
