#!/usr/bin/env bash
# cron_loop.sh — execution unit for sale-tracker's daily scrape.
#
# n8n (which was meant to own this schedule per n8n_workflow.json) is not
# installed on the deploy target, so this replaces it with the same
# sleep-loop pattern pricedrop's cron container uses: run once, sleep,
# repeat forever. Logs go straight to `docker compose logs scraper`.
#
# SCRAPE_INTERVAL_SECONDS defaults to 86400 (daily). Override in .env for
# testing (e.g. a short interval to see a second run without waiting a day).
set -euo pipefail

INTERVAL="${SCRAPE_INTERVAL_SECONDS:-86400}"
SERVICE_NAME="sale-tracker-scraper"
HEARTBEAT_FILE="${HEARTBEAT_FILE:-/app/data/heartbeat.json}"

# Heartbeat (2026-08-08): proof-of-work, not proof-of-life. Written after
# every run attempt with the real tail output of the scraper, so a checker
# script can tell "loop is iterating and doing real work" apart from
# "container is Up but the loop died/hung".
write_heartbeat() {
    python3 - "$SERVICE_NAME" "$HEARTBEAT_FILE" "$1" "$INTERVAL" "$2" <<'PYEOF'
import datetime
import json
import os
import sys

service, path, status, interval, detail = sys.argv[1:6]
payload = {
    "service": service,
    "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "status": status,
    "interval_seconds": int(interval),
    "detail": detail,
}
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(payload, f, indent=2)
os.replace(tmp, path)
PYEOF
}

echo "[cron_loop] starting — scraping every ${INTERVAL}s"

while true; do
    echo "[cron_loop] $(date -u '+%Y-%m-%dT%H:%M:%SZ') running run_scrapers.py..."
    if run_output=$(python3 run_scrapers.py 2>&1); then
        echo "$run_output"
        write_heartbeat "ok" "$(echo "$run_output" | tail -1)"
    else
        echo "$run_output" >&2
        echo "[cron_loop] run_scrapers.py exited non-zero — will retry next interval" >&2
        write_heartbeat "error" "$(echo "$run_output" | tail -1)"
    fi
    sleep "$INTERVAL"
done
