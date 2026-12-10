#!/usr/bin/env bash
# powermetrics-cycle.sh — the durable fix for the feed-leak bug.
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
# FEED LOCATION (2026-12-10, audit N04): /Library/Caches/watt/powermetrics.plist, in a root-owned
# directory — not /tmp, where any local user could pre-establish the inode a root process writes
# into. The feed itself is 640 root:admin so power telemetry is not world-readable.
#
# INSTALL (root, one time) — replaces /Library/LaunchDaemons/com.watt.powermetrics.plist:
#   sudo bash <repo>/scripts/install-cycle-paste.sh   (does all of the below)
# or by hand:
#   1. cp scripts/powermetrics-cycle.sh /usr/local/sbin/powermetrics-cycle.sh && chmod 755 ...
#   2. mkdir -p /Library/Caches/watt && chown root:wheel /Library/Caches/watt && chmod 755 ...
#   3. write the plist (scripts/com.watt.powermetrics.plist), then:
#      launchctl bootout system <plist> ; launchctl bootstrap system <plist>
# A plist with ProgramArguments = /bin/bash, /usr/local/sbin/powermetrics-cycle.sh, 900.
#
# This script is NOT a replacement for the app: Watt reads the feed and refreshes its UI from it.
# Since 2026-12-10 Watt's in-app installer also prefers this wrapper when it is present.

set -uo pipefail

FEED="${FEED:-/Library/Caches/watt/powermetrics.plist}"
CYCLE="${1:-900}"

case "$CYCLE" in (*[!0-9]*|'') echo "cycle must be seconds (integer)" >&2; exit 2 ;; esac

# Root-owned directory for the feed (idempotent; no-op when already in place).
mkdir -p "$(dirname "$FEED")" && chown root:wheel "$(dirname "$FEED")" && chmod 755 "$(dirname "$FEED")"

echo "powermetrics-cycle: feed=$FEED cycle=${CYCLE}s"
while :; do
  # Fresh content before every start: offset 0 for the new process, no sparse inheritance.
  : > "$FEED"
  # 640 root:admin — the app (running as an admin user) reads it; other local users cannot.
  chown root:admin "$FEED" 2>/dev/null || chown root:wheel "$FEED" 2>/dev/null || true
  chmod 640 "$FEED" 2>/dev/null || true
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