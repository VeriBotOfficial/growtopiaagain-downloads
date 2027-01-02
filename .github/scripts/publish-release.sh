#!/usr/bin/env bash
set -euo pipefail

server_id="${SERVER_ID:-2011}"
display_name="${DISPLAY_NAME:-GrowtopiaAgain}"
api_base="https://backup.gtps.cloud/api/growbuildo/download/${server_id}"
page_url="https://dash.gtps.cloud/how-to-play/${server_id}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"

work_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/growtopiaagain-release"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$work_dir"

log() { printf '%s\n' "$*"; }
summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
  fi
}

declare -A asset_name=(
  [android]="${display_name}.apk"
  [windows]="${display_name}.zip"
)
platforms=(android windows)

# The site first polls ?status=1: 202 while preparing, 200 when ready,
# 404 when the build is temporarily unavailable. If it never reports ready,
# still attempt the direct download (it can serve a built file regardless).
wait_until_ready() {
  local platform="$1"
  local url="${api_base}/${platform}"
  local status_url="${url}?status=1"
  local headers_file="$work_dir/headers-status-${platform}.txt"
  local body_file="$work_dir/body-status-${platform}.json"
  local deadline=$((SECONDS + 600))
  local code retry_after

  while (( SECONDS < deadline )); do
    code=$(curl -sS --max-time 60 -D "$headers_file" -o "$body_file" -w '%{http_code}' "$status_url" || true)
    case "$code" in
      200)
        log "[${platform}] build is ready"
        return 0
        ;;
      202)
        retry_after=$(grep -i '^retry-after:' "$headers_file" 2>/dev/null | tail -n1 | tr -d '\r' | awk '{print $2}' || true)
        [[ "$retry_after" =~ ^[0-9]+$ ]] || retry_after=5
        (( retry_after < 1 )) && retry_after=1
        (( retry_after > 30 )) && retry_after=30
        log "[${platform}] build is preparing; retrying in ${retry_after}s"
        sleep "$retry_after"
        ;;
      *)
        log "[${platform}] status endpoint returned ${code:-no-response} ($(cat "$body_file" 2>/dev/null || true)); retrying in 5s"
        sleep 5
        ;;
    esac
  done

  log "[${platform}] build did not report ready within 10 minutes; trying direct download"
}

# Read the remote file size without downloading the file. curl aborts with
# exit 63 as soon as it sees the Content-Length is larger than --max-filesize.
# Sets remote_size to the Content-Length, or empty if it could not be read.
get_remote_size() {
  local platform="$1"
  local url="${api_base}/${platform}"
  local headers_file="$work_dir/headers-size-${platform}.txt"
  local code

  remote_size=""
  rm -f "$headers_file"
  code=$(curl -sS --max-filesize 1 --max-time 15 -D "$headers_file" -o /dev/null \
    -w '%{http_code}' "$url" 2>/dev/null) || true
  if [[ "$code" != "200" ]]; then
    log "[${platform}] size probe: HTTP ${code:-no-response}"
    return 0
  fi

  remote_size=$(grep -i '^content-length:' "$headers_file" 2>/dev/null | tail -n1 | tr -d '\r' | awk '{print $2}' || true)
}

download_asset() {
  local platform="$1"
  local out="$2"
  local url="${api_base}/${platform}"
  local headers_file="$work_dir/headers-download-${platform}.txt"
  local attempt expected actual

  for attempt in 1 2 3; do
    rm -f "$out" "$headers_file"
    if curl -fsSL \
      --retry 3 --retry-all-errors --retry-delay 5 \
      --connect-timeout 30 --max-time 1800 \
      -D "$headers_file" -o "$out" "$url"; then
      expected=$(grep -i '^content-length:' "$headers_file" 2>/dev/null | tail -n1 | tr -d '\r' | awk '{print $2}' || true)
      actual=$(stat -c %s "$out")
      if [[ -z "$expected" || "$expected" == "$actual" ]]; then
        log "[${platform}] downloaded ${actual} bytes"
        return 0
      fi
      log "[${platform}] size mismatch (expected ${expected}, got ${actual}); retrying"
    else
      log "[${platform}] download attempt ${attempt} failed"
    fi
    sleep 10
  done

  log "[${platform}] download failed after 3 attempts"
  return 1
}

latest_file="$work_dir/latest-release.json"
latest_tag=""
declare -A latest_digest=()
declare -A latest_size=()

if gh api "repos/${repo}/releases/latest" > "$latest_file" 2> "$work_dir/latest-release.err"; then
  latest_tag=$(jq -r '.tag_name // empty' "$latest_file")
  for platform in "${platforms[@]}"; do
    latest_digest[$platform]=$(jq -r --arg name "${asset_name[$platform]}" \
      '.assets[] | select(.name == $name) | .digest // empty' "$latest_file" | head -n1)
    latest_size[$platform]=$(jq -r --arg name "${asset_name[$platform]}" \
      '.assets[] | select(.name == $name) | .size // empty' "$latest_file" | head -n1)
  done
elif grep -q 'HTTP 404' "$work_dir/latest-release.err"; then
  log "No existing release found"
else
  cat "$work_dir/latest-release.err" >&2
  exit 1
fi

# Cheap change detection: compare each remote file's Content-Length with the
# size of the asset in the latest release. Nothing is downloaded unless a size
# differs; after downloading, hashes are compared before publishing anything.
needs_check=false
reasons=()
for platform in "${platforms[@]}"; do
  get_remote_size "$platform"
  if [[ -z "$remote_size" ]]; then
    needs_check=true
    reasons+=("${platform}: size unavailable")
  elif [[ "$remote_size" != "${latest_size[$platform]:-}" ]]; then
    needs_check=true
    reasons+=("${platform}: ${latest_size[$platform]:-none} -> ${remote_size}")
  else
    log "[${platform}] size unchanged (${remote_size})"
  fi
done

if [[ "$needs_check" != "true" ]]; then
  log "Sizes match latest release ${latest_tag}; skipping download"
  summary "No change: file sizes match \`${latest_tag}\`."
  exit 0
fi

log "Size changed (${reasons[*]}); waiting for builds and downloading"
for platform in "${platforms[@]}"; do
  wait_until_ready "$platform"
done

for platform in "${platforms[@]}"; do
  download_asset "$platform" "$work_dir/${asset_name[$platform]}"
done

declare -A local_sha
for platform in "${platforms[@]}"; do
  local_sha[$platform]=$(sha256sum "$work_dir/${asset_name[$platform]}" | awk '{print $1}')
  log "[${platform}] sha256:${local_sha[$platform]}"
done

changed=false
for platform in "${platforms[@]}"; do
  if [[ "${latest_digest[$platform]:-}" != "sha256:${local_sha[$platform]}" ]]; then
    log "[${platform}] changed (latest release: ${latest_tag:-none}, digest: ${latest_digest[$platform]:-none})"
    changed=true
  else
    log "[${platform}] unchanged"
  fi
done

if [[ "$changed" != "true" ]]; then
  log "No new builds; latest release ${latest_tag} is up to date"
  summary "No new builds. \`${latest_tag}\` is up to date."
  exit 0
fi

# The version comes from Growbuildo.exe's Windows PE version resource, not from
# the previous release title or tag. Unzip just the exe from the downloaded
# Windows archive and read ProductVersion / FileVersion / VS_FIXEDFILEINFO.
zip_path="$work_dir/${asset_name[windows]}"
exe_path="$work_dir/Growbuildo.exe"
exe_entry=$(unzip -Z1 "$zip_path" | grep -iE '(^|/)Growbuildo\.exe$' | head -n1 || true)
if [[ -z "$exe_entry" ]]; then
  log "Could not find Growbuildo.exe inside ${asset_name[windows]}"
  exit 1
fi

rm -f "$exe_path"
unzip -p "$zip_path" "$exe_entry" > "$exe_path"
exe_version=$(python3 "$script_dir/exe-version.py" "$exe_path" | tr -d '\r\n')
if [[ ! "$exe_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  log "Invalid version read from ${exe_entry}: ${exe_version:-empty}"
  exit 1
fi

new_tag="v${exe_version}"
new_title="${display_name} ${new_tag}"
log "Growbuildo.exe version: ${exe_version} (${exe_entry}) -> ${new_tag}"

notes=$(cat <<EOF
Download the ${display_name} app for Android and Windows.

- **Android:** ${asset_name[android]} (\`sha256:${local_sha[android]}\`)
- **Windows:** ${asset_name[windows]} (\`sha256:${local_sha[windows]}\`)

Version ${exe_version} read from Growbuildo.exe.
Built automatically from ${page_url}
EOF
)

# Accept both v1.1.0 and 1.1.0 as the same version, so a manually created
# release without the v prefix still gets updated instead of duplicated.
existing_file="$work_dir/existing.json"
existing_error="$work_dir/existing.err"
existing_id=""
for candidate_tag in "v${exe_version}" "${exe_version}"; do
  if gh api "repos/${repo}/releases/tags/${candidate_tag}" > "$existing_file" 2> "$existing_error"; then
    new_tag="$candidate_tag"
    new_title="${display_name} ${new_tag}"
    existing_id=$(jq -r '.id // empty' "$existing_file")
    break
  elif grep -q 'HTTP 404' "$existing_error"; then
    continue
  else
    cat "$existing_error" >&2
    exit 1
  fi
done
if [[ -z "$existing_id" ]]; then
  log "No release exists for ${exe_version}"
fi

if [[ -n "$existing_id" ]]; then
  log "Release ${new_tag} already exists; updating its assets and notes"
  gh release upload "$new_tag" \
    "$work_dir/${asset_name[android]}" \
    "$work_dir/${asset_name[windows]}" \
    --clobber
  gh api --method PATCH "repos/${repo}/releases/${existing_id}" \
    -f name="$new_title" \
    -f body="$notes" \
    > /dev/null
  summary "Updated [\`${new_tag}\`](https://github.com/${repo}/releases/tag/${new_tag}) from Growbuildo.exe version \`${exe_version}\` with ${asset_name[android]} and ${asset_name[windows]}."
else
  log "Publishing ${new_tag}"
  gh release create "$new_tag" \
    "$work_dir/${asset_name[android]}" \
    "$work_dir/${asset_name[windows]}" \
    --title "$new_title" \
    --notes "$notes"
  summary "Published [\`${new_tag}\`](https://github.com/${repo}/releases/tag/${new_tag}) from Growbuildo.exe version \`${exe_version}\` with ${asset_name[android]} and ${asset_name[windows]}."
fi
