#!/bin/bash
# Synthetic, no-network regression for verify-dv-fixtures.sh.
set -u

TOOLS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/amberclad-dv-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/media"

cat > "$WORK/bin/ffprobe" <<'EOF'
#!/bin/bash
if [[ " $* " == *" -select_streams a "* ]]; then
  exit 0
fi
cat <<'PROBE'
[STREAM]
codec_name=hevc
codec_tag_string=hvc1
[STREAM_SIDE_DATA]
side_data_type=Dolby Vision configuration record
DOVI configuration record
dv_profile=8
dv_level=4
rpu_present_flag=1
el_present_flag=0
bl_present_flag=1
dv_bl_signal_compatibility_id=0
PROBE
EOF
cat > "$WORK/bin/shasum" <<'EOF'
#!/bin/bash
exit "${FAKE_SHASUM_STATUS:-0}"
EOF
chmod +x "$WORK/bin/ffprobe" "$WORK/bin/shasum"
printf 'synthetic media\n' > "$WORK/media/movie.mp4"
printf 'synthetic checksum\n' > "$WORK/media/movie.mp4.sha256sum"

output="$(PATH="$WORK/bin:$PATH" FAKE_SHASUM_STATUS=1 bash "$TOOLS_DIR/verify-dv-fixtures.sh" "$WORK/media" 2>&1)"
status=$?
if [[ $status -eq 0 ]] || ! grep -q 'checksum: MISMATCH' <<<"$output"; then
  echo "checksum mismatch was not rejected" >&2
  echo "$output" >&2
  exit 1
fi
if ! grep -q 'Summary: 0 DV-verified, 1 not-DV/mislabeled/checksum-failed, 1 checksum mismatches' <<<"$output"; then
  echo "checksum mismatch summary is incorrect" >&2
  echo "$output" >&2
  exit 1
fi

output="$(PATH="$WORK/bin:$PATH" FAKE_SHASUM_STATUS=0 bash "$TOOLS_DIR/verify-dv-fixtures.sh" "$WORK/media" 2>&1)"
status=$?
if [[ $status -ne 0 ]] || ! grep -q 'Summary: 1 DV-verified, 0 not-DV/mislabeled/checksum-failed, 0 checksum mismatches' <<<"$output"; then
  echo "valid synthetic DOVI/checksum case did not pass" >&2
  echo "$output" >&2
  exit 1
fi

echo "verify-dv-fixtures synthetic tests passed"
