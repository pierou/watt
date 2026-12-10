#!/bin/bash
# DEPRECATED (2026-12-10, audit N03): the feed moved to /Library/Caches/watt/powermetrics.plist and
# the cycle wrapper bounds it, so there is nothing left to reclaim on a current install. Kept only
# for machines still running the pre-2026-12-10 /tmp daemon — run it once, then install the cycle
# wrapper (scripts/install-cycle-paste.sh) and delete this script.
#
# Reclaim /tmp/watt_powermetrics.plist — the root powermetrics feed Watt reads.
#
# WHY THIS EXISTS. The root LaunchDaemon runs
#   powermetrics --samplers cpu_power,gpu_power,ane_power -f plist -i 1000 -o /tmp/watt_powermetrics.plist
# with RunAtLoad+KeepAlive and no size limit. Before the 2026-11-30 patch the ONLY truncation lived in
# PowerMetricsDaemon.readMetricsFile(), which is gated on app visibility — so with the menu-bar item
# present but no window open, nothing ever trimmed the file. Measured 2026-11-30 00:51: 1.78 GB,
# +117 KB per 3 s (~3.3 GB/day).
#
# RUN IT AS YOURSELF, NOT WITH sudo. The script calls sudo only for the root-owned bits.
#   ~/watt/scripts/reclaim-tmp-feed.sh              # truncate in place, daemon keeps running (default)
#   ~/watt/scripts/reclaim-tmp-feed.sh --status     # just report, change nothing
#   ~/watt/scripts/reclaim-tmp-feed.sh --build      # ALSO build the patched app (CPU-heavy, minutes)
#   ~/watt/scripts/reclaim-tmp-feed.sh --restart    # ALSO bounce the LaunchDaemon (see caveat below)
set -euo pipefail

PLIST=/Library/LaunchDaemons/com.watt.powermetrics.plist
FEED=/tmp/watt_powermetrics.plist
MODE="${1:-truncate}"

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as yourself, not via sudo — it calls sudo itself where a root file needs it." >&2
  exit 1
fi

size_bytes() { stat -f '%z' "$FEED" 2>/dev/null || echo 0; }
# awk, not printf/bc: this Mac's locale renders decimals with a comma and bash's printf builtin
# then rejects the number (found on the first run of this very script).
mb() { LC_ALL=C awk -v b="${1:-0}" 'BEGIN{printf "%.1f MB", b/1048576}'; }
show() {
  local b; b=$(size_bytes)
  echo "feed: $FEED  ($(mb "$b"))  mtime $(stat -f '%Sm' "$FEED" 2>/dev/null || echo absent)"
  if pgrep -x powermetrics >/dev/null; then
    echo "daemon: powermetrics running (pid $(pgrep -x powermetrics | tr '\n' ' '))"
  else
    echo "daemon: powermetrics NOT running"
  fi
}

case "$MODE" in
  --status)
    show
    exit 0
    ;;

  truncate)
    show
    echo
    echo "This truncates $FEED to 0 in place. It frees the blocks even though root's powermetrics"
    echo "still holds the fd (the inode is resized), and the daemon is NOT interrupted — it just"
    echo "starts writing a fresh feed. The LaunchDaemon and Watt are both left running."
    read -r -p 'Continue? [y/N] ' ok
    [ "${ok:-n}" = "y" ] || { echo "aborted, nothing changed"; exit 0; }
    sudo -v
    sudo truncate -s 0 "$FEED"
    echo "after:"; show
    echo
    echo "MEASURED 2026-12-01: this frees the blocks, but it does NOT bound the feed. powermetrics keeps"
    echo "writing at its original offset, so the file re-inflates as a sparse file and the allocated blocks"
    echo "climb again at ~2.7 GB/day (observed: 4.65 GB logical / 192 MB allocated, still growing)."
    echo "The offset can only be reset by restarting powermetrics:"
    echo "    ./scripts/reclaim-tmp-feed.sh --restart        (one-off, resets the offset now)"
    echo "    scripts/powermetrics-cycle.sh + scripts/com.watt.powermetrics.plist  (durable, bounds it)"
    echo "The app patch alone cannot fix this half of the bug - it truncates the same open fd."
    ;;

  --build)
    echo "BUILDING the patched app. This is CPU-heavy and will slow local inference for a few minutes."
    read -r -p 'Continue? [y/N] ' ok
    [ "${ok:-n}" = "y" ] || { echo "aborted"; exit 0; }
    cd "$(dirname "$0")/.."
    make build-release SIGN_IDENTITY=
    echo
    echo "Built. Installing to /Applications is yours:"
    echo "    cd ~/watt && make install && open /Applications/Watt.app"
    echo "The LaunchDaemon itself does NOT need reinstalling — it only runs /usr/bin/powermetrics."
    ;;

  --restart)
    echo "CAUTION. 'launchctl bootout system' stops the job and KeepAlive does NOT bring it back"
    echo "until it is bootstrapped again or Watt reinstalls the service. Use this only if a plain"
    echo "truncate did not free the space (i.e. the fd really is holding deleted blocks)."
    read -r -p 'Continue? [y/N] ' ok
    [ "${ok:-n}" = "y" ] || { echo "aborted"; exit 0; }
    sudo -v
    sudo launchctl bootout system "$PLIST" 2>/dev/null || sudo launchctl unload "$PLIST"
    sudo rm -f "$FEED"          # fd is closed now, so rm is safe AND frees
    sudo launchctl bootstrap system "$PLIST"
    sleep 3
    echo "after:"; show
    ;;

  *)
    sed -n '2,20p' "$0"
    exit 2
    ;;
esac

echo
echo "Verify in 24 h — with the patched app it should sit near ~1-2 MB, never hundreds:"
echo "    stat -f '%z' $FEED | awk '{printf \"%.1f MB\\n\", \$1/1048576}'"
