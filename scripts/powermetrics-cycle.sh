#!/usr/bin/env bash
# powermetrics-cycle.sh — the durable fix for the /tmp/watt_powermetrics.plist leak.
#
# WHY THIS EXISTS (measured 2026-12-01, after the truncate was run): truncating the feed frees its
# blocks, but powermetrics keeps writing at its ORIGINAL file offset. The file then reads as sparse —
# 4.65 GB logical with only 192 MB allocated — and the allocated blocks start climbing again at the
# same ~2.7 GB/day, because every write past the old offset allocates fresh blocks. So neither
# `truncate -s 0` nor the app's own in-place truncation can bound it: the process's offset has to be
# reset, which means restarting powermetrics. This wrapper does that on a cycle, and truncates before
# each start so the new process begins at offset 0 whatever open flags powermetrics uses.
#
# Bounded size = cycle x write rate. 15 min x ~117 KB / 3 s ~= 35 MB. Raise the cycle and the ceiling
# rises with it; the Watt read loop tolerates the sub-second gap between cycles.
#
# INSTALL (root, one time) — replaces /Library/LaunchDaemons/com.watt.powermetrics.plist:
#   1. cp ~/watt/scripts/powermetrics-cycle.sh /usr/local/sbin/powermetrics-cycle.sh && chmod 755 ...
#   2. write the plist below, then: launchctl bootout system <plist> ; launchctl bootstrap system <plist>
# A plist with ProgramArguments = /bin/bash, /usr/local/sbin/powermetrics-cycle.sh, 900.
#
# This script is NOT a replacement for the app patch: the app still needs its timer so the UI keeps
# reading a fresh feed when the window is closed. The two fixes address different halves of the bug.
set -uo pipefail

FEED="${FEED:-/tmp/watt_powermetrics.plist}"
CYCLE="${1:-900}"

case "$CYCLE" in (*[!0-9]*|'') echo "cycle must be seconds (integer)" >&2; exit 2 ;; esac

echo "powermetrics-cycle: feed=$FEED cycle=${CYCLE}s"
while :; do
  # Fresh content before every start: offset 0 for the new process, no sparse inheritance.
  : > "$FEED"
  /usr/bin/powermetrics --samplers cpu_power,gpu_power,ane_power -f plist -i 1000 -o "$FEED" &
  pid=$!
  # Poll instead of one long sleep: if powermetrics dies early (crash), restart it at once
  # instead of leaving the feed empty for the rest of the cycle. launchd only watches THIS
  # script, so nothing else would bounce a dead powermetrics until the cycle ends.
  elapsed=0
  while [ "$elapsed" -lt "$CYCLE" ]; do
    sleep 5
    elapsed=$((elapsed + 5))
    kill -0 "$pid" 2>/dev/null || break
  done
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  sz=$(stat -f '%z' "$FEED" 2>/dev/null || echo 0)
  echo "$(date '+%F %T') cycle end: ${sz} bytes logical ($((sz / 1048576)) MB)"
done
