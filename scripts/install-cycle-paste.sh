#!/usr/bin/env bash
# PASTE-BLOCK-ADJACENT installer for the Watt feed-bounding cycle wrapper. Run once, as root.
# Replaces the plain powermetrics LaunchDaemon with the cycling wrapper. The label is UNCHANGED
# (com.watt.powermetrics), so anything Watt.app expects from it keeps working.
#
#   paste the whole file into a root shell, or:  sudo bash ~/watt/scripts/install-cycle-paste.sh
#
# 2026-12-10 (audit N03/N04): the feed moved out of /tmp into root-owned /Library/Caches/watt,
# and the legacy /tmp feed is cleaned up here. Source paths are derived from this file's location
# (or $WATT_REPO), not hardcoded to one checkout.
set -euo pipefail

# Where the repo lives: $WATT_REPO when set, else this script's own directory's parent,
# else the conventional checkout (pasted into a root shell has no BASH_SOURCE).
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
REPO="${WATT_REPO:-${SCRIPT_DIR:+$(cd "$SCRIPT_DIR/.." && pwd)}}"
[ -n "$REPO" ] || REPO="$HOME/watt"

FEED=/Library/Caches/watt/powermetrics.plist
LEGACY_FEED=/tmp/watt_powermetrics.plist

cp "$REPO/scripts/powermetrics-cycle.sh" /usr/local/sbin/powermetrics-cycle.sh
chmod 755 /usr/local/sbin/powermetrics-cycle.sh
cp "$REPO/scripts/com.watt.powermetrics.plist" /Library/LaunchDaemons/com.watt.powermetrics.plist
chown root:wheel /Library/LaunchDaemons/com.watt.powermetrics.plist
plutil -lint /Library/LaunchDaemons/com.watt.powermetrics.plist

# Root-owned feed directory (the wrapper also mkdir -p's it; doing it here means the first
# cycle never writes into a directory another user created).
mkdir -p /Library/Caches/watt
chown root:wheel /Library/Caches/watt
chmod 755 /Library/Caches/watt

launchctl bootout system /Library/LaunchDaemons/com.watt.powermetrics.plist 2>/dev/null || true
sleep 1
# Remove the OLD feed BEFORE the new daemon starts: if this ran after bootstrap, powermetrics would
# hold an fd on the unlinked inode and the feed would be invisible until the first 900 s cycle.
rm -f "$LEGACY_FEED"
launchctl bootstrap system /Library/LaunchDaemons/com.watt.powermetrics.plist

echo "--- verifying ---"
launchctl print system/com.watt.powermetrics | grep -E 'state =|pid =' | head -2
pgrep -x powermetrics >/dev/null && echo "powermetrics: running (fresh start, offset 0)"
head -2 /var/log/powermetrics-cycle.log
sz=$(stat -f '%z' "$FEED" 2>/dev/null || echo 0)
echo "feed logical size right after install: $sz bytes (grows to ~35 MB by end of the first 900 s cycle, then resets)"

echo
echo "Done. The feed is now bounded at ~cycle x rate = ~35 MB, in root-owned $FEED (640 root:admin)."
echo "Check in 16 minutes: stat -f '%z' $FEED   (should be < 40 MB, not GB)"
echo "The legacy /tmp feed was removed: $([ -e "$LEGACY_FEED" ] && echo 'FAILED — remove it by hand' || echo 'gone')"