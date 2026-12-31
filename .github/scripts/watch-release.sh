#!/usr/bin/env bash
set -euo pipefail

# GitHub-hosted jobs have a six-hour maximum. End this session early and
# dispatch a successor so the watcher can keep polling without an external
# secret or a dependency on GitHub's delayed cron queue.
period_seconds=900
offset_seconds=420 # 7, 22, 37 and 52 minutes past each UTC hour.
session_seconds=$((350 * 60))
deadline=$(($(date +%s) + session_seconds))

run_check() {
  printf '\n===== Build check: %s =====\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  if ! bash .github/scripts/check-release.sh; then
    printf '[%s] Build check failed; the watcher will retry at the next interval.\n' \
      "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  fi
}

# Check immediately on startup, then align subsequent checks to the same
# 15-minute boundaries used by the backup schedule.
run_check

while true; do
  now=$(date +%s)
  if (( now >= deadline - 60 )); then
    break
  fi

  next_tick=$(( ((now - offset_seconds) / period_seconds + 1) * period_seconds + offset_seconds ))
  if (( next_tick >= deadline )); then
    break
  fi

  sleep_seconds=$((next_tick - now))
  printf '[%s] Next build check in %s seconds.\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$sleep_seconds"
  sleep "$sleep_seconds"
  run_check
done

printf '\n[%s] Watcher session finished cleanly; workflow will start its successor.\n' \
  "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
