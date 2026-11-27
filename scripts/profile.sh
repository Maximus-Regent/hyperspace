#!/bin/bash
# Records the timing marks of the running Hyperspace while you use it, then prints a report.
#
#   scripts/profile.sh [seconds] [output folder]
#
# The recording starts at the first swipe or shortcut press, and runs for `seconds` (default 45) after it.
# It reads signposts from outside the app (see Sources/Hyperspace/Perf.swift), so it works on the signed,
# installed app, and it samples the CPU of WindowServer and Hyperspace once a second.
set -euo pipefail
cd "$(dirname "$0")/.."

DURATION="${1:-45}"
OUT="${2:-$(mktemp -d "${TMPDIR:-/tmp}/hyperspace-profile.XXXXXX")}"
mkdir -p "$OUT"

APP_PID="$(pgrep -x Hyperspace || true)"
[ -n "$APP_PID" ] || { echo "Hyperspace is not running." >&2; exit 1; }
WS_PID="$(pgrep -x WindowServer | head -1)"

/usr/bin/log stream --signpost --style ndjson \
    --predicate 'subsystem == "com.maximusregent.hyperspace" AND category == "perf"' \
    > "$OUT/signposts.ndjson" 2>/dev/null &
LOG_PID=$!
TOP_PID=""
cleanup() {
    kill "$LOG_PID" 2>/dev/null || true
    [ -n "$TOP_PID" ] && kill "$TOP_PID" 2>/dev/null || true
}
trap cleanup EXIT

echo "Recording. Swipe between your Spaces now (waiting up to 5 minutes for the first one)."
waited=0
until grep -qE '"signpostName":"(gesture\.(arm|begin)|key)"' "$OUT/signposts.ndjson" 2>/dev/null; do
    sleep 0.5
    waited=$((waited + 1))
    if [ "$waited" -ge 600 ]; then
        echo "No swipe in 5 minutes. Stopping." >&2
        exit 1
    fi
done

echo "First swipe seen. Recording for $DURATION s: slow drags, fast flicks, back and forth, shortcuts."
top -l "$DURATION" -s 1 -pid "$WS_PID" -pid "$APP_PID" -stats pid,command,cpu,mem > "$OUT/top.txt" 2>/dev/null &
TOP_PID=$!
sleep "$DURATION"
cleanup
trap - EXIT
sleep 0.5

/usr/bin/python3 -I "$(pwd)/scripts/profile_report.py" "$OUT" | tee "$OUT/report.txt"
echo
echo "Raw data: $OUT"
