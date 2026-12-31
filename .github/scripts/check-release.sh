#!/usr/bin/env bash
set -euo pipefail

server_id="${SERVER_ID:-2011}"
display_name="${DISPLAY_NAME:-GrowtopiaAgain}"
api_base="https://backup.gtps.cloud/api/growbuildo/download/${server_id}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"

work_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/growtopiaagain-watch"
mkdir -p "$work_dir"

log() { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

latest_file="$work_dir/latest-release.json"
latest_error="$work_dir/latest-release.err"
declare -A latest_size=()

if gh api "repos/${repo}/releases/latest" >"$latest_file" 2>"$latest_error"; then
  latest_size[android]=$(jq -r --arg name "${display_name}.apk" '.assets[]? | select(.name == $name) | .size // empty' "$latest_file" | head -n1)
  latest_size[windows]=$(jq -r --arg name "${display_name}.zip" '.assets[]? | select(.name == $name) | .size // empty' "$latest_file" | head -n1)
elif grep -q 'HTTP 404' "$latest_error"; then
  log "No previous release exists; checking available builds."
  latest_size[android]=""
  latest_size[windows]=""
else
  cat "$latest_error" >&2
  exit 1
fi

changed=false
reasons=()

for platform in android windows; do
  headers_file="$work_dir/headers-${platform}.txt"
  url="${api_base}/${platform}"
  rm -f "$headers_file"

  # Abort after reading response headers; the file itself is never downloaded here.
  code=$(curl -sS --max-filesize 1 --max-time 15 -D "$headers_file" \
    -o /dev/null -w '%{http_code}' "$url" 2>/dev/null) || true

  if [[ "$code" != "200" ]]; then
    log "[${platform}] not ready / unavailable (HTTP ${code:-no response}); will check again."
    continue
  fi

  remote_size=$(grep -i '^content-length:' "$headers_file" 2>/dev/null | tail -n1 | tr -d '\r' | awk '{print $2}' || true)
  if [[ ! "$remote_size" =~ ^[0-9]+$ ]]; then
    log "[${platform}] server did not provide Content-Length; will check again."
    continue
  fi

  previous_size="${latest_size[$platform]:-}"
  if [[ -z "$previous_size" || "$remote_size" != "$previous_size" ]]; then
    changed=true
    reasons+=("${platform}: ${previous_size:-no release} -> ${remote_size} bytes")
  else
    log "[${platform}] unchanged (${remote_size} bytes)."
  fi
done

if [[ "$changed" == "true" ]]; then
  log "New build detected: ${reasons[*]}. Triggering the publisher workflow."
  gh api --method POST "repos/${repo}/dispatches" -f event_type=growbuildo-update
  log "Publisher dispatch accepted by GitHub."
else
  log "No new build detected."
fi
